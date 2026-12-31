import Foundation
import Testing
@testable import Sidecar

@Suite struct FolderIndexTests {
    let root: URL
    static let raws: Set<String> = ["nef", "dng"]

    init() throws {
        root = FileManager.default.temporaryDirectory
            .appendingPathComponent("cross-process-index-\(UUID().uuidString)/Library")
        try make("2025/July/DSC_0001.NEF", "2025/July/DSC_0002.nef", "2025/July/DSC_0002.xmp",
                 "2025/Aug/DSC_0100.DNG", "2026/DSC_0200.NEF", "2026/notes.txt", "loose.NEF")
        try FileManager.default.createDirectory(at: root.appendingPathComponent("Empty"),
                                                withIntermediateDirectories: true)
    }

    func make(_ paths: String...) throws {
        for p in paths {
            let url = root.appendingPathComponent(p)
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            // An XMP sidecar is a real one, holding a rating.
            try Data((url.pathExtension == "xmp" ? XMPSidecar.emptyPacket : "raw").utf8).write(to: url)
        }
    }

    func check(_ index: inout FolderIndex) -> FolderIndex.CheckResult {
        var changes: [FolderIndex.Change] = []
        let result = FolderIndex.check(roots: [root], against: index, extensions: Self.raws) { changes.append($0) }
        changes.forEach { index.apply($0) }
        return result
    }

    func total(_ index: FolderIndex, _ path: String = "") -> Int? {
        index.totals()[FolderIndex.key(path.isEmpty ? root : root.appendingPathComponent(path))]
    }

    @Test func countsEveryFolderAndItsSubfolders() {
        var index = FolderIndex()
        let first = check(&index)
        #expect(first.folders == 6 && first.relisted == 6)
        #expect(total(index) == 5)
        #expect(total(index, "2025") == 3)
        #expect(total(index, "2025/July") == 2)
        #expect(total(index, "Empty") == 0)
        #expect(index.folders[FolderIndex.key(root)]?.raws == 1)
        #expect(index.folders[FolderIndex.key(root)]?.subfolders == ["2025", "2026", "Empty"])
    }

    @Test func aSecondCheckListsNothingWhenNothingChanged() {
        var index = FolderIndex()
        _ = check(&index)
        let again = check(&index)
        #expect(again.folders == 6 && again.relisted == 0 && again.removed == 0)
    }

    @Test func onlyTheChangedFolderIsListedAgain() throws {
        var index = FolderIndex()
        _ = check(&index)
        try make("2025/Aug/DSC_0101.NEF")
        let again = check(&index)
        #expect(again.relisted == 1)
        #expect(total(index, "2025/Aug") == 2)
        #expect(total(index) == 6)
    }

    @Test func newAndRemovedFoldersAreFound() throws {
        var index = FolderIndex()
        _ = check(&index)
        try make("2026/Sep/DSC_0300.NEF", "2026/Sep/DSC_0301.NEF")
        try FileManager.default.removeItem(at: root.appendingPathComponent("2025"))
        let again = check(&index)
        #expect(again.removed == 3)                     // 2025, July, Aug
        #expect(index.folders[FolderIndex.key(root.appendingPathComponent("2025/July"))] == nil)
        #expect(total(index, "2026") == 3)
        #expect(total(index) == 4)
    }

    @Test func aCancelledCheckRemovesNothing() {
        var index = FolderIndex()
        _ = check(&index)
        var changes: [FolderIndex.Change] = []
        let result = FolderIndex.check(roots: [root], against: index, extensions: Self.raws,
                                       cancelled: { true }) { changes.append($0) }
        #expect(result.cancelled && changes.isEmpty)
    }

