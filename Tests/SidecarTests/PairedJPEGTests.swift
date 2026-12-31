import Foundation
import Sidecar
import Testing

@Suite struct PairedJPEGTests {
    @Test func aJPEGBesideItsRawIsLeftOut() {
        let names = ["DSC_1.NEF", "DSC_1.JPG", "DSC_2.jpg", "IMG_3.jpeg", "IMG_3.CR3", "DSC_4.NEF"]
        #expect(PairedJPEG.withoutPaired(names) == ["DSC_1.NEF", "DSC_2.jpg", "IMG_3.CR3", "DSC_4.NEF"])
    }

    @Test func onlyTheSameFolderPairs() {
        let urls = [URL(fileURLWithPath: "/a/DSC_1.NEF"), URL(fileURLWithPath: "/b/DSC_1.JPG"),
                    URL(fileURLWithPath: "/a/DSC_1.jpg")]
        #expect(PairedJPEG.withoutPaired(urls).map(\.path) == ["/a/DSC_1.NEF", "/b/DSC_1.JPG"])
    }

    @Test func aJPEGsWhiteBalanceShiftIsKept() throws {
        var settings = EditSettings()
        settings.whiteBalance = .shift(temperature: 25, tint: -10)
        let data = try JSONEncoder().encode(settings)
        #expect(try JSONDecoder().decode(EditSettings.self, from: data).whiteBalance == .shift(temperature: 25, tint: -10))
    }
}
