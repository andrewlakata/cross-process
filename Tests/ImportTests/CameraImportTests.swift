import Foundation
import Import
import Testing

/// A camera's photos aren't files on this Mac: they're named by camera
/// URLs, fetched into a temporary file to copy, and compared through a
/// reader for the "already imported" check.
@Suite struct CameraImportTests {
    func scratch() throws -> URL {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("cp-camera-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    @Test func aCameraPhotoKeepsItsNameAndFolder() {
        let url = ImportSource.cameraFile(camera: "0A1B-CAM", path: "/DCIM/100NZ F/DSC_0001.NEF")
        #expect(url.scheme == ImportSource.cameraScheme)
        #expect(url.host == "0a1b-cam")
        #expect(url.lastPathComponent == "DSC_0001.NEF")
        #expect(url.pathExtension == "NEF")
        #expect(url.deletingLastPathComponent().lastPathComponent == "100NZ F")
        #expect(ImportSource.camera(id: "0A1B-CAM", name: "Z f").kind == .camera)
    }

    @Test func cameraPhotosArePlannedAsACardsWould() {
        let time = CaptureTime(year: 2026, month: 12, day: 28, hour: 14, minute: 3, second: 22)
        func photo(_ path: String, raw: Bool) -> ImportCandidate {
            ImportCandidate(source: ImportSource.cameraFile(camera: "cam", path: path), size: 100,
                            captureTime: time, fileTime: time, isRaw: raw)
        }
        var settings = ImportSettings()
        settings.includeJPEGs = true
        let plan = ImportPlanner.plan([photo("/DCIM/100/DSC_0001.NEF", raw: true), photo("/DCIM/100/DSC_0001.JPG", raw: false)],
                                      settings: settings, existingSize: { _ in nil })
        #expect(plan.map(\.name).sorted() == ["20261228-DSC_0001.JPG", "20261228-DSC_0001.NEF"])
        #expect(Set(plan.map(\.folder)) == ["2026/2026-12/2026-12-28"])
    }

    @Test func aFetchedFileIsCopiedThenDeleted() throws {
        let dir = try scratch()
        defer { try? FileManager.default.removeItem(at: dir) }
        let library = dir.appendingPathComponent("Library")
        let bytes = Data((0..<5000).map { UInt8($0 % 251) })
        let candidate = ImportCandidate(source: ImportSource.cameraFile(camera: "cam", path: "/DCIM/DSC_1.NEF"),
                                        size: Int64(bytes.count), captureTime: nil, fileTime: CaptureTime(Date()), isRaw: true)
        let planned = ImportPlanner.plan([candidate], settings: ImportSettings(), existingSize: { _ in nil })
        let fetched = dir.appendingPathComponent("staged.NEF")
        let outcomes = ImportCopier.run(planned, libraryRoot: library, backupRoot: nil, fetch: { _ in
            try bytes.write(to: fetched)
            return fetched
        })
        #expect(outcomes[candidate.source] == .imported)
        let copy = library.appendingPathComponent(planned[0].relativePath)
        #expect(try Data(contentsOf: copy) == bytes)
        #expect(!FileManager.default.fileExists(atPath: fetched.path))
    }

    @Test func aFailedFetchFailsThatFileOnly() throws {
        let dir = try scratch()
        defer { try? FileManager.default.removeItem(at: dir) }
        struct Unplugged: Error {}
        let candidate = ImportCandidate(source: ImportSource.cameraFile(camera: "cam", path: "/DCIM/DSC_2.NEF"),
                                        size: 10, captureTime: nil, fileTime: CaptureTime(Date()), isRaw: true)
        let planned = ImportPlanner.plan([candidate], settings: ImportSettings(), existingSize: { _ in nil })
        let outcomes = ImportCopier.run(planned, libraryRoot: dir, backupRoot: nil, fetch: { _ in throw Unplugged() })
        guard case .failed = outcomes[candidate.source] else { Issue.record("not failed"); return }
    }

    @Test func aCameraPhotoAlreadyInTheLibraryIsFoundByItsBytes() throws {
        let dir = try scratch()
        defer { try? FileManager.default.removeItem(at: dir) }
        let size = LibraryIndex.sample * 3
        let bytes = Data((0..<size).map { UInt8(($0 * 7) % 256) })
        try FileManager.default.createDirectory(at: dir.appendingPathComponent("2026"), withIntermediateDirectories: true)
        try bytes.write(to: dir.appendingPathComponent("2026/renamed.NEF"))
        let index = LibraryIndex(root: dir)
        let candidate = ImportCandidate(source: ImportSource.cameraFile(camera: "cam", path: "/DCIM/DSC_3.NEF"),
                                        size: Int64(size), captureTime: nil, fileTime: CaptureTime(Date()), isRaw: true)
        // What the camera reader gives back: the ranges endRanges names.
        func read(_ c: ImportCandidate) -> Data? {
            LibraryIndex.endRanges(size: c.size).reduce(into: Data()) { out, r in
                out.append(bytes[Int(r.offset)..<Int(r.offset + r.length)])
            }
        }
        #expect(index.copy(of: candidate, ends: read) == "2026/renamed.NEF")
        var changed = bytes
        changed[size - 1] ^= 0xFF
        #expect(index.copy(of: candidate, ends: { _ in
            LibraryIndex.endRanges(size: Int64(size)).reduce(into: Data()) { out, r in
                out.append(changed[Int(r.offset)..<Int(r.offset + r.length)])
            }
        }) == nil)
        #expect(LibraryIndex.endRanges(size: 10).map(\.length) == [10])
    }
}
