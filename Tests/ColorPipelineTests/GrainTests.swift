import Foundation
import simd
import Testing
@testable import ColorPipeline

@Suite struct GrainTests {
    func grain(amount: Float = 50, size: Float = Grain.defaultSize, bias: Float = Grain.defaultMidtonesBias,
               seed: UInt32 = 1, width: Int = 6000, height: Int = 4000) -> Grain {
        var settings = DevelopSettings()
        (settings.grainAmount, settings.grainSize, settings.grainMidtonesBias, settings.grainSeed) = (amount, size, bias, seed)
        return Grain(settings, fullWidth: width, fullHeight: height)!
    }

    /// Noise at a grid of points across the photo, one full-size pixel each.
    func samples(_ g: Grain, footprint: Double? = nil, count: Int = 4000) -> [Double] {
        (0..<count).map { i in
            let uv = SIMD2(Double(i % 80) / 80 + 0.003, Double(i / 80) / 50 + 0.004)
            return g.noise(uv: uv, footprint: footprint ?? g.fullPixel)
        }
    }

    func deviation(_ values: [Double]) -> Double {
        let mean = values.reduce(0, +) / Double(values.count)
        return sqrt(values.map { ($0 - mean) * ($0 - mean) }.reduce(0, +) / Double(values.count))
    }

    @Test func noAmountIsNoGrain() {
        #expect(Grain(DevelopSettings(), fullWidth: 6000, fullHeight: 4000) == nil)
    }

    @Test func theSizeMatchesDarktable() {
        // darktable: zoom = (1 + 8 × scale / 100) / 800, scale = ISO / 213.2.
        #expect(abs(Grain.size(iso: 1600) - 0.0020005) < 1e-6)
        #expect(Grain.size(iso: 6400) > Grain.size(iso: 100))
    }

    @Test func noiseIsCenteredAndVaried() {
        let values = samples(grain())
        let mean = values.reduce(0, +) / Double(values.count)
        #expect(abs(mean) < 0.05, "mean \(mean)")
        #expect(deviation(values) > 0.2, "deviation \(deviation(values))")
    }

    @Test func eachPhotoHasItsOwnPatternThatStaysPut() {
        let a = samples(grain(seed: Grain.seed(forName: "DSC_1902.NEF")), count: 200)
        let again = samples(grain(seed: Grain.seed(forName: "DSC_1902.NEF")), count: 200)
        let b = samples(grain(seed: Grain.seed(forName: "DSC_1903.NEF")), count: 200)
        #expect(a == again)
        let same = zip(a, b).filter { abs($0 - $1) < 1e-9 }.count
        #expect(same < 5)
    }

    @Test func aLargerPixelAveragesTheGrainDown() {
        let g = grain()
        let full = deviation(samples(g)), eighth = deviation(samples(g, footprint: g.fullPixel * 8))
        #expect(eighth < full * 0.75, "\(full) vs \(eighth)")
        #expect(eighth > full * 0.1, "\(full) vs \(eighth)")
    }

    @Test func greyMovesBothWaysAndKeepsItsHue() {
        let g = grain(amount: 100)
        let grey = SIMD3<Double>(repeating: 0.18), color = SIMD3<Double>(0.30, 0.12, 0.05)
        #expect(g.apply(grey, noise: 1).x > 0.18 && g.apply(grey, noise: -1).x < 0.18)
        let moved = g.apply(color, noise: 0.8)
        #expect(abs(moved.x / moved.y - color.x / color.y) < 1e-9 && abs(moved.z / moved.y - color.z / color.y) < 1e-9)
        #expect(g.apply(color, noise: 0) == color || simd_reduce_max(abs(g.apply(color, noise: 0) - color)) < 1e-9)
    }

    /// How far noise of ±0.5 moves lightness, at a given lightness.
    func spread(_ g: Grain, y: Double) -> Double {
        let up = g.apply(SIMD3(repeating: y), noise: 0.5).x, down = g.apply(SIMD3(repeating: y), noise: -0.5).x
        func lightness(_ y: Double) -> Double { y > 0.008856 ? 116 * cbrt(y) - 16 : 903.3 * y }
        return lightness(up) - lightness(down)
    }

    @Test func midtonesBiasFadesGrainTowardBlackAndWhite() {
        let biased = grain(amount: 100, bias: 100), even = grain(amount: 100, bias: 0)
        let mid = spread(biased, y: 0.18)
        #expect(spread(biased, y: 0.004) < mid * 0.4 && spread(biased, y: 0.9) < mid * 0.4)
        #expect(spread(even, y: 0.004) > spread(even, y: 0.18) * 0.7)
        #expect(spread(biased, y: 0) < 0.01 && spread(biased, y: 1) < 0.01, "black and white stay put")
    }

    @Test func thePaperInverseUndoesThePaper() {
        for delta in [0.0002, 0.05, 2.0] {
            for d in stride(from: 0.01, through: 0.99, by: 0.07) {
                #expect(abs(Grain.paper(Grain.paperInverse(d, delta: delta), delta: delta) - d) < 1e-9)
            }
        }
    }
}

extension ColorPipelineGPUTests {
    @Test(arguments: [SIMD3<Float>(0.18, 0.18, 0.18), SIMD3(0.30, 0.12, 0.05), SIMD3(0.01, 0.012, 0.015)])
    func grainMatchesTheCPU(color: SIMD3<Float>) throws {
        var settings = DevelopSettings(contrast: 10)
        (settings.grainAmount, settings.grainSize, settings.grainSeed) = (70, 800, Grain.seed(forName: "test.NEF"))
        let raw = flatField(r: color.x, g: color.y, b: color.z, width: 64, height: 48)
        let image = try pipeline.render(raw, settings: settings)
        let grain = try #require(Grain(settings, fullWidth: 64, fullHeight: 48))

        let gain = Double(ColorMath.gain(exposureEV: settings.totalExposureEV))
        let ceiling = ColorPipeline.highlightCeiling(multipliers: SIMD3(1, 1, 1), recoverHighlights: true)
        let display = DisplayTransform(contrast: Double(ColorMath.toneContrast(settings.contrast)),
                                       white: ColorPipeline.displayWhite(gain: gain, ceiling: ceiling))
        let plain = display.apply(SIMD3<Double>(color) * gain)
        var moved = 0
        for y in stride(from: 2, to: 46, by: 3) {
            for x in stride(from: 2, to: 62, by: 3) {
                let uv = SIMD2((Double(x) + 0.5) / 64, (Double(y) + 0.5) / 48)
                let d = grain.apply(plain, noise: grain.noise(uv: uv, footprint: grain.fullPixel))
                let want = SIMD3<Float>(d.map { TransferFunction.encodeSRGB(Float($0)) })
                let got = pixel(image, x: x, y: y)
                #expect(simd_reduce_max(abs(got - want)) < 2e-3, "\(x),\(y): \(got) vs \(want)")
                if simd_reduce_max(abs(d - plain)) > 1e-3 { moved += 1 }
            }
        }
        #expect(moved > 100, "grain moved \(moved) pixels")
    }
}

private extension SIMD3 where Scalar == Double {
    func map(_ f: (Double) -> Float) -> [Float] { [f(x), f(y), f(z)] }
}

private extension SIMD3 where Scalar == Float {
    init(_ values: [Float]) { self.init(values[0], values[1], values[2]) }
}
