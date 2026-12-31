import Foundation
import Testing
@testable import Sidecar

@Suite struct SidebarRootsTests {
    func u(_ path: String) -> URL { URL(fileURLWithPath: path, isDirectory: true) }

    @Test func aParentTakesThePlaceOfTheFoldersInsideIt() {
        let roots = [u("/Lib/Test"), u("/Archive/2024"), u("/Other"), u("/Archive/2025")]
        #expect(SidebarRoots.adding(u("/Archive"), to: roots) == [u("/Lib/Test"), u("/Archive"), u("/Other")])
    }

    @Test func aFolderAlreadyInsideOneChangesNothing() {
        let roots = [u("/Archive")]
        #expect(SidebarRoots.adding(u("/Archive/2025"), to: roots) == roots)
        #expect(SidebarRoots.adding(u("/Archive"), to: roots) == roots)
    }

    @Test func anUnrelatedFolderGoesAtTheEnd() {
        #expect(SidebarRoots.adding(u("/B"), to: [u("/A")]) == [u("/A"), u("/B")])
    }

    @Test func aSimilarNameIsNotInside() {
        // /Archive2 is not inside /Archive.
        #expect(SidebarRoots.adding(u("/Archive"), to: [u("/Archive2")]) == [u("/Archive2"), u("/Archive")])
        #expect(!SidebarRoots.contains(u("/Archive"), u("/Archive2")))
        #expect(SidebarRoots.contains(u("/"), u("/Archive")))
    }
}
