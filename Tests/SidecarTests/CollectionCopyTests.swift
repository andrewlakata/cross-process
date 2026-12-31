import Foundation
import Testing
@testable import Sidecar

/// Virtual copies in collections: kept as copies, found by their photo's file.
@Suite struct CollectionCopyTests {
    let photo = URL(fileURLWithPath: "/Volumes/Archive Disk/2026/DSC_1.NEF")

    @Test func aCopysKeyKeepsItsNumberAndComesBack() {
        let copy = photo.virtualCopy(2)
        let key = PhotoCollections.key(copy)
        #expect(key == "/Volumes/Archive Disk/2026/DSC_1.NEF#copy-2")
        #expect(PhotoCollections.url(forKey: key) == copy)
        #expect(PhotoCollections.filePath(ofKey: key) == photo.path)
        #expect(PhotoCollections.key(photo) == photo.path)
        #expect(PhotoCollections.url(forKey: photo.path) == photo)
        // A file whose name merely has a "#" in it is a photo, not a copy.
        #expect(PhotoCollections.filePath(ofKey: "/a/Party #copy-two.NEF") == "/a/Party #copy-two.NEF")
    }

    @Test func aCopyAndItsPhotoAreBothInACollection() {
        var all = PhotoCollections()
        let id = all.create(named: "Picks")
        #expect(all.add([photo, photo.virtualCopy(1)], to: id) == 2)
        #expect(all.add([photo.virtualCopy(1)], to: id) == 0)
        #expect(all.remove([photo], from: id) == 1)
        #expect(all.find(id)?.paths == [PhotoCollections.key(photo.virtualCopy(1))])
    }

    @Test func aCopySortsBesideItsPhotoByTheFilesTime() {
        var all = PhotoCollections()
        let early = URL(fileURLWithPath: "/a/DSC_9.NEF")
        all.noteTaken([photo.path: "20260102120000", early.path: "20260101120000"])
        let keys = [photo.virtualCopy(1), photo, early].map(PhotoCollections.key)
        #expect(all.chronological(keys) == [early.path, photo.path, PhotoCollections.key(photo.virtualCopy(1))])
        // Its time is kept while only the copy is in a collection.
        let id = all.create(named: "Copies")
        all.add([photo.virtualCopy(1)], to: id)
        all.pruneTaken()
        #expect(all.taken?[photo.path] != nil)
    }

    @Test func removingACopyTakesItOutOfEveryCollection() {
        var all = PhotoCollections()
        let a = all.create(named: "A"), b = all.create(named: "B")
        let inner = all.create(named: "Inner", in: a)
        let copy = photo.virtualCopy(3)
        all.add([copy, photo], to: a)
        all.add([copy], to: b)
        all.add([copy], to: inner)
        #expect(all.removeFromAll([PhotoCollections.key(copy)]) == 3)
        #expect(all.find(a)?.paths == [photo.path])
        #expect(all.find(b)?.paths.isEmpty == true)
    }
}
