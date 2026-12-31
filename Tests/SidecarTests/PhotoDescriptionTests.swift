import Foundation
import Testing
@testable import Sidecar

@Suite struct PhotoDescriptionTests {
    let folder: URL

    init() throws {
        folder = FileManager.default.temporaryDirectory.appendingPathComponent("description-tests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    }

    var raw: URL { folder.appendingPathComponent("DSC_0001.NEF") }

    /// As Lightroom writes them: language alternatives, a bag of keywords
    /// and the keyword hierarchy, beside its develop settings.
    let lightroomStyle = """
        <x:xmpmeta xmlns:x="adobe:ns:meta/" x:xmptk="Adobe XMP Core 7.0">
         <rdf:RDF xmlns:rdf="http://www.w3.org/1999/02/22-rdf-syntax-ns#">
          <rdf:Description rdf:about=""
            xmlns:xmp="http://ns.adobe.com/xap/1.0/"
            xmlns:crs="http://ns.adobe.com/camera-raw-settings/1.0/"
            xmlns:dc="http://purl.org/dc/elements/1.1/"
            xmlns:lr="http://ns.adobe.com/lightroom/1.0/"
           xmp:Rating="2"
           crs:Exposure2012="+0.35">
           <dc:title>
            <rdf:Alt><rdf:li xml:lang="x-default">Low tide</rdf:li></rdf:Alt>
           </dc:title>
           <dc:description>
            <rdf:Alt><rdf:li xml:lang="fr">Marée basse</rdf:li><rdf:li xml:lang="x-default">The bay at dusk</rdf:li></rdf:Alt>
           </dc:description>
           <dc:subject>
            <rdf:Bag><rdf:li>Paris</rdf:li><rdf:li>France</rdf:li><rdf:li>beach</rdf:li></rdf:Bag>
           </dc:subject>
           <lr:hierarchicalSubject>
            <rdf:Bag><rdf:li>Places|France|Paris</rdf:li><rdf:li>beach</rdf:li></rdf:Bag>
           </lr:hierarchicalSubject>
          </rdf:Description>
         </rdf:RDF>
        </x:xmpmeta>
        """

    func write(_ text: String) throws {
        try Data(text.utf8).write(to: XMPSidecar.url(for: raw))
    }

    func sidecar() throws -> String { try String(contentsOf: XMPSidecar.url(for: raw), encoding: .utf8) }

    @Test func readsLightroomsFields() throws {
        try write(lightroomStyle)
        let d = XMPSidecar.readDescription(for: raw)
        #expect(d.title == "Low tide")
        #expect(d.caption == "The bay at dusk")
        #expect(d.keywords == ["Paris", "France", "beach"])
    }

    @Test func noSidecarReadsAsEmptyAndEmptyWritesNone() throws {
        #expect(XMPSidecar.readDescription(for: raw).isEmpty)
        try XMPSidecar.updateDescription(for: raw) { $0 }
        #expect(!FileManager.default.fileExists(atPath: XMPSidecar.url(for: raw).path))
    }

    @Test func writesAndReadsBack() throws {
        try XMPSidecar.updateDescription(for: raw) { _ in
            PhotoDescription(title: "Pier", caption: "Fog & rain <morning>", keywords: ["sea", "fog"])
        }
        let d = XMPSidecar.readDescription(for: raw)
        #expect(d == PhotoDescription(title: "Pier", caption: "Fog & rain <morning>", keywords: ["sea", "fog"]))
        let text = try sidecar()
        #expect(text.contains("xml:lang=\"x-default\"") || text.contains("xml:lang='x-default'"))
        #expect(text.contains("<rdf:Bag>"))
    }

    /// A rating, develop settings and the other languages stay; a field
    /// left the same is not rewritten.
    @Test func keepsEverythingElse() throws {
        try write(lightroomStyle)
        try XMPSidecar.updateDescription(for: raw) { var d = $0; d.title = "High tide"; return d }
        #expect(XMPSidecar.readRating(for: raw).stars == 2)
        let text = try sidecar()
        #expect(text.contains("+0.35"))
        #expect(text.contains("Marée basse"))
        #expect(XMPSidecar.readDescription(for: raw).title == "High tide")
    }

    @Test func clearingAFieldRemovesIt() throws {
        try write(lightroomStyle)
        try XMPSidecar.updateDescription(for: raw) { var d = $0; d.title = ""; return d }
        #expect(!(try sidecar()).contains("dc:title"))
        #expect(XMPSidecar.readDescription(for: raw).caption == "The bay at dusk")
    }

    /// Removing a keyword drops its path from Lightroom's hierarchy; its
    /// parents, listed as keywords too, go with it only if removed; a new
    /// keyword goes in at the top level.
    @Test func keywordHierarchyFollows() throws {
        try write(lightroomStyle)
        try XMPSidecar.updateDescription(for: raw) { $0.changingKeywords(adding: ["dusk"], removing: ["beach"]) }
        let editor = try {
            let doc = try XMLDocument(data: Data(contentsOf: XMPSidecar.url(for: raw)), options: [.nodePreserveAll])
            return XMPSidecar.Editor(descriptions: XMPSidecar.descriptions(doc))
        }()
        #expect(editor.items("subject", ns: XMPSidecar.dcNS) == ["Paris", "France", "dusk"])
        #expect(editor.items("hierarchicalSubject", ns: XMPSidecar.lrNS) == ["Places|France|Paris", "dusk"])
    }

    @Test func keywordsAreUniqueIgnoringCase() {
        let d = PhotoDescription(keywords: [" Sea", "sea", "", "fog "])
        #expect(d.keywords == ["Sea", "fog"])
        #expect(d.changingKeywords(adding: ["FOG", "rain"], removing: ["SEA"]).keywords == ["fog", "rain"])
    }
}
