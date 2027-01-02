import Foundation
import Sidecar
import Testing

@Suite struct PhotoListingTests {
    let a = URL(fileURLWithPath: "/Photos/A")
    let b = URL(fileURLWithPath: "/Photos/B")

    func url(_ folder: URL, _ name: String) -> URL { folder.appendingPathComponent(name) }

    /// Folder A: 1 (3★, with a copy), 2 (5★, no date), 3 (1★, JPEG); folder B: 4 (2★), 5 (4★).
    func request(order: PhotoListingRequest.Order, ascending: Bool, rules: FilterRules = FilterRules(),
                 quick: QuickFilter = QuickFilter(), oneRun: Bool = false) -> (PhotoTable, PhotoListingRequest) {
        let p1 = url(a, "DSC_1.NEF"), p2 = url(a, "DSC_2.NEF"), p3 = url(a, "DSC_3.JPG")
        let p4 = url(b, "DSC_4.NEF"), p5 = url(b, "DSC_5.NEF")
        let files = [p1, p1.virtualCopy(1), p2, p3, p4, p5]
        let table = PhotoTable(files, oneRun: oneRun, imageExtensions: ["jpg", "jpeg"])
        let ratings = [p1: PhotoRating(stars: 3), p2: PhotoRating(stars: 5), p3: PhotoRating(stars: 1, flag: .reject),
                       p4: PhotoRating(stars: 2), p5: PhotoRating(stars: 4, flag: .pick)]
        func day(_ n: Double) -> PhotoDetails { PhotoDetails(taken: Date(timeIntervalSinceReferenceDate: n * 86_400), camera: "NIKON Z 6_2") }
        let store = PhotoDetailsStore(details: [p1.path: day(30), p3.path: day(10), p4.path: day(20), p5.path: day(5),
                                                p2.path: PhotoDetails(camera: "FUJIFILM X-T5")])
        return (table, PhotoListingRequest(table: table, ratings: ratings, quick: quick, rules: rules, details: store,
                                           order: order, ascending: ascending))
    }

    func names(_ r: (PhotoTable, PhotoListingRequest)) -> [String] {
        PhotoListing.visible(r.1).map { r.0.names[$0] }
    }

    @Test func tableKnowsFoldersCopiesAndKinds() {
        let (t, _) = request(order: .listed, ascending: true)
        #expect(t.folderRun == [0, 0, 0, 0, 1, 1])
        #expect(t.photo == [0, 0, 2, 3, 4, 5], "the copy shares its photo's place")
        #expect(t.isCopy == [false, true, false, false, false, false])
        #expect(t.kinds[3] == .jpeg && t.kinds[0] == .raw)
        #expect(t.names[1] == "DSC_1.NEF (Copy 1)")
        #expect(t.keys[1] == t.keys[0], "a copy's details are its photo's")
        #expect(t.foldedNames[0] == "dsc_1.nef")
    }

