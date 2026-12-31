import Foundation
import Testing
@testable import Sidecar

@Suite struct SessionEditsTests {
    let a = URL(fileURLWithPath: "/lib/2025/a.NEF", isDirectory: false)
    let b = URL(fileURLWithPath: "/lib/2025/b.NEF", isDirectory: false)
    let c = URL(fileURLWithPath: "/lib/2026/c.NEF", isDirectory: false)

    @Test func newestEditFirst() {
        var s = SessionEdits()
        let t = Date(timeIntervalSince1970: 1_000_000)
        let r1 = s.note(a, edited: true, at: t)
        #expect(r1)
        let r2 = s.note(b, edited: true, at: t.addingTimeInterval(10))
        #expect(r2)
        let r3 = s.note(c, edited: true, at: t.addingTimeInterval(5))
        #expect(r3)
        #expect(s.newestFirst == [b, c, a])
        // Editing again moves it to the front, without adding it twice.
        let r4 = s.note(a, edited: true, at: t.addingTimeInterval(20))
        #expect(!r4)
        #expect(s.newestFirst == [a, b, c])
        #expect(s.count == 3)
    }

    @Test func resetToNoEditsLeaves() {
        var s = SessionEdits()
        s.note(a, edited: true)
        s.note(b, edited: true)
        let r5 = s.note(a, edited: false)
        #expect(r5)
        #expect(s.newestFirst == [b])
        // Saving a photo that was never edited this session changes nothing.
        let r6 = s.note(c, edited: false)
        #expect(!r6)
        #expect(s.count == 1)
    }

    @Test func samemomentByName() {
        var s = SessionEdits()
        let t = Date()
        s.note(b, edited: true, at: t)
        s.note(a, edited: true, at: t)
        #expect(s.newestFirst == [a, b])
    }

    @Test func notFoundOnDisk() {
        // The smart folder's rule finds nothing from the files: the app keeps it.
        #expect(SmartCollection.editedThisSession.photos(among: [a, b], hasEdits: { _ in true }).isEmpty)
        #expect(SmartCollection.editedThisSession.title == "Edited This Session")
    }
}
