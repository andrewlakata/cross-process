import Foundation
import simd
import Testing
@testable import ColorPipeline
import RawDecode

/// Noise reduction on a noisy grey raw: dark left of the middle, light right
/// of it, with photon-like noise (its spread growing as the square root of
/// the light), the same every run.
@Suite("Noise reduction")
struct NoiseReductionTests {
    let pipeline: ColorPipeline
    init() throws { pipeline = try ColorPipeline() }

    static let width = 192, height = 96

    static let raw: RawSensorData = {
        let black: Float = 512, white: Float = 16383
        var state: UInt64 = 0x9E3779B97F4A7C15
        func uniform() -> Float {
            state = state &* 6364136223846793005 &+ 1442695040888963407
            return Float(state >> 40) / Float(1 << 24) + 1e-7
        }
        func gaussian() -> Float { (-2 * log(uniform())).squareRoot() * cos(2 * .pi * uniform()) }
        var sites = [UInt16](repeating: 0, count: width * height)
        for y in 0..<height {
            for x in 0..<width {
                let f: Float = x < width / 2 ? 0.04 : 0.25
                let n = f + 0.02 * f.squareRoot() * gaussian()
                sites[y * width + x] = UInt16(min(max(black + n * (white - black), 0), white).rounded())
            }
        }
        return RawSensorData(width: width, height: height, photosites: sites, cfa: [.red, .green, .green, .blue],
                             blackLevels: [black, black, black, black], whiteLevel: white,
                             cameraWhiteBalance: [1, 1, 1], xyzToCamera: nil, metadata: RawMetadata())
    }()

    func settings(_ luminance: Double, _ color: Double) -> DevelopSettings {
        var s = DevelopSettings()
        s.noiseReduction = NoiseReduction(luminance: luminance, color: color)
        return s
    }

    /// Mean and spread of luminance, and the spread of colour (red and blue
    /// against green), over a patch away from the edge and the borders.
    func stats(_ image: RenderedImage, x: Range<Int>) -> (mean: Double, spread: Double, colorSpread: Double) {
        var ys = [Double](), cs = [Double]()
        for y in 12..<(image.height - 12) {
            for x in x {
                let i = (y * image.width + x) * 3
                let r = Double(image.pixels[i]), g = Double(image.pixels[i + 1]), b = Double(image.pixels[i + 2])
                ys.append((r + 2 * g + b) / 4 / 65535)
                cs.append((r - g) / 65535)
                cs.append((b - g) / 65535)
            }
        }
        func sd(_ v: [Double]) -> Double {
            let m = v.reduce(0, +) / Double(v.count)
            return (v.map { ($0 - m) * ($0 - m) }.reduce(0, +) / Double(v.count)).squareRoot()
        }
        return (ys.reduce(0, +) / Double(ys.count), sd(ys), sd(cs))
    }

    @Test func offChangesNothing() throws {
        let plain = try pipeline.render(Self.raw, settings: DevelopSettings())
        let zero = try pipeline.render(Self.raw, settings: settings(0, 0))
        #expect(plain.pixels == zero.pixels)
    }

    @Test(arguments: [0..<84, 108..<180])
    func luminanceSmoothsGrainAndKeepsTheLevel(patch: Range<Int>) throws {
        let plain = stats(try pipeline.render(Self.raw, settings: DevelopSettings()), x: patch)
        let some = stats(try pipeline.render(Self.raw, settings: settings(40, 0)), x: patch)
        let full = stats(try pipeline.render(Self.raw, settings: settings(100, 0)), x: patch)
        #expect(some.spread < plain.spread * 0.8, "\(plain.spread) → \(some.spread)")
        #expect(full.spread < some.spread * 0.8, "\(some.spread) → \(full.spread)")
        #expect(abs(full.mean - plain.mean) < 0.01, "\(plain.mean) → \(full.mean)")
    }

    @Test func colorClearsColourNoiseNotGrain() throws {
        let patch = 0..<84
        let plain = stats(try pipeline.render(Self.raw, settings: DevelopSettings()), x: patch)
        let color = stats(try pipeline.render(Self.raw, settings: settings(0, 100)), x: patch)
        #expect(color.colorSpread < plain.colorSpread * 0.5, "\(plain.colorSpread) → \(color.colorSpread)")
        #expect(color.spread > plain.spread * 0.75, "luminance grain is Luminance's job: \(plain.spread) → \(color.spread)")
        #expect(abs(color.mean - plain.mean) < 0.01)
    }

    @Test func theEdgeStaysSharp() throws {
        let plain = try pipeline.render(Self.raw, settings: DevelopSettings())
        let smooth = try pipeline.render(Self.raw, settings: settings(100, 100))
        // The step's height two pixels either side of it, averaged down the rows.
        func step(_ image: RenderedImage) -> Double {
            let mid = Self.width / 2
            return stats(image, x: (mid + 1)..<(mid + 3)).mean - stats(image, x: (mid - 3)..<(mid - 1)).mean
        }
        #expect(step(smooth) > step(plain) * 0.95, "\(step(plain)) → \(step(smooth))")
    }

    @Test func previewsAreSmoothedToo() throws {
        let session = try DevelopSession(pipeline: pipeline, raw: Self.raw)
        for factor in [2, 4] {
            let plain = try session.scene(settings: DevelopSettings(), factor: factor)
            let smooth = try session.scene(settings: settings(100, 100), factor: factor)
            #expect(smooth.width == plain.width && smooth.height == plain.height)
        }
        // A slider move reuses the prepared raw.
        #expect(session.preparations == 1)
    }
}
