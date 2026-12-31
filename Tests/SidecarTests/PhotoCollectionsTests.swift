import Foundation
import Testing
@testable import Sidecar

@Suite struct PhotoCollectionsTests {
    let a = URL(fileURLWithPath: "/Photos/2025/DSC_0001.NEF")
    let b = URL(fileURLWithPath: "/Photos/2025/DSC_0002.NEF")
    let c = URL(fileURLWithPath: "/Photos/2026/DSC_0003.NEF")

    @Test func photosShowInTheOrderTheyWereTakenNotAdded() {
        var all = PhotoCollections()
        all.noteTaken(["/a/late.NEF": "20251230120000", "/b/early.NEF": "20250101080000",
                       "/a/DSC_0002.NEF": "20250601100000", "/a/DSC_0010.NEF": "20250601100000"])
        let added = ["/a/late.NEF", "/x/unknown.NEF", "/a/DSC_0010.NEF", "/b/early.NEF", "/a/DSC_0002.NEF"]
        // A burst in one second goes by name (0002 before 0010); unknown times last.
        #expect(all.chronological(added)
                == ["/b/early.NEF", "/a/DSC_0002.NEF", "/a/DSC_0010.NEF", "/a/late.NEF", "/x/unknown.NEF"])
    }

    @Test func timesAreForgottenWithTheirPhotos() throws {
        var all = PhotoCollections()
        let id = all.create(named: "Trip")
        _ = all.add([URL(fileURLWithPath: "/a/one.NEF"), URL(fileURLWithPath: "/a/two.NEF")], to: id)
        all.noteTaken(["/a/one.NEF": "20250101000000", "/a/two.NEF": "20250102000000"])
        _ = all.remove([URL(fileURLWithPath: "/a/two.NEF")], from: id)
        all.pruneTaken()
        #expect(all.taken == ["/a/one.NEF": "20250101000000"])
    }

    @Test func collectionsSavedBeforeTimesWereKeptStillLoad() throws {
        let json = #"{"top":[{"id":"6F9619FF-8B86-D011-B42D-00C04FC964FF","name":"Old","paths":["/a/one.NEF"],"children":[]}]}"#
        let decoded = try JSONDecoder().decode(PhotoCollections.self, from: Data(json.utf8))
        #expect(decoded.top.first?.paths == ["/a/one.NEF"])
        #expect(decoded.taken == nil)
    }

    @Test func createNestAndFind() {
        var store = PhotoCollections()
        let trips = store.create(named: "Trips")
        let japan = store.create(named: "Japan", in: trips)
        #expect(store.top.map(\.name) == ["Trips"])
        #expect(store.find(japan)?.name == "Japan")
        #expect(store.parent(of: japan) == trips)
        #expect(store.parent(of: trips) == nil)
        #expect(store.flattened.map(\.depth) == [0, 1])
    }

    @Test func namesStayUniqueAmongSiblings() {
        var store = PhotoCollections()
        store.create(named: "Untitled Collection")
        let second = store.create(named: "Untitled Collection")
        let third = store.create(named: "untitled collection")
        #expect(store.find(second)?.name == "Untitled Collection 2")
        #expect(store.find(third)?.name == "untitled collection 3")
    }

    @Test func addingSkipsPhotosAlreadyThere() {
        var store = PhotoCollections()
        let id = store.create(named: "Picks")
        let first = store.add([a, b], to: id), second = store.add([b, c], to: id)
        #expect(first == 2 && second == 1)
        #expect(store.find(id)?.paths == [a.path, b.path, c.path])
        let removed = store.remove([b], from: id)
        #expect(removed == 1)
        #expect(store.find(id)?.paths == [a.path, c.path])
    }

    @Test func aParentShowsItsNestedPhotosOnce() {
        var store = PhotoCollections()
        let trips = store.create(named: "Trips")
        let japan = store.create(named: "Japan", in: trips)
        store.add([a, b], to: trips)
        store.add([b, c], to: japan)
        #expect(store.find(trips)?.allPaths == [a.path, b.path, c.path])
    }

    @Test func movingNestsButNeverIntoItself() {
        var store = PhotoCollections()
        let trips = store.create(named: "Trips")
        let japan = store.create(named: "Japan", in: trips)
        let picks = store.create(named: "Picks")
        let nested = store.move(picks, into: japan)
        #expect(nested && store.parent(of: picks) == japan)
        let intoOwnChild = store.move(trips, into: picks)    // picks is inside trips
        let intoItself = store.move(trips, into: trips)
        #expect(!intoOwnChild && !intoItself)
        let toTop = store.move(picks, into: nil)
        #expect(toTop)
        #expect(store.top.map(\.name) == ["Trips", "Picks"])
    }

    @Test func deletingTakesNestedCollectionsToo() {
        var store = PhotoCollections()
        let trips = store.create(named: "Trips")
        let japan = store.create(named: "Japan", in: trips)
        store.delete(trips)
        #expect(store.find(japan) == nil)
        #expect(store.top.isEmpty)
    }

    @Test func savesAndLoads() throws {
        let file = FileManager.default.temporaryDirectory
            .appendingPathComponent("cross-process-tests-\(UUID().uuidString)/collections.json")
        var store = PhotoCollections()
        let trips = store.create(named: "Trips")
        store.add([a], to: store.create(named: "Japan", in: trips))
        try store.save(to: file)
        #expect(PhotoCollections.load(from: file) == store)
        #expect(PhotoCollections.load(from: file.appendingPathExtension("missing")).top.isEmpty)
    }
}
