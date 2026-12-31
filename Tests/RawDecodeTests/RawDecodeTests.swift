import Foundation
import Testing
@testable import RawDecode

/// Raw files are large and often private, so they stay out of the repo.
/// Point CROSS_PROCESS_SAMPLE_RAW at one to run these tests.
private let sampleRaw: URL? = ProcessInfo.processInfo.environment["CROSS_PROCESS_SAMPLE_RAW"]
    .map { URL(fileURLWithPath: $0) }

/// Or CROSS_PROCESS_SAMPLE_FOLDER at a folder of them, for the header test.
private let sampleFolder: [URL] = ProcessInfo.processInfo.environment["CROSS_PROCESS_SAMPLE_FOLDER"].map { path in
    let all = FileManager.default.enumerator(at: URL(fileURLWithPath: path), includingPropertiesForKeys: nil)?
        .compactMap { $0 as? URL } ?? []
    return all.filter { ["nef", "cr2", "cr3", "arw", "dng", "raf", "orf", "rw2"].contains($0.pathExtension.lowercased()) }
} ?? []

@Suite struct RawDecodeTests {
    @Test func garbageHasNoHeader() {
        #expect(throws: RawDecodeError.self) { try RawDecoder.header(of: Data(repeating: 7, count: 4096)) }
    }

    /// The header read gives what unpacking the whole raw does, for the
    /// photo's details and its as-shot white balance.
    @Test(.enabled(if: sampleRaw != nil || !sampleFolder.isEmpty,
                   "set CROSS_PROCESS_SAMPLE_RAW to a raw file or CROSS_PROCESS_SAMPLE_FOLDER to a folder"))
    func headerMatchesTheUnpackedRaw() throws {
        for url in (sampleRaw.map { [$0] } ?? []) + sampleFolder {
            let header = try RawDecoder.header(of: url)
            let full = try RawDecoder.sensorData(try RawDecoder.load(url))
            #expect(header.metadata == full.metadata, "\(url.lastPathComponent)")
            #expect(header.cameraWhiteBalance == full.cameraWhiteBalance, "\(url.lastPathComponent)")
            #expect(header.xyzToCamera == full.xyzToCamera, "\(url.lastPathComponent)")
        }
    }

    @Test func garbageIsRejected() {
        #expect(throws: RawDecodeError.self) {
            try RawDecoder.decodeLinear(Data(repeating: 7, count: 4096))
        }
    }

    @Test(.enabled(if: sampleRaw != nil, "set CROSS_PROCESS_SAMPLE_RAW to a raw file"))
    func decodesSample() throws {
        let data = try RawDecoder.load(try #require(sampleRaw))
        let meta = try RawDecoder.metadata(of: data)
        #expect(!meta.make.isEmpty)
        let image = try RawDecoder.decodeLinear(data, halfSize: true)
        #expect(image.width > 0 && image.height > 0)
        #expect(image.pixels.count == image.width * image.height * 3)
        #expect(image.pixels.contains { $0 > 0 })
    }
}
