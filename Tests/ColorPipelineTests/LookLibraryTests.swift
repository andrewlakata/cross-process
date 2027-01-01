import Foundation
import Testing
@testable import ColorPipeline

@Suite struct LookLibraryTests {
    /// A small look folder: a preset and its RGB table.
    private func makeLook(named name: String, in parent: URL, red: Int = 1) throws -> URL {
        let dir = parent.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let preset: [String: Any] = ["name": name, "look": ["rgbTable": ["file": "rgb-table.cube"]]]
        try JSONSerialization.data(withJSONObject: preset).write(to: dir.appendingPathComponent("preset.json"))
        var cube = "LUT_3D_SIZE 2\n"
        for b in 0..<2 { for g in 0..<2 { for r in 0..<2 { cube += "\(r * red) \(g) \(b)\n" } } }
        try cube.write(to: dir.appendingPathComponent("rgb-table.cube"), atomically: true, encoding: .utf8)
        return dir
    }

    private func scratch() throws -> URL {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("looklib-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    @Test func addingCopiesTheLookIntoTheLibrary() throws {
        let root = try scratch()
        defer { try? FileManager.default.removeItem(at: root) }
        let library = LookLibrary(folder: root.appendingPathComponent("Looks"))
        let source = try makeLook(named: "Film: Warm/Soft", in: root)

        let saved = try library.add(from: source)
        #expect(library.contains(saved))
        #expect(saved.folder?.lastPathComponent == "Film- Warm-Soft")
        #expect(saved.name == "Film: Warm/Soft")

        // Still there once the folder it came from is gone.
        try FileManager.default.removeItem(at: source)
        #expect(library.looks().map(\.name) == ["Film: Warm/Soft"])
    }

    /// The app re-reads the looks when this changes: whatever is done to
    /// them in Finder, and only then.
    @Test func theSignatureFollowsChangesMadeInFinder() throws {
        let root = try scratch()
        defer { try? FileManager.default.removeItem(at: root) }
        let library = LookLibrary(folder: root.appendingPathComponent("Looks"))
        let fm = FileManager.default
        try library.add(from: try makeLook(named: "Warm", in: root))
        try library.add(from: try makeLook(named: "Cool", in: root))
        var last = library.signature()
        #expect(library.signature() == last)   // nothing done, nothing to read

        func changed(_ what: String) -> Bool {
            let now = library.signature()
            defer { last = now }
            return now != last
        }
        // Added in Finder: a look folder copied in.
        try fm.copyItem(at: try makeLook(named: "Fade", in: root), to: library.folder.appendingPathComponent("Fade"))
        #expect(changed("added"))
        #expect(library.looks().map(\.name) == ["Cool", "Fade", "Warm"])
        // Renamed in Finder.
        try fm.moveItem(at: library.folder.appendingPathComponent("Fade"), to: library.folder.appendingPathComponent("Faded"))
        #expect(changed("renamed"))
        // Its preset edited in Finder (a new name), a second on.
        let preset = library.folder.appendingPathComponent("Faded/preset.json")
        try JSONSerialization.data(withJSONObject: ["name": "Faded", "look": ["rgbTable": ["file": "rgb-table.cube"]]])
            .write(to: preset)
        try fm.setAttributes([.modificationDate: Date().addingTimeInterval(1)], ofItemAtPath: preset.path)
        #expect(changed("edited"))
        #expect(library.looks().map(\.name) == ["Cool", "Faded", "Warm"])
        // Removed in Finder.
        try fm.removeItem(at: library.folder.appendingPathComponent("Warm"))
        #expect(changed("removed"))
        #expect(library.looks().map(\.name) == ["Cool", "Faded"])
        #expect(!changed("nothing"))
    }

    @Test func addingALookOfTheSameNameReplacesIt() throws {
        let root = try scratch()
        defer { try? FileManager.default.removeItem(at: root) }
        let library = LookLibrary(folder: root.appendingPathComponent("Looks"))
        let first = try library.add(from: try makeLook(named: "Warm", in: root, red: 1))
        let second = try library.add(from: try makeLook(named: "Warm", in: root, red: 0))
        #expect(first.folder == second.folder)
        #expect(library.looks().count == 1)
        #expect(library.looks().first?.rgb?.values[1] == SIMD3(0, 0, 0), "the newer table")
    }

    @Test func looksAreListedByName() throws {
        let root = try scratch()
        defer { try? FileManager.default.removeItem(at: root) }
        let library = LookLibrary(folder: root.appendingPathComponent("Looks"))
        for name in ["Look 10", "Look 9", "Alpha"] { try library.add(from: try makeLook(named: name, in: root)) }
        #expect(library.looks().map(\.name) == ["Alpha", "Look 9", "Look 10"])
    }

    @Test func aFolderThatIsNotALookIsRefused() throws {
        let root = try scratch()
        defer { try? FileManager.default.removeItem(at: root) }
        let library = LookLibrary(folder: root.appendingPathComponent("Looks"))
        #expect(throws: (any Error).self) { try library.add(from: root) }
        #expect(library.looks().isEmpty)
    }

    @Test func aPackFolderListsTheLooksInside() throws {
        let root = try scratch()
        defer { try? FileManager.default.removeItem(at: root) }
        let pack = root.appendingPathComponent("pack")
        try FileManager.default.createDirectory(at: pack, withIntermediateDirectories: true)
        let one = try makeLook(named: "One", in: pack), two = try makeLook(named: "Two", in: pack)
        try FileManager.default.createDirectory(at: pack.appendingPathComponent("not-a-look"), withIntermediateDirectories: true)
        #expect(LookLibrary.lookFolders(in: pack).map(\.lastPathComponent).sorted() == [one, two].map(\.lastPathComponent).sorted())
        #expect(LookLibrary.lookFolders(in: one) == [one])
        #expect(LookLibrary.lookFolders(in: root.appendingPathComponent("nowhere")).isEmpty)
    }

    @Test func removingTakesOnlyLibraryLooks() throws {
        let root = try scratch()
        defer { try? FileManager.default.removeItem(at: root) }
        let library = LookLibrary(folder: root.appendingPathComponent("Looks"))
        let source = try makeLook(named: "Cool", in: root)
        let saved = try library.add(from: source)

        // The original, outside the library, is left alone.
        try library.remove(try Look.load(folder: source), toTrash: false)
        #expect(FileManager.default.fileExists(atPath: source.path))

        try library.remove(saved, toTrash: false)
        #expect(library.looks().isEmpty)
        #expect(FileManager.default.fileExists(atPath: source.path))
    }
}

@Suite struct LookFamilyTests {
    @Test(arguments: [
        ("Warm 400 +1EV Scanner A", "Warm 400", "+1EV Scanner A"),
        ("Slide 100 cross processed -1EV Scanner B", "Slide 100 cross processed", "-1EV Scanner B"),
        ("Stock 0EV", "Stock", "0EV"),
        ("Stock +0.5 EV Lab", "Stock", "+0.5 EV Lab"),
    ])
    func groupsByStock(name: String, family: String, variant: String) {
        let got = LookLibrary.family(of: name)
        #expect(got?.family == family && got?.variant == variant)
    }

    @Test(arguments: ["Warm", "EV only", "+1EV"])
    func otherNamesStandAlone(name: String) {
        #expect(LookLibrary.family(of: name) == nil)
    }
}