    @Test func listsPhotosInFinderOrderWithTheirSidecars() throws {
        try make("2026/DSC_10.NEF", "2026/DSC_9.NEF")
        let july = root.appendingPathComponent("2025/July")
        try SidecarStore.write(EditDocument(pipelineVersion: 7, settings: EditSettings(exposureEV: 1)),
                               for: july.appendingPathComponent("DSC_0001.NEF"), expectedHash: nil)
        try SidecarStore.write(EditDocument(pipelineVersion: 7, settings: EditSettings()),
                               for: july.appendingPathComponent("DSC_0002.nef"), expectedHash: nil)
        var index = FolderIndex()
        _ = check(&index)
        let photos = try #require(index.photos(in: root, recursive: true))
        #expect(photos.map { $0.url.lastPathComponent } == [
            "loose.NEF", "DSC_0100.DNG", "DSC_0001.NEF", "DSC_0002.nef", "DSC_9.NEF", "DSC_10.NEF", "DSC_0200.NEF"])
        let one = try #require(photos.first { $0.url.lastPathComponent == "DSC_0001.NEF" })
        let two = try #require(photos.first { $0.url.lastPathComponent == "DSC_0002.nef" })
        #expect(one.hasEditSidecar && one.edited != nil && one.hasXMP)   // edits live in the XMP
        #expect(two.hasEditSidecar && two.edited == nil && two.hasXMP)   // a reset photo, with a rating
        #expect(photos.allSatisfy { $0.added != nil })
        #expect(index.photos(in: root.appendingPathComponent("2025"), recursive: false)?.isEmpty == true)
    }

    @Test func olderJSONEditsStillCountAndTheXMPWins() throws {
        let july = root.appendingPathComponent("2025/July")
        let legacy = SidecarStore.legacyURL(for: july.appendingPathComponent("DSC_0001.NEF"))
        try Data(#"{"format": "cross-process.edit/1", "pipelineVersion": 3, "settings": {"exposureEV": 0.7}}"#.utf8)
            .write(to: legacy)
        var index = FolderIndex()
        _ = check(&index)
        let one = try #require(index.photos(in: july, recursive: false)?.first { $0.url.lastPathComponent == "DSC_0001.NEF" })
        #expect(one.edited != nil)

        // Reset in this app: written to the XMP, and the JSON goes.
        try SidecarStore.write(EditDocument(pipelineVersion: 7, settings: EditSettings()),
                               for: july.appendingPathComponent("DSC_0001.NEF"), expectedHash: nil)
        #expect(!FileManager.default.fileExists(atPath: legacy.path))
        // Listed again (the XMP is new, so it is read): a reset, not an edit.
        let entry = try #require(FolderIndex.list(july, extensions: Self.raws, previous: index.folders[FolderIndex.key(july)]))
        #expect(entry.resets["dsc_0001.nef"] != nil && entry.edits["dsc_0001.nef"] == nil)
        #expect(entry.xmpChecked?["dsc_0001"] != nil)
        // Unchanged since: the next listing reuses what was read.
        let again = try #require(FolderIndex.list(july, extensions: Self.raws, previous: entry))
        #expect(again.resets == entry.resets && again.edits == entry.edits)
    }

    @Test func listingFromTheIndexDoesNotAskTheDisk() throws {
        var index = FolderIndex()
        _ = check(&index)
        // Swap a photo for a folder of the same name after indexing. A URL
        // made without saying it's a file looks at the disk and would come
        // back as a folder; on a network volume that look, once per photo,
        // hung the app.
        let photo = root.appendingPathComponent("2026/DSC_0200.NEF")
        try FileManager.default.removeItem(at: photo)
        try FileManager.default.createDirectory(at: photo, withIntermediateDirectories: false)
        let listed = try #require(index.photos(in: root, recursive: true))
        let url = try #require(listed.first { $0.url.lastPathComponent == "DSC_0200.NEF" }).url
        #expect(!url.hasDirectoryPath)
    }

    func rating(_ index: FolderIndex, _ path: String) -> PhotoRating? {
        index.photos(in: root, recursive: true)?.first { $0.url == root.appendingPathComponent(path) }?.rating
    }

    @Test func ratingsAreKeptSoAFolderOpensWithoutReadingSidecars() throws {
        let raw = root.appendingPathComponent("2025/July/DSC_0001.NEF")
        try XMPSidecar.write(PhotoRating(stars: 3, flag: .pick), for: raw)
        var index = FolderIndex()
        _ = check(&index)
        #expect(rating(index, "2025/July/DSC_0001.NEF") == PhotoRating(stars: 3, flag: .pick))
        // An XMP with no rating, and a photo with no XMP: known unrated.
        #expect(rating(index, "2025/July/DSC_0002.nef") == .unrated)
        #expect(rating(index, "2026/DSC_0200.NEF") == .unrated)
    }

    @Test func theAppsOwnRatingShowsBeforeTheNextCheck() {
        var index = FolderIndex()
        _ = check(&index)
        let raw = root.appendingPathComponent("2026/DSC_0200.NEF")
        index.noteRating(PhotoRating(flag: .reject), of: raw)
        #expect(rating(index, "2026/DSC_0200.NEF") == PhotoRating(flag: .reject))
        index.noteRating(.unrated, of: raw)
        #expect(rating(index, "2026/DSC_0200.NEF") == .unrated)
    }

    @Test func aRatingChangedInPlaceIsFoundByListingTheFolderAgain() throws {
        let raw = root.appendingPathComponent("2025/July/DSC_0002.nef")
        var index = FolderIndex()
        _ = check(&index)
        let folder = raw.deletingLastPathComponent()
        let before = try #require(index.folders[FolderIndex.key(folder)])
        // Another app rewrites the XMP in place, a second later (dates are
        // what tell a changed sidecar).
        let xmp = XMPSidecar.url(for: raw)
        try XMPSidecar.write(PhotoRating(stars: 5), for: raw)
        try FileManager.default.setAttributes([.modificationDate: Date().addingTimeInterval(5)], ofItemAtPath: xmp.path)
        let after = try #require(FolderIndex.list(folder, extensions: Self.raws, previous: before))
        #expect(after.ratings?["dsc_0002"] == FolderIndex.code(PhotoRating(stars: 5)))
    }

    @Test func aFolderIndexedBeforeRatingsWereKeptIsListedAgainOnce() throws {
        try XMPSidecar.write(PhotoRating(stars: 2), for: root.appendingPathComponent("2025/July/DSC_0002.nef"))
        var index = FolderIndex()
        _ = check(&index)
        let key = FolderIndex.key(root.appendingPathComponent("2025/July"))
        index.folders[key]?.ratings = nil      // as an older version saved it
        #expect(rating(index, "2025/July/DSC_0002.nef") == nil)
        #expect(check(&index).relisted == 1)
        #expect(rating(index, "2025/July/DSC_0002.nef") == PhotoRating(stars: 2))
        #expect(check(&index).relisted == 0)
    }

    @Test func ratingCodesRoundTrip() {
        for rating in [PhotoRating.unrated, PhotoRating(stars: 4), PhotoRating(stars: 5, flag: .pick),
                       PhotoRating(flag: .pick), PhotoRating(flag: .reject)] {
            #expect(FolderIndex.rating(FolderIndex.code(rating)) == rating)
        }
    }

    @Test func anUnindexedFolderHasNoPhotoList() {
        var index = FolderIndex()
        _ = check(&index)
        index.folders[FolderIndex.key(root.appendingPathComponent("2025/Aug"))] = nil
        #expect(index.photos(in: root, recursive: true) == nil)
        #expect(index.photos(in: root.appendingPathComponent("2026"), recursive: true) != nil)
    }

    @Test func checkingOneFolderLeavesTheOthersAlone() throws {
        var index = FolderIndex()
        _ = check(&index)
        let before = index.folders.count
        var changes: [FolderIndex.Change] = []
        _ = FolderIndex.check(roots: [root.appendingPathComponent("2026")], against: index,
                              extensions: Self.raws) { changes.append($0) }
        changes.forEach { index.apply($0) }
        #expect(index.folders.count == before)
        #expect(index.outside([root.appendingPathComponent("2025")]).count == before - 3)
    }

    @Test func theAppsOwnWritesShowBeforeTheNextCheck() {
        var index = FolderIndex()
        _ = check(&index)
        let raw = root.appendingPathComponent("2026/DSC_0200.NEF")
        index.noteEdits(of: raw, edited: true)
        index.noteXMP(of: raw)
        var photo = index.photos(in: root.appendingPathComponent("2026"), recursive: false)?.first
        #expect(photo?.edited != nil && photo?.hasXMP == true)
        index.noteEdits(of: raw, edited: false)
        photo = index.photos(in: root.appendingPathComponent("2026"), recursive: false)?.first
        #expect(photo?.edited == nil && photo?.hasEditSidecar == true)
    }

    @Test func smartFoldersFromTheIndexMatchTheDisk() throws {
        let july = root.appendingPathComponent("2025/July/DSC_0001.NEF")
        try SidecarStore.write(EditDocument(pipelineVersion: 7, settings: EditSettings(exposureEV: 1)),
                               for: july, expectedHash: nil)
        var index = FolderIndex()
        _ = check(&index)
        let photos = try #require(index.photos(in: root, recursive: true))
        let urls = photos.map(\.url)
        let edited = Set(photos.filter(\.hasEditSidecar).map(\.url))
        for c in SmartCollection.allCases {
            let fromDisk = c.photos(among: urls, hasEdits: { edited.contains($0) })
            #expect(c.photos(among: photos) == fromDisk, "\(c.title)")
        }
        #expect(SmartCollection.recentlyEdited.photos(among: photos) == [july])
    }

    @Test func savesAndLoads() throws {
        var index = FolderIndex()
        _ = check(&index)
        let file = root.deletingLastPathComponent().appendingPathComponent("index.json")
        try index.save(to: file)
        let loaded = FolderIndex.load(from: file)
        #expect(loaded == index)
        // Dates survive exactly, or every launch would list everything again.
        let again = FolderIndex.check(roots: [root], against: loaded, extensions: Self.raws) { _ in }
        #expect(again.relisted == 0)
    }
}
