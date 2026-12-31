import Foundation
import Sidecar
import Testing

/// What goes to the Trash with a photo, in a scratch folder.
@Suite struct PhotoFilesTests {
    func folder(_ names: [String]) throws -> URL {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("cp-trash-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        for n in names { try Data().write(to: dir.appendingPathComponent(n)) }
        return dir
    }

    func names(_ urls: [URL]) -> Set<String> { Set(urls.map(\.lastPathComponent)) }

    @Test func aRawTakesItsSidecarAndTwin() throws {
        let dir = try folder(["DSC_1.NEF", "DSC_1.xmp", "DSC_1.JPG", "DSC_1.NEF.edit.json", "DSC_2.NEF", "DSC_2.xmp"])
        defer { try? FileManager.default.removeItem(at: dir) }
        let files = PhotoFiles.companions(of: [dir.appendingPathComponent("DSC_1.NEF")])
        #expect(names(files) == ["DSC_1.NEF", "DSC_1.xmp", "DSC_1.JPG", "DSC_1.NEF.edit.json"])
        #expect(files.first?.lastPathComponent == "DSC_1.NEF")
    }

    @Test func aSharedSidecarStaysWithThePhotoThatStays() throws {
        // A raw and a DNG of the same shot: one XMP name for both.
        let dir = try folder(["DSC_1.NEF", "DSC_1.DNG", "DSC_1.xmp"])
        defer { try? FileManager.default.removeItem(at: dir) }
        let files = PhotoFiles.companions(of: [dir.appendingPathComponent("DSC_1.NEF")])
        #expect(names(files) == ["DSC_1.NEF"])
        let both = PhotoFiles.companions(of: [dir.appendingPathComponent("DSC_1.NEF"), dir.appendingPathComponent("DSC_1.DNG")])
        #expect(names(both) == ["DSC_1.NEF", "DSC_1.DNG", "DSC_1.xmp"])
    }

    @Test func aJPEGOnItsOwnTakesItsSidecar() throws {
        let dir = try folder(["IMG_5.jpg", "IMG_5.xmp", "IMG_6.jpg"])
        defer { try? FileManager.default.removeItem(at: dir) }
        let files = PhotoFiles.companions(of: [dir.appendingPathComponent("IMG_5.jpg")])
        #expect(names(files) == ["IMG_5.jpg", "IMG_5.xmp"])
    }

    @Test func missingPhotosAreLeftOut() throws {
        let dir = try folder(["DSC_1.NEF"])
        defer { try? FileManager.default.removeItem(at: dir) }
        #expect(PhotoFiles.companions(of: [dir.appendingPathComponent("DSC_9.NEF")]).isEmpty)
    }
}

@Suite struct FolderIndexRemovalTests {
    @Test func trashedPhotosLeaveTheIndex() {
        let dir = URL(fileURLWithPath: "/tmp/cp-index-test")
        var index = FolderIndex()
        index.apply(FolderIndex.Change(listed: [FolderIndex.key(dir): FolderIndex.Entry(
            modified: Date(), photos: ["DSC_1.NEF", "DSC_1.DNG", "DSC_2.NEF"], added: [1, 2, 3],
            xmp: ["dsc_1", "dsc_2"], edits: ["dsc_2.nef": 5])]))
        index.noteRemoved([dir.appendingPathComponent("DSC_2.NEF"), dir.appendingPathComponent("DSC_1.NEF")])
        let entry = index.folders[FolderIndex.key(dir)]
        #expect(entry?.photos == ["DSC_1.DNG"])
        #expect(entry?.added == [2])
        // DSC_1.DNG still uses dsc_1's XMP.
        #expect(entry?.xmp == ["dsc_1"])
        #expect(entry?.edits.isEmpty == true)
    }
}
