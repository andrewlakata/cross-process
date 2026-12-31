import Foundation
import Testing
@testable import Sidecar

@Suite struct SmartCollectionTests {
    let folder: URL

    init() throws {
        folder = FileManager.default.temporaryDirectory.appendingPathComponent("smart-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    }

    func raw(_ name: String) throws -> URL {
        let url = folder.appendingPathComponent(name)
        try Data([1, 2, 3]).write(to: url)
        return url
    }

    func edit(_ raw: URL, _ settings: EditSettings, modified: Date? = nil) throws {
        try SidecarStore.write(EditDocument(pipelineVersion: 7, settings: settings), for: raw, expectedHash: nil)
        if let modified {
            try FileManager.default.setAttributes([.modificationDate: modified],
                                                  ofItemAtPath: SidecarStore.sidecarURL(for: raw).path)
        }
    }

    func hasSidecar(_ url: URL) -> Bool {
        FileManager.default.fileExists(atPath: SidecarStore.sidecarURL(for: url).path)
    }

    @Test func recentlyEditedIsNewestEditFirst() throws {
        let a = try raw("A.NEF"), b = try raw("B.NEF"), c = try raw("C.NEF"), d = try raw("D.NEF")
        try edit(a, EditSettings(exposureEV: 0.3), modified: Date().addingTimeInterval(-3600))
        try edit(b, EditSettings(contrast: 20), modified: Date().addingTimeInterval(-60))
        // Edited too long ago, and reset to nothing.
        try edit(c, EditSettings(exposureEV: 1), modified: Date().addingTimeInterval(-SmartCollection.window - 3600))
        try edit(d, EditSettings())
        let edited = SmartCollection.recentlyEdited.photos(among: [a, b, c, d], hasEdits: hasSidecar)
        #expect(edited == [b, a])
    }

    @Test func onlyPhotosTheListingSaysHaveEditsAreRead() throws {
        let a = try raw("A.NEF")
        try edit(a, EditSettings(exposureEV: 0.3))
        #expect(SmartCollection.recentlyEdited.photos(among: [a], hasEdits: { _ in false }).isEmpty)
    }

    @Test func lastImportIsTheRecordedPhotosInImportOrder() throws {
        let a = try raw("A.NEF"), b = try raw("B.NEF"), c = try raw("C.NEF")
        let gone = folder.appendingPathComponent("Moved.NEF")
        let record = ImportRecord(files: [c, gone, a])
        let found = SmartCollection.lastImport.photos(among: [a, b, c], hasEdits: hasSidecar, lastImport: record)
        #expect(found == [c, a])
    }

    @Test func importRecordsRoundTrip() throws {
        let a = try raw("A.NEF")
        let file = folder.appendingPathComponent("support/last-import.json")
        #expect(ImportRecord.load(from: file) == nil)
        let record = ImportRecord(date: Date(timeIntervalSince1970: 1_800_000_000), files: [a])
        try record.save(to: file)
        #expect(ImportRecord.load(from: file) == record)
    }

    @Test func withNoRecordTheNewestBatchToArriveIsTheLastImport() throws {
        let a = try raw("A.NEF"), b = try raw("B.NEF")
        let found = SmartCollection.lastImport.photos(among: [a, b], hasEdits: hasSidecar, lastImport: nil)
        #expect(Set(found) == [a, b])
    }
}
