import Darwin
import Foundation
import Testing
@testable import Sidecar

@Suite struct FinderColorTests {
    let folder: URL

    init() throws {
        folder = FileManager.default.temporaryDirectory.appendingPathComponent("colors-" + UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    }

    func tags() -> [String] {
        var u = folder
        u.removeAllCachedResourceValues()
        return (try? u.resourceValues(forKeys: [.tagNamesKey]))?.tagNames ?? []
    }

    @Test func setsReplacesAndClearsAColorKeepingOtherTags() throws {
        defer { try? FileManager.default.removeItem(at: folder) }
        #expect(FinderColor.of(folder) == .none)
        try (folder as NSURL).setResourceValue(["Work"], forKey: .tagNamesKey)

        try FinderColor.set(.red, on: folder)
        #expect(FinderColor.of(folder) == .red)
        // Stored as Finder stores it, colour number included.
        #expect(FinderColor.storedTags(of: folder).contains { $0.name == "Red" && $0.color == 6 })

        try FinderColor.set(.green, on: folder)
        #expect(FinderColor.of(folder) == .green)
        #expect(tags() == ["Work", "Green"])

        try FinderColor.set(.none, on: folder)
        #expect(FinderColor.of(folder) == .none)
        #expect(tags() == ["Work"])
    }

    @Test func aColorTagRenamedInFinderIsStillReplaced() throws {
        defer { try? FileManager.default.removeItem(at: folder) }
        // Finder's red tag renamed "Edited": stored with red's number.
        let plist = try PropertyListSerialization.data(fromPropertyList: ["Edited\n6", "Work\n0"], format: .binary, options: 0)
        let result = plist.withUnsafeBytes {
            setxattr(folder.path, "com.apple.metadata:_kMDItemUserTags", $0.baseAddress, plist.count, 0, 0)
        }
        #expect(result == 0)
        #expect(FinderColor.of(folder) == .red)
        try FinderColor.set(.blue, on: folder)
        #expect(FinderColor.of(folder) == .blue)
        #expect(tags() == ["Work", "Blue"])
    }

    @Test func noneAlsoClearsAnOlderFinderLabel() throws {
        defer { try? FileManager.default.removeItem(at: folder) }
        try (folder as NSURL).setResourceValue(4, forKey: .labelNumberKey)
        #expect(FinderColor.of(folder) == .blue)
        try FinderColor.set(.none, on: folder)
        #expect(FinderColor.of(folder) == .none)
    }

    @Test func finderOrderAndNumbers() {
        #expect(FinderColor.choices.map(\.name) == ["Red", "Orange", "Yellow", "Green", "Blue", "Purple", "Gray"])
        #expect(FinderColor.red.rawValue == 6 && FinderColor.orange.rawValue == 7 && FinderColor.gray.rawValue == 1)
    }
}
