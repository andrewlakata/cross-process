import ColorPipeline
@testable import RawDecode
import simd
import Testing

/// The white balance picker and the Auto buttons, on finished images (whose
/// scene is linear Rec. 2020) with a known colour cast.
@Suite struct SceneAnalysisTests {
    let pipeline: ColorPipeline
    init() throws { pipeline = try ColorPipeline() }

    /// An image from a function of the pixel, in linear Rec. 2020.
    private func scene(width: Int = 160, height: Int = 120, _ color: (Int, Int) -> SIMD3<Float>) throws -> SceneImage {
        var pixels = [Float16](repeating: 1, count: width * height * 4)
        for y in 0..<height {
            for x in 0..<width {
                let c = color(x, y), i = (y * width + x) * 4
                pixels[i] = Float16(c.x); pixels[i + 1] = Float16(c.y); pixels[i + 2] = Float16(c.z)
            }
        }
        let image = DisplayImage(width: width, height: height, pixels: pixels, metadata: RawMetadata())
        return try DevelopSession(pipeline: pipeline, image: image).scene(settings: DevelopSettings(), factor: 1)
    }

    /// How far from neutral a colour is once the setting is applied.
    private func cast(after setting: WhiteBalanceSetting, of color: SIMD3<Float>) -> Double {
        let out = WhiteBalanceSolution.forImage(setting).cameraToWorking * SIMD3<Double>(color)
        return max(abs(log(out.x / out.y)), abs(log(out.z / out.y)))
    }

    /// A warm cast, as from tungsten light on a daylight-balanced image.
    let warm = SIMD3<Float>(1.18, 1, 0.78)

    @Test func shiftRoundTrips() throws {
        for (t, tint) in [(30.0, -20.0), (-45.0, 10.0), (0.0, 25.0)] {
            let light = try #require(WhiteBalanceSolution.forImage(.shift(temperature: t, tint: tint)).sceneWhite)
            let rgb = ColorMath.rec2020ToXYZ.inverse * light.xyz
            let back = try #require(WhiteBalanceSolution.shift(neutralizing: rgb))
            guard case .shift(let t2, let tint2) = back else { Issue.record("not a shift"); return }
            #expect(abs(t2 - t) <= 1 && abs(tint2 - tint) <= 1, "\(t), \(tint) → \(t2), \(tint2)")
        }
    }

    @Test func pickerMakesTheAreaNeutral() throws {
        // Left half a warm grey card, right half saturated colours.
        let s = try scene { x, _ in x < 80 ? self.warm * 0.3 : SIMD3(0.5, 0.1, 0.05) }
        let setting = try #require(try pipeline.neutralWhiteBalance(s, at: SIMD2(0.25, 0.5), radius: 4))
        #expect(cast(after: setting, of: warm) < 0.03, "\(setting)")
    }

    @Test func pickerIgnoresClippedAreas() throws {
        let s = try scene { _, _ in SIMD3(1, 1, 1) }
        #expect(try pipeline.neutralWhiteBalance(s, at: SIMD2(0.5, 0.5), radius: 4) == nil)
    }

    @Test func autoWhiteBalanceFindsACast() throws {
        // Textured greys under the cast, with a smooth coloured area (a
        // "sky") that mustn't pass for grey.
        let s = try scene { x, y in
            if y < 40 { return SIMD3(0.25, 0.35, 0.6) }
            let level = Float(0.08 + 0.5 * Double((x / 4 + y / 4) % 5) / 5)
            return self.warm * level
        }
        let setting = try #require(try pipeline.autoWhiteBalance(s))
        // Most of the cast goes; Auto keeps to real lights and leans to
        // the image's own balance, so a little can stay.
        let before = cast(after: .shift(temperature: 0, tint: 0), of: warm)
        #expect(cast(after: setting, of: warm) < before / 3, "\(setting)")
    }

    @Test func autoExposureBringsTheMeanToMiddleGrey() throws {
        // Textured greys around 0.045: two stops under middle grey.
        let s = try scene { x, y in SIMD3(repeating: 0.045 * ((x + y) % 2 == 0 ? 1.25 : 0.8)) }
        var settings = DevelopSettings()
        settings.baselineExposureEV = 0
        let ev = try #require(try pipeline.autoExposure(s, settings: settings))
        #expect(abs(ev - 2) < 0.15, "\(ev)")
        // A raw's baseline isn't applied to a finished image (this is one),
        // so it mustn't be taken off its Auto either: that left JPEGs a
        // stop and a quarter dark.
        settings.baselineExposureEV = 0.5
        let withBaseline = try #require(try pipeline.autoExposure(s, settings: settings))
        #expect(abs(withBaseline - 2) < 0.15, "a raw's baseline doesn't count: \(withBaseline)")
    }

    @Test func autoExposureHoldsBackBrightParts() throws {
        // Dark overall, with a bright window: not pushed so far it's lost.
        let s = try scene { x, _ in x < 30 ? SIMD3(repeating: 0.9) : SIMD3(repeating: 0.01 + Float(x % 3) * 0.002) }
        var settings = DevelopSettings()
        settings.baselineExposureEV = 0
        let ev = try #require(try pipeline.autoExposure(s, settings: settings))
        #expect(ev < log2(0.18 / 0.012) - 1, "\(ev)")
        #expect(0.9 * exp2(ev) <= 5.7)
    }
}
