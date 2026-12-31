import Foundation
import RawDecode
import simd
import Testing
@testable import ColorPipeline

/// X-Trans sensors: a synthetic scene of known camera RGB, sampled through
/// a real X-Trans pattern, demosaiced and binned on the GPU, and checked
/// against the scene.
@Suite(.serialized) struct XTransTests {
    let pipeline: ColorPipeline
    init() throws { pipeline = try ColorPipeline() }

    static let black: Float = 1024, white: Float = 16383

    /// Fujifilm's 6x6 pattern, as LibRaw reports it for X-Trans II to V
    /// sensors: 20 green, 8 red and 8 blue photosites in every tile.
    static let xtrans: [[RawSensorData.Channel]] = [
        [.green, .green, .red, .green, .green, .blue],
        [.green, .green, .blue, .green, .green, .red],
        [.blue, .red, .green, .red, .blue, .green],
        [.green, .green, .blue, .green, .green, .red],
        [.green, .green, .red, .green, .green, .blue],
        [.red, .blue, .green, .blue, .red, .green],
    ]

    /// The pattern as seen from a crop that starts `shift` photosites in,
    /// as a camera's visible area can.
    static func pattern(shift: (x: Int, y: Int)) -> [RawSensorData.Channel] {
        (0..<6).flatMap { y in (0..<6).map { x in xtrans[(y + shift.y) % 6][(x + shift.x) % 6] } }
    }

    static func raw(width: Int, height: Int, shift: (x: Int, y: Int) = (0, 0),
                    scene: (Int, Int) -> SIMD3<Float>) -> (RawSensorData, [SIMD3<Float>]) {
        let cfa = pattern(shift: shift)
        var sites = [UInt16](), truth = [SIMD3<Float>]()
        for y in 0..<height {
            for x in 0..<width {
                let rgb = scene(x, y)
                truth.append(rgb)
                let v = rgb[Int(cfa[(y % 6) * 6 + x % 6].rawValue)]
                sites.append(UInt16((black + v * (white - black)).rounded()))
            }
        }
        let raw = RawSensorData(width: width, height: height, photosites: sites, cfa: cfa,
                                blackLevels: [Float](repeating: black, count: 36), whiteLevel: white,
                                cameraWhiteBalance: [1, 1, 1], xyzToCamera: nil, metadata: RawMetadata())
        return (raw, truth)
    }

    /// Soft gradients, a hard vertical edge between two colors, and a
    /// diagonal one: what a demosaic has to get right.
    static func scene(_ x: Int, _ y: Int) -> SIMD3<Float> {
        let fx = Float(x) / 96, fy = Float(y) / 72
        var rgb = SIMD3<Float>(0.2 + 0.4 * fx, 0.3 + 0.2 * fy, 0.5 - 0.3 * fx * fy)
        if x >= 48 { rgb = SIMD3(0.7, 0.25, 0.1) + 0.1 * fy }
        if x + y >= 100 { rgb = SIMD3(0.1, 0.35, 0.6) }
        return rgb
    }

    @Test func thePatternTableHoldsBothKindsOfSensor() {
        let bayer = RawSensorData(width: 2, height: 2, photosites: [0, 0, 0, 0], cfa: [.red, .green, .green, .blue],
                                  blackLevels: [1, 2, 3, 4], whiteLevel: 100, cameraWhiteBalance: [1, 1, 1],
                                  xyzToCamera: nil, metadata: RawMetadata())
        let table = ColorPipeline.pattern(bayer)
        #expect(table.count == 36 + 36 * 4 * 3)
        let black = table[36..<180].withUnsafeBytes { Array($0.bindMemory(to: Float.self)) }
        for y in 0..<6 {
            for x in 0..<6 {
                #expect(table[y * 6 + x] == bayer.cfa[(y & 1) * 2 + (x & 1)].rawValue)
                #expect(black[y * 6 + x] == bayer.blackLevels[(y & 1) * 2 + (x & 1)])
            }
        }
        let (xt, _) = Self.raw(width: 6, height: 6) { _, _ in .one }
        #expect(xt.isXTrans && xt.patternSize == 6)
        #expect(Array(ColorPipeline.pattern(xt)[0..<36]) == xt.cfa.map(\.rawValue))
    }

    @Test(arguments: [(0, 0), (2, 3), (5, 1)])
    func aFlatColorComesBackExactly(shift: (Int, Int)) throws {
        let color = SIMD3<Float>(0.62, 0.41, 0.18)
        let (raw, _) = Self.raw(width: 30, height: 24, shift: shift) { _, _ in color }
        let out = try pipeline.sceneRGB(raw)
        let worst = out.rgb.map { simd_reduce_max(abs($0 - color)) }.max()!
        #expect(worst < 0.002, "worst error \(worst)")
    }

    @Test(arguments: [(0, 0), (2, 3)])
    func gradientsAndEdgesComeBackClose(shift: (Int, Int)) throws {
        let (raw, truth) = Self.raw(width: 96, height: 72, shift: shift, scene: Self.scene)
        let out = try pipeline.sceneRGB(raw)
        var squared = 0.0, count = 0, smoothWorst: Float = 0
        for y in 0..<72 {
            for x in 0..<96 {
                let i = y * 96 + x
                let d = out.rgb[i] - truth[i]
                squared += Double(simd_length_squared(d)) / 3
                count += 1
                // Three photosites clear of either edge: the gradients alone.
                if x < 45, x + y < 97 { smoothWorst = max(smoothWorst, simd_reduce_max(abs(d))) }
            }
        }
        let psnr = 10 * log10(1 / (squared / Double(count)))
        #expect(smoothWorst < 0.01, "worst on the gradients \(smoothWorst)")
        #expect(psnr > 40, "PSNR \(psnr) dB")
    }

    @Test(arguments: [2, 3, 4, 5])
    func everyBinnedPixelHasAllThreeColors(factor: Int) throws {
        let color = SIMD3<Float>(0.3, 0.5, 0.7)
        let (raw, _) = Self.raw(width: 60, height: 42, shift: (1, 4)) { _, _ in color }
        let out = try pipeline.sceneRGB(raw, factor: factor)
        #expect(out.width == 60 / factor && out.height == 42 / factor)
        let worst = out.rgb.map { simd_reduce_max(abs($0 - color)) }.max()!
        #expect(worst < 0.002, "worst error \(worst)")
    }
}