    @Test func listedOrderIsTheListItself() {
        #expect(names(request(order: .listed, ascending: true)) == ["DSC_1.NEF", "DSC_1.NEF (Copy 1)", "DSC_2.NEF", "DSC_3.JPG", "DSC_4.NEF", "DSC_5.NEF"])
        #expect(names(request(order: .listed, ascending: false)) == ["DSC_3.JPG", "DSC_2.NEF", "DSC_1.NEF", "DSC_1.NEF (Copy 1)", "DSC_5.NEF", "DSC_4.NEF"],
                "each folder reversed on its own; the copy still follows")
    }

    @Test func captureDateKeepsFoldersTogetherAndUndatedLast() {
        #expect(names(request(order: .taken, ascending: true)) == ["DSC_3.JPG", "DSC_1.NEF", "DSC_1.NEF (Copy 1)", "DSC_2.NEF", "DSC_5.NEF", "DSC_4.NEF"])
        #expect(names(request(order: .taken, ascending: false)) == ["DSC_1.NEF", "DSC_1.NEF (Copy 1)", "DSC_3.JPG", "DSC_2.NEF", "DSC_4.NEF", "DSC_5.NEF"])
        #expect(names(request(order: .taken, ascending: true, oneRun: true)) == ["DSC_5.NEF", "DSC_3.JPG", "DSC_4.NEF", "DSC_1.NEF", "DSC_1.NEF (Copy 1)", "DSC_2.NEF"],
                "a collection sorts as one")
    }

    @Test func ratingPutsPicksAboveAndRejectsBelow() {
        #expect(names(request(order: .rating, ascending: false)) == ["DSC_2.NEF", "DSC_1.NEF", "DSC_1.NEF (Copy 1)", "DSC_3.JPG", "DSC_5.NEF", "DSC_4.NEF"])
    }

    @Test func filtersApplyBeforeSorting() {
        let camera = FilterRules(rules: [FilterRule(field: .camera, test: .contains, text: "nikon")])
        #expect(names(request(order: .taken, ascending: true, rules: camera)) == ["DSC_3.JPG", "DSC_1.NEF", "DSC_1.NEF (Copy 1)", "DSC_5.NEF", "DSC_4.NEF"])
        let name = FilterRules(rules: [FilterRule(field: .name, test: .endsWith, text: ".jpg")])
        #expect(names(request(order: .listed, ascending: true, rules: name)) == ["DSC_3.JPG"])
        #expect(names(request(order: .listed, ascending: true, quick: QuickFilter(picksOnly: true))) == ["DSC_5.NEF"])
        #expect(!names(request(order: .listed, ascending: true, quick: QuickFilter(hideRejected: true))).contains("DSC_3.JPG"))
        let copies = FilterRules(rules: [FilterRule(field: .kind, test: .is, text: "copy")])
        #expect(names(request(order: .listed, ascending: true, rules: copies)) == ["DSC_1.NEF (Copy 1)"])
    }

    @Test func dateAddedComesFromTheFolderIndex() {
        let t: PhotoTable
        var r: PhotoListingRequest
        (t, r) = request(order: .listed, ascending: true,
                             rules: FilterRules(rules: [FilterRule(field: .added, test: .after,
                                                                   date: Date(timeIntervalSinceReferenceDate: 100 * 86_400))]))
        var index = FolderIndex()
        index.folders[FolderIndex.key(a)] = FolderIndex.Entry(modified: Date(), photos: ["DSC_1.NEF", "DSC_2.NEF", "DSC_3.JPG"],
                                                              added: [50 * 86_400, 200 * 86_400, -1])
        r.folderIndex = index
        #expect(PhotoListing.visible(r).map { t.names[$0] } == ["DSC_2.NEF"])
    }

    /// 100,000 photos sorted and filtered off the main thread in well under a second.
    @Test func largeLibrary() {
        var files: [URL] = [], ratings: [URL: PhotoRating] = [:], details: [String: PhotoDetails] = [:]
        for n in 0..<100_000 {
            let u = URL(fileURLWithPath: "/Volumes/Disk/\(n / 300)/DSC_\(n).NEF")
            files.append(u)
            if n % 20 == 0 { files.append(u.virtualCopy(1)) }
            ratings[u] = PhotoRating(stars: n % 6)
            details[u.path] = PhotoDetails(taken: Date(timeIntervalSinceReferenceDate: Double((n * 7919) % 100_000) * 60), camera: n % 3 == 0 ? "NIKON Z 6_2" : "NIKON D750")
        }
        let start = Date()
        let table = PhotoTable(files, oneRun: false, imageExtensions: ["jpg", "jpeg"])
        let built = Date()
        let store = PhotoDetailsStore(details: details)
        let sorted = PhotoListing.visible(PhotoListingRequest(table: table, ratings: ratings, quick: QuickFilter(),
                                                              rules: FilterRules(), details: store, order: .taken, ascending: false))
        let sortedAt = Date()
        let filtered = PhotoListing.visible(PhotoListingRequest(
            table: table, ratings: ratings, quick: QuickFilter(),
            rules: FilterRules(rules: [FilterRule(field: .camera, test: .contains, text: "z 6")]),
            details: store, order: .taken, ascending: true))
        let end = Date()
        print(String(format: "100,000 photos (debug build): table %.0f ms, sort %.0f ms, filter+sort %.0f ms",
                     built.timeIntervalSince(start) * 1000, sortedAt.timeIntervalSince(built) * 1000, end.timeIntervalSince(sortedAt) * 1000))
        #expect(sorted.count == files.count)
        #expect(filtered.count > 30_000 && filtered.count < 40_000)
        // Each folder's photos stay together, newest first within it.
        for (x, y) in zip(sorted, sorted.dropFirst()) where table.folderRun[x] == table.folderRun[y] && !table.isCopy[y] {
            #expect(store.details[table.keys[x]]!.taken! >= store.details[table.keys[y]]!.taken!)
        }
        #expect(zip(sorted, sorted.dropFirst()).allSatisfy { table.folderRun[$0] <= table.folderRun[$1] })
    }
}
