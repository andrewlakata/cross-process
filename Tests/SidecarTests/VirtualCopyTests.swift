import Foundation
import Sidecar
import Testing

/// Virtual copies: a mark on the photo's URL, settings in its sidecar.
@Suite struct VirtualCopyTests {
    let photo = URL(fileURLWithPath: "/Photos/2026 Trip/DSC_1902.NEF")

    @Test func aCopyIsThePhotoWithAMark() {
        let copy = photo.virtualCopy(2)
        #expect(copy.virtualCopy == 2)
        #expect(copy != photo)
        #expect(copy.originalPhoto == photo)
        #expect(copy.path == photo.path)
        #expect(copy.lastPathComponent == "DSC_1902.NEF")
        #expect(photo.virtualCopy == nil)
        #expect(photo.originalPhoto == photo)
        #expect(copy.virtualCopy(3).virtualCopy == 3)
    }

    /// The grid starts a new folder section where the folder changes: a
    /// copy must be in its photo's folder, not one of its own.
    @Test func aCopyIsInItsPhotosFolder() {
        let folder = URL(fileURLWithPath: "/Photos/2026 Trip", isDirectory: true)
        #expect(photo.photoFolder == folder)
        #expect(photo.virtualCopy(1).photoFolder == folder)
        #expect(photo.virtualCopy(2).photoFolder == photo.virtualCopy(1).photoFolder)
        // What went wrong before: the mark stays on the folder.
        #expect(photo.virtualCopy(1).deletingLastPathComponent() != folder)
    }

    @Test func namesSayWhichCopy() {
        #expect(photo.photoName == "DSC_1902.NEF")
        #expect(photo.virtualCopy(1).photoName == "DSC_1902.NEF (Copy 1)")
        #expect(photo.virtualCopy(1).photoStem == "DSC_1902 (Copy 1)")
    }

    @Test func aCopyKeepsItsMarkThroughJSON() throws {
        let copy = photo.virtualCopy(4)
        let back = try JSONDecoder().decode(URL.self, from: JSONEncoder().encode(copy))
        #expect(back == copy && back.virtualCopy == 4)
    }

    @Test func copiesAreNumberedFromTheHighest() {
        var document = EditDocument(pipelineVersion: 1)
        #expect(document.nextCopyNumber == 1)
        #expect(!document.holdsEdits)
        document.copies = ["1": EditSettings(), "3": EditSettings()]
        #expect(document.copyNumbers == [1, 3])
        #expect(document.nextCopyNumber == 4)
        #expect(document.holdsEdits)
        #expect(document.settings(ofCopy: 3) == EditSettings())
        #expect(document.settings(ofCopy: 2) == nil)
    }

    @Test func copiesRoundTripThroughTheSidecar() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("cp-copies-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let raw = dir.appendingPathComponent("DSC_1.NEF")
        try Data([1, 2, 3]).write(to: raw)
        var copy = EditSettings()
        copy.exposureEV = 1.5
        copy.blackAndWhite = true
        var document = EditDocument(pipelineVersion: 1)
        document.copies = ["1": copy]
        _ = try SidecarStore.write(document, for: raw, expectedHash: nil)
        let read = try #require(try SidecarStore.read(for: raw))
        #expect(read.document.settings == EditSettings())
        #expect(read.document.settings(ofCopy: 1) == copy)

        // The folder index reads that sidecar as holding edits, so the
        // copies are read when the folder opens, though the photo isn't edited.
        let entry = try #require(FolderIndex.list(dir, extensions: ["nef"]))
        #expect(entry.edits["dsc_1.nef"] != nil)
    }

    @Test func theTrashNeverTakesAFileForACopy() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("cp-copies-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        for n in ["DSC_1.NEF", "DSC_1.xmp"] { try Data([1]).write(to: dir.appendingPathComponent(n)) }
        let raw = dir.appendingPathComponent("DSC_1.NEF")
        #expect(PhotoFiles.companions(of: [raw.virtualCopy(1)]).isEmpty)
        #expect(Set(PhotoFiles.companions(of: [raw, raw.virtualCopy(1)]).map(\.lastPathComponent)) == ["DSC_1.NEF", "DSC_1.xmp"])
    }
}
