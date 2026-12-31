import Foundation
import Testing
@testable import Sidecar

@Suite struct MissingPhotosTests {
    @Test func offlineVolumesAreToldApartFromPhotosThatAreGone() {
        let there: Set<String> = ["/Volumes/Card", "/Users/me/Pictures/a.NEF"]
        let missing = MissingPhotos.find(["/Users/me/Pictures/a.NEF",          // there
                                          "/Users/me/Pictures/b.NEF",          // gone
                                          "/Volumes/Archive Disk/2025/c.NEF", // archive not connected
                                          "/Volumes/Archive Disk/2025/d.NEF",
                                          "/Volumes/Card/e.NEF"]) { there.contains($0) }  // card there, file gone
        #expect(missing.offline == ["Archive Disk": ["/Volumes/Archive Disk/2025/c.NEF",
                                                     "/Volumes/Archive Disk/2025/d.NEF"]])
        #expect(missing.gone == ["/Users/me/Pictures/b.NEF", "/Volumes/Card/e.NEF"])
        #expect(missing.summary == "2 photos are on Archive Disk, which isn't connected; 2 photos can't be found.")
    }

    @Test func summariesReadNaturally() {
        #expect(MissingPhotos().summary == nil)
        #expect(MissingPhotos(gone: ["/a"]).summary == "1 photo can't be found.")
        #expect(MissingPhotos(offline: ["A": ["/Volumes/A/x"], "B": ["/Volumes/B/y", "/Volumes/B/z"]]).summary
                == "3 photos are on A and B, which aren't connected.")
    }

    @Test func removingMissingPhotosReachesNestedCollections() {
        var all = PhotoCollections()
        let trip = all.create(named: "Trip")
        let day = all.create(named: "Day One", in: trip)
        let other = all.create(named: "Other")
        let gone = URL(fileURLWithPath: "/a/gone.NEF"), kept = URL(fileURLWithPath: "/a/kept.NEF")
        _ = all.add([gone, kept], to: trip)
        _ = all.add([gone], to: day)
        _ = all.add([gone], to: other)
        #expect(all.removeEverywhere([gone.path], under: trip) == 2)
        #expect(all.find(trip)?.paths == [kept.path])
        #expect(all.find(day)?.paths == [])
        #expect(all.find(other)?.paths == [gone.path])     // not under Trip: left alone
    }

    @Test func collectionsHoldingAFoldersPhotosAreNamed() {
        var all = PhotoCollections()
        let a = all.create(named: "Wedding"), b = all.create(named: "Trip")
        _ = all.add([URL(fileURLWithPath: "/Volumes/Archive/2025/x.NEF")], to: a)
        _ = all.add([URL(fileURLWithPath: "/Volumes/Archive2/y.NEF")], to: b)
        #expect(all.holding(photosIn: URL(fileURLWithPath: "/Volumes/Archive", isDirectory: true)) == ["Wedding"])
    }
}
