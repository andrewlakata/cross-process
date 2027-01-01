import ColorPipeline
import CoreGraphics
import Foundation
import ImageIO
import RawDecode
import Testing
import UniformTypeIdentifiers

/// Auto exposure on a JPEG: its exposure is the slider alone, with none of a
/// raw's baseline, and it has no room past white.
@Suite struct DisplayImageAutoExposureTests {
    let pipeline: ColorPipeline
    init() throws { pipeline = try ColorPipeline() }

    /// A textured scene at a given brightness (sRGB-encoded value of its mid tones).
    static func jpeg(mid: Double, sky: Bool) throws -> URL {
        let w = 600, h = 400
        var bytes = [UInt8](repeating: 255, count: w * h * 4)
        var seed: UInt64 = 7
        for y in 0..<h { for x in 0..<w {
            seed = seed &* 6364136223846793005 &+ 1442695040888963407
            let noise = Double(seed >> 40) / Double(1 << 24) - 0.5
            let v = sky && y < h / 4 ? 0.97 + 0.03 * noise : max(0, min(1, mid * (1 + 0.8 * noise) * (0.6 + 0.8 * Double(x) / Double(w))))
            let i = (y * w + x) * 4
            bytes[i] = UInt8(v * 255); bytes[i+1] = UInt8(v * 0.95 * 255); bytes[i+2] = UInt8(v * 0.9 * 255)
        }}
        let ctx = CGContext(data: &bytes, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4,
                            space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)!
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("cp-auto-\(UUID().uuidString).jpg")
        let d = CGImageDestinationCreateWithURL(url as CFURL, UTType.jpeg.identifier as CFString, 1, nil)!
        CGImageDestinationAddImage(d, ctx.makeImage()!, nil); CGImageDestinationFinalize(d)
        return url
    }

    /// The mean of the developed image's green, display-encoded, after Auto.
    private func afterAuto(mid: Double, sky: Bool = false) throws -> (ev: Float, mean: Double) {
        let url = try Self.jpeg(mid: mid, sky: sky)
        defer { try? FileManager.default.removeItem(at: url) }
        let session = try DevelopSession(pipeline: pipeline, image: try ImageDecoder.decode(url))
        var settings = DevelopSettings()
        let scene = try session.scene(settings: settings, factor: 1)
        let ev = try #require(try pipeline.autoExposure(scene, settings: settings))
        settings.exposureEV = ev
        let image = try session.developed(scene, settings: settings)
        var sum = 0.0
        for i in stride(from: 1, to: image.pixels.count, by: 3) { sum += Double(image.pixels[i]) / 65535 }
        return (ev, sum / Double(image.pixels.count / 3))
    }

    /// Dim, normal and bright JPEGs all come out near middle grey (about
    /// 0.46 encoded), not the stop and a quarter darker they once did.
    @Test func autoBringsJPEGsToMiddleGrey() throws {
        for mid in [0.12, 0.25, 0.45, 0.7] {
            let result = try afterAuto(mid: mid)
            #expect(result.mean > 0.42 && result.mean < 0.53, "mid \(mid): \(result)")
        }
        // A well exposed one is left about as it is.
        #expect(abs(try afterAuto(mid: 0.45).ev) < 0.5)
    }

    /// A dark JPEG with a bright sky isn't brightened into a blown-out sky.
    @Test func autoKeepsAJPEGsHighlightsAtWhite() throws {
        #expect(try afterAuto(mid: 0.12, sky: true).ev <= 0.2)
    }
}
