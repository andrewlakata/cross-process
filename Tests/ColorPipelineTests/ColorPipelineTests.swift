import Foundation
import RawDecode
import simd
import Testing
@testable import ColorPipeline

// All tests use synthetic sensor data: known inputs, exact expected outputs.

@Suite struct ColorMathTests {
    @Test func rec2020WhiteIsD65() {
        let white = ColorMath.rec2020ToXYZ * SIMD3<Double>(1, 1, 1)
        #expect(abs(white.x - 0.9505) < 0.001)
        #expect(abs(white.y - 1.0) < 0.001)
        #expect(abs(white.z - 1.089) < 0.001)
    }

    @Test func neutralStaysNeutralFromRec2020ToP3() {
        let grey = ColorMath.rec2020ToDisplayP3 * SIMD3<Double>(0.5, 0.5, 0.5)
        #expect(abs(grey.x - 0.5) < 1e-6 && abs(grey.y - 0.5) < 1e-6 && abs(grey.z - 0.5) < 1e-6)
    }

    @Test func cameraThatSeesRec2020NeedsNoConversion() {
        let m = ColorMath.rec2020ToXYZ.inverse
        let t = m.transpose
        let flat = [t.columns.0, t.columns.1, t.columns.2].flatMap { [Float($0.x), Float($0.y), Float($0.z)] }
        let cam = ColorMath.cameraToWorking(xyzToCamera: flat)
        for c in 0..<3 {
            for r in 0..<3 {
                #expect(abs(cam[c][r] - (c == r ? 1 : 0)) < 1e-4)
            }
        }
    }

    @Test func cameraWhiteMapsToWorkingWhite() {
        // An arbitrary but plausible camera matrix.
        let xyzToCam: [Float] = [0.82, -0.25, -0.08, -0.43, 1.18, 0.28, -0.07, 0.17, 0.62]
        let white = ColorMath.cameraToWorking(xyzToCamera: xyzToCam) * SIMD3<Double>(1, 1, 1)
        #expect(abs(white.x - 1) < 1e-6 && abs(white.y - 1) < 1e-6 && abs(white.z - 1) < 1e-6)
    }

    @Test func whiteBalanceSmallestIsOne() {
        let wb = ColorMath.normalizedWhiteBalance([2.1, 1.0, 1.6])
        #expect(wb.min() == 1)
        #expect(abs(wb.x - 2.1) < 1e-6)
    }

    @Test func displayCurveHoldsGreyAndReachesWhite() {
        for contrast: Float in [-100, 0, 100] {
            for white in [0.99, 2, 8, 40] {
                let d = DisplayTransform(contrast: Double(ColorMath.toneContrast(contrast)), white: white)
                #expect(abs(d.channel(0.18) - 0.18) < 1e-9)
                #expect(abs(d.channel(white) - 1) < 1e-9, "contrast \(contrast), white \(white)")
                #expect(d.channel(0) == 0)
                var last = 0.0
                for i in 1...400 {
                    let y = d.channel(Double(i) / 400 * white * 1.2)
                    #expect(y >= last)
                    last = y
                }
            }
        }
    }
}

@Suite(.serialized) struct ColorPipelineGPUTests {
    let pipeline: ColorPipeline

    init() throws { pipeline = try ColorPipeline() }

    /// A flat RGGB field where each color reads a fixed fraction of full scale.
    func flatField(r: Float, g: Float, b: Float, width: Int = 24, height: Int = 16,
                   wb: [Float] = [1, 1, 1], matrix: [Float]? = nil) -> RawSensorData {
        let black: Float = 512, white: Float = 16383
        func value(_ f: Float) -> UInt16 { UInt16((black + f * (white - black)).rounded()) }
        var sites = [UInt16](repeating: 0, count: width * height)
        for y in 0..<height {
            for x in 0..<width {
                let f: Float = switch (y & 1, x & 1) {
                case (0, 0): r
                case (1, 1): b
                default: g
                }
                sites[y * width + x] = value(f)
            }
        }
        return RawSensorData(width: width, height: height, photosites: sites,
                             cfa: [.red, .green, .green, .blue],
                             blackLevels: [black, black, black, black], whiteLevel: white,
                             cameraWhiteBalance: wb, xyzToCamera: matrix, metadata: RawMetadata())
    }

