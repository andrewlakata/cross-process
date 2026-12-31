import Foundation
import Testing
@testable import Sidecar

/// A sidebar folder that can't be read (its volume unplugged) keeps what the
/// index knows of it, and comes back as it was.
@Suite struct UnavailableFolderTests {
    let base: URL
    let root: URL
    static let raws: Set<String> = ["nef"]

    init() throws {
        base = FileManager.default.temporaryDirectory.appendingPathComponent("cross-process-offline-\(UUID().uuidString)")
        root = base.appendingPathComponent("Library")
        for p in ["2025/July/DSC_0001.NEF", "2025/July/DSC_0002.NEF", "2026/DSC_0200.NEF"] {
            let url = root.appendingPathComponent(p)
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data("raw".utf8).write(to: url)
        }
    }

    func check(_ index: inout FolderIndex, roots: [URL]? = nil) -> FolderIndex.CheckResult {
        var changes: [FolderIndex.Change] = []
        let result = FolderIndex.check(roots: roots ?? [root], against: index, extensions: Self.raws) { changes.append($0) }
        for c in changes { index.apply(c) }
        return result
    }

    @Test func anUnreachableRootKeepsItsIndex() throws {
        var index = FolderIndex()
        _ = check(&index)
        let before = index
        // As if its volume were ejected.
        let away = base.appendingPathComponent("Away")
        try FileManager.default.moveItem(at: root, to: away)
        let offline = check(&index)
        #expect(offline.unreachable == [FolderIndex.key(root)])
        #expect(offline.removed == 0)
        #expect(index == before)
        #expect(index.photos(in: root, recursive: true)?.count == 3)

        // Back again: nothing to list.
        try FileManager.default.moveItem(at: away, to: root)
        let back = check(&index)
        #expect(back.unreachable.isEmpty && back.relisted == 0 && back.removed == 0)
    }

    @Test func aSubfolderGoneFromAReachableRootIsStillRemoved() throws {
        var index = FolderIndex()
        _ = check(&index)
        try FileManager.default.removeItem(at: root.appendingPathComponent("2026"))
        let result = check(&index)
        #expect(result.unreachable.isEmpty)
        #expect(result.removed == 1)
    }

    @Test func checkingAnUnreachableSubfolderRemovesNothing() throws {
        var index = FolderIndex()
        _ = check(&index)
        try FileManager.default.moveItem(at: root, to: base.appendingPathComponent("Away"))
        let july = root.appendingPathComponent("2025/July")
        let result = check(&index, roots: [july])
        #expect(result.unreachable == [FolderIndex.key(july)] && result.removed == 0)
        #expect(index.folders[FolderIndex.key(july)] != nil)
    }

    @Test func whyTellsAnEjectedVolumeFromAMissingFolder() {
        let there: Set<String> = ["/Volumes/Card"]
        #expect(MissingPhotos.why("/Volumes/Archive Disk/Photos") { there.contains($0) } == .disconnected(volume: "Archive Disk"))
        #expect(MissingPhotos.why("/Volumes/Card/DCIM") { there.contains($0) } == .missing)
        #expect(MissingPhotos.why("/Users/me/Photos") { there.contains($0) } == .missing)
        #expect(Unavailable.disconnected(volume: "Archive Disk").explain("This folder")
                == "This folder is on “Archive Disk”, which isn't connected.")
    }
}
