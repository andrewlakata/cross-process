import Foundation
import Testing
@testable import Sidecar

@Suite struct XMPSidecarTests {
    let folder: URL

    init() throws {
        folder = FileManager.default.temporaryDirectory.appendingPathComponent("xmp-tests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    }

    var raw: URL { folder.appendingPathComponent("DSC_0001.NEF") }

    /// A sidecar as another app might leave it: its own develop settings,
    /// keywords, and the rating as an attribute.
    let lightroomStyle = """
        <x:xmpmeta xmlns:x="adobe:ns:meta/" x:xmptk="Adobe XMP Core 7.0">
         <rdf:RDF xmlns:rdf="http://www.w3.org/1999/02/22-rdf-syntax-ns#">
          <rdf:Description rdf:about=""
            xmlns:xmp="http://ns.adobe.com/xap/1.0/"
            xmlns:crs="http://ns.adobe.com/camera-raw-settings/1.0/"
            xmlns:dc="http://purl.org/dc/elements/1.1/"
           xmp:Rating="2"
           crs:Exposure2012="+0.35"
           crs:Temperature="5600">
           <dc:subject>
            <rdf:Bag><rdf:li>beach</rdf:li></rdf:Bag>
           </dc:subject>
          </rdf:Description>
         </rdf:RDF>
        </x:xmpmeta>
        """

    @Test func sidecarNameMatchesOtherApps() {
        #expect(XMPSidecar.url(for: raw).lastPathComponent == "DSC_0001.xmp")
        #expect(XMPSidecar.url(for: folder.appendingPathComponent("DSC_0001.JPG")) == XMPSidecar.url(for: raw))
    }

    @Test func usesAnExistingUppercaseSidecar() throws {
        try Data(lightroomStyle.utf8).write(to: folder.appendingPathComponent("DSC_0001.XMP"))
        #expect(XMPSidecar.url(for: raw).lastPathComponent == "DSC_0001.XMP")
        #expect(XMPSidecar.readRating(for: raw).stars == 2)
    }

    @Test func unratedPhotosGetNoFile() throws {
        try XMPSidecar.write(.unrated, for: raw)
        #expect(!FileManager.default.fileExists(atPath: XMPSidecar.url(for: raw).path))
        #expect(XMPSidecar.readRating(for: raw) == .unrated)
    }

    @Test(arguments: [PhotoRating(stars: 4), PhotoRating(stars: 3, flag: .pick), PhotoRating(flag: .reject),
                      PhotoRating(stars: 0, flag: .pick), PhotoRating(stars: 5)])
    func roundTrips(_ rating: PhotoRating) throws {
        try XMPSidecar.write(rating, for: raw)
        #expect(XMPSidecar.readRating(for: raw) == rating)
    }

    @Test func rejectIsTheStandardMinusOne() throws {
        try XMPSidecar.write(PhotoRating(stars: 4, flag: .reject), for: raw)
        let text = try String(contentsOf: XMPSidecar.url(for: raw), encoding: .utf8)
        #expect(text.contains("xmp:Rating=\"-1\"") || text.contains("xmp:Rating='-1'"))
        #expect(text.hasPrefix("<?xpacket"))
        #expect(XMPSidecar.readRating(for: raw) == PhotoRating(flag: .reject))
    }

    @Test func keepsEverythingElseInAnotherAppsSidecar() throws {
        let url = XMPSidecar.url(for: raw)
        try Data(lightroomStyle.utf8).write(to: url)
        try XMPSidecar.write(PhotoRating(stars: 4, flag: .pick), for: raw)
        let text = try String(contentsOf: url, encoding: .utf8)
        #expect(text.contains("crs:Exposure2012=\"+0.35\""))
        #expect(text.contains("crs:Temperature=\"5600\""))
        #expect(text.contains("<rdf:li>beach</rdf:li>"))
        #expect(text.contains("xmp:Rating=\"4\""))
        #expect(!text.contains("xmp:Rating=\"2\""))
        #expect(XMPSidecar.readRating(for: raw) == PhotoRating(stars: 4, flag: .pick))

        // Unflagging removes our property and nothing else.
        try XMPSidecar.write(PhotoRating(stars: 4), for: raw)
        let after = try String(contentsOf: url, encoding: .utf8)
        #expect(!after.contains("Pick"))
        #expect(after.contains("crs:Exposure2012"))
    }

    @Test func updatesARatingWrittenAsAnElement() throws {
        let url = XMPSidecar.url(for: raw)
        try Data("""
            <x:xmpmeta xmlns:x="adobe:ns:meta/">
             <rdf:RDF xmlns:rdf="http://www.w3.org/1999/02/22-rdf-syntax-ns#">
              <rdf:Description rdf:about="" xmlns:xmp="http://ns.adobe.com/xap/1.0/">
               <xmp:Rating>3</xmp:Rating>
              </rdf:Description>
             </rdf:RDF>
            </x:xmpmeta>
            """.utf8).write(to: url)
        #expect(XMPSidecar.readRating(for: raw).stars == 3)
        try XMPSidecar.write(PhotoRating(stars: 1), for: raw)
        let text = try String(contentsOf: url, encoding: .utf8)
        #expect(text.contains("<xmp:Rating>1</xmp:Rating>"))
        #expect(!text.contains("xmp:Rating=\""))   // not written twice
    }

    @Test func unreadableSidecarsAreLeftAlone() throws {
        let url = XMPSidecar.url(for: raw)
        try Data("not xml at all".utf8).write(to: url)
        #expect(XMPSidecar.readRating(for: raw) == .unrated)
        #expect(throws: XMPSidecarError.unreadable) { try XMPSidecar.write(PhotoRating(stars: 2), for: raw) }
        #expect(try String(contentsOf: url, encoding: .utf8) == "not xml at all")
    }
}