    /// What the pipeline should output for one working-space color, on the CPU.
    func expected(_ working: SIMD3<Double>, settings: DevelopSettings) -> SIMD3<Float> {
        let gain = Double(ColorMath.gain(exposureEV: settings.totalExposureEV))
        let ceiling = ColorPipeline.highlightCeiling(multipliers: SIMD3(1, 1, 1), recoverHighlights: settings.highlightRecovery)
        let display = DisplayTransform(contrast: Double(ColorMath.toneContrast(settings.contrast)),
                                       white: ColorPipeline.displayWhite(gain: gain, ceiling: ceiling),
                                       tones: settings.tones)
        let p3 = display.apply(working * gain)
        func enc(_ v: Double) -> Float { TransferFunction.encodeSRGB(Float(v)) }
        return SIMD3<Float>(enc(p3.x), enc(p3.y), enc(p3.z))
    }

    func pixel(_ image: RenderedImage, x: Int, y: Int) -> SIMD3<Float> {
        let i = (y * image.width + x) * 3
        return SIMD3(Float(image.pixels[i]), Float(image.pixels[i + 1]), Float(image.pixels[i + 2])) / 65535
    }

    @Test func greyFieldRendersNeutralEverywhere() throws {
        let image = try pipeline.render(flatField(r: 0.18, g: 0.18, b: 0.18), settings: DevelopSettings(baselineExposureEV: 0))
        for (x, y) in [(0, 0), (1, 0), (0, 1), (12, 7), (23, 15)] {
            let p = pixel(image, x: x, y: y)
            #expect(abs(p.x - p.y) < 1e-4 && abs(p.y - p.z) < 1e-4, "pixel \(x),\(y) = \(p)")
            #expect(abs(p.y - TransferFunction.encodeSRGB(0.18)) < 2e-4)
        }
    }

    @Test func flatColorMatchesTheCPUAtEveryPixel() throws {
        let settings = DevelopSettings(exposureEV: 0.7, contrast: 25)
        let image = try pipeline.render(flatField(r: 0.30, g: 0.12, b: 0.05), settings: settings)
        let want = expected(SIMD3(0.30, 0.12, 0.05), settings: settings)
        for y in 0..<image.height {
            for x in 0..<image.width {
                let got = pixel(image, x: x, y: y)
                #expect(simd_reduce_max(abs(got - want)) < 5e-4, "pixel \(x),\(y): \(got) vs \(want)")
            }
        }
    }

    @Test(arguments: [SIMD3<Float>(0.004, 0.003, 0.002), SIMD3(0.02, 0.015, 0.01), SIMD3(0.30, 0.12, 0.05),
                      SIMD3(0.6, 0.5, 0.3), SIMD3(0.95, 0.9, 0.85)])
    func toneSlidersMatchTheCPU(color: SIMD3<Float>) throws {
        for (shadows, highlights, whites, blacks) in [(Float(60), Float(-40), Float(-30), Float(25)),
                                                      (-80, 70, 50, -60), (100, 100, 100, 100)] {
            var settings = DevelopSettings(contrast: 10)
            (settings.shadows, settings.highlights, settings.whites, settings.blacks) = (shadows, highlights, whites, blacks)
            let got = pixel(try pipeline.render(flatField(r: color.x, g: color.y, b: color.z), settings: settings), x: 12, y: 8)
            let want = expected(SIMD3<Double>(color), settings: settings)
            // Float rounding, magnified where shadows +100 steepens the curve.
            #expect(simd_reduce_max(abs(got - want)) < 1e-3, "\(color) \(shadows),\(highlights),\(whites),\(blacks): \(got) vs \(want)")
        }
    }

    @Test func whiteBalanceNeutralizesTheCast() throws {
        // The sensor sees grey through a warm light: red twice as strong, blue weaker.
        let raw = flatField(r: 0.36, g: 0.18, b: 0.12, wb: [0.5, 1, 1.5])
        let p = pixel(try pipeline.render(raw), x: 5, y: 5)
        #expect(abs(p.x - p.y) < 1e-3 && abs(p.y - p.z) < 1e-3, "\(p)")
    }

    @Test func clippedSensorBecomesDisplayWhite() throws {
        let p = pixel(try pipeline.render(flatField(r: 1, g: 1, b: 1, wb: [2.0, 1, 1.4])), x: 3, y: 3)
        #expect(p.x > 0.999 && p.y > 0.999 && p.z > 0.999, "\(p)")
    }

    @Test func orientationPassesThrough() throws {
        var raw = flatField(r: 0.2, g: 0.2, b: 0.2)
        raw.orientation = .rotatedRight
        #expect(try pipeline.render(raw).orientation == .rotatedRight)
    }
}
