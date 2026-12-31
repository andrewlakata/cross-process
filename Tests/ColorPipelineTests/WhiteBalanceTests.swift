import Foundation
import RawDecode
import simd
import Testing
@testable import ColorPipeline

@Suite struct WhiteBalanceMathTests {
    @Test func locusMatchesIlluminantA() {
        // CIE Illuminant A is a 2856 K black body: x 0.44757, y 0.40745.
        let a = Planckian.chromaticity(kelvin: 2856)
        #expect(abs(a.x - 0.44757) < 0.0015 && abs(a.y - 0.40745) < 0.0015, "\(a)")
    }

    @Test func zeroTintStaysOnTheLocus() {
        let on = Planckian.chromaticity(kelvin: 5000)
        let tinted = Planckian.chromaticity(kelvin: 5000, tint: 0)
        #expect(abs(on.x - tinted.x) < 1e-12 && abs(on.y - tinted.y) < 1e-12)
    }

    @Test func positiveTintMeansGreenerLight() {
        // As in Lightroom: positive tint describes greener light (higher v in uv).
        let plus = Planckian.chromaticity(kelvin: 5500, tint: 30).uv
        let minus = Planckian.chromaticity(kelvin: 5500, tint: -30).uv
        #expect(plus.y > minus.y)
    }

    @Test(arguments: [(2400.0, 0.0), (3200, -20), (5500, 10), (6500, 40), (9000, -60), (15000, 5)])
    func temperatureTintRoundTrips(kelvin: Double, tint: Double) {
        let c = Planckian.chromaticity(kelvin: kelvin, tint: tint)
        let (k, t) = Planckian.temperatureTint(of: c)
        #expect(abs(k - kelvin) / kelvin < 0.003, "kelvin \(k) vs \(kelvin)")
        #expect(abs(t - tint) < 0.5, "tint \(t) vs \(tint)")
    }

    @Test func d65IsNearDaylightTemperature() {
        let (k, t) = Planckian.temperatureTint(of: .d65)
        #expect(abs(k - 6504) < 40, "\(k)")
        #expect(t > 0, "D65 sits on the green side of the locus, positive tint as in Lightroom: \(t)")
    }

    @Test func cat16LeavesTheSameLightAlone() {
        let m = CAT16.adaptation(from: .d65, to: .d65)
        for c in 0..<3 { for r in 0..<3 { #expect(abs(m[c][r] - (c == r ? 1 : 0)) < 1e-9) } }
    }

    @Test func cat16MapsSourceWhiteToDestinationWhite() {
        let tungsten = Planckian.chromaticity(kelvin: 2850)
        let adapted = CAT16.adaptation(from: tungsten, to: .d65) * tungsten.xyz
        let target = Chromaticity.d65.xyz
        #expect(simd_reduce_max(abs(adapted - target)) < 1e-9)
    }
}

@Suite(.serialized) struct WhiteBalancePipelineTests {
    let pipeline: ColorPipeline
    init() throws { pipeline = try ColorPipeline() }

    /// A plausible camera matrix, so adaptation and multipliers both matter.
    static let matrix: [Float] = [0.82, -0.25, -0.08, -0.43, 1.18, 0.28, -0.07, 0.17, 0.62]

    static func xyzToCam() -> simd_double3x3 {
        let f = matrix.map(Double.init)
        return simd_double3x3(rows: [SIMD3(f[0], f[1], f[2]), SIMD3(f[3], f[4], f[5]), SIMD3(f[6], f[7], f[8])])
    }

    /// A grey card at 18% reflectance, photographed under `light`. `asShot`
    /// is what the camera would record as its white balance under that light.
    func greyCard(under light: Chromaticity, level: Double = 0.18) -> RawSensorData {
        var response = Self.xyzToCam() * light.xyz
        response = response / response.max() * level
        let asShot = 1 / response
        let black: Float = 512, white: Float = 16383
        let w = 16, h = 16
        var sites = [UInt16](repeating: 0, count: w * h)
        for y in 0..<h {
            for x in 0..<w {
                let c = (y & 1, x & 1) == (0, 0) ? 0 : ((y & 1, x & 1) == (1, 1) ? 2 : 1)
                let v = min(1, response[c])
                sites[y * w + x] = UInt16((black + Float(v) * (white - black)).rounded())
            }
        }
        return RawSensorData(width: w, height: h, photosites: sites, cfa: [.red, .green, .green, .blue],
                             blackLevels: [black, black, black, black], whiteLevel: white,
                             cameraWhiteBalance: [Float(asShot.x), Float(asShot.y), Float(asShot.z)],
                             xyzToCamera: Self.matrix, metadata: RawMetadata())
    }

    func centre(_ image: RenderedImage) -> SIMD3<Float> {
        let i = ((image.height / 2) * image.width + image.width / 2) * 3
        return SIMD3(Float(image.pixels[i]), Float(image.pixels[i + 1]), Float(image.pixels[i + 2])) / 65535
    }

    func isNeutral(_ p: SIMD3<Float>, tolerance: Float = 2e-3) -> Bool {
        simd_reduce_max(p) - simd_reduce_min(p) < tolerance
    }

    @Test(arguments: [2850.0, 4000, 5500, 7500])
    func asShotNeutralizesTheLight(kelvin: Double) throws {
        let raw = greyCard(under: Planckian.chromaticity(kelvin: kelvin))
        let p = centre(try pipeline.render(raw))
        #expect(isNeutral(p), "\(kelvin) K as shot: \(p)")
    }

    @Test(arguments: [(2850.0, 0.0), (4300, 15), (6500, -25), (9000, 0)])
    func matchingTemperatureNeutralizesTheLight(kelvin: Double, tint: Double) throws {
        let raw = greyCard(under: Planckian.chromaticity(kelvin: kelvin, tint: tint))
        let settings = DevelopSettings(whiteBalance: .custom(temperatureKelvin: kelvin, tint: tint))
        let p = centre(try pipeline.render(raw, settings: settings))
        #expect(isNeutral(p), "\(kelvin) K, tint \(tint): \(p)")
    }

    @Test func tungstenSceneUnderDaylightBalanceLooksWarm() throws {
        let raw = greyCard(under: Planckian.chromaticity(kelvin: 2850))
        let p = centre(try pipeline.render(raw, settings: DevelopSettings(whiteBalance: .daylight)))
        #expect(p.x > p.y && p.y > p.z, "\(p)")
    }

    @Test func positiveTintMakesThePictureMagenta() throws {
        let raw = greyCard(under: Planckian.chromaticity(kelvin: 5500))
        let p = centre(try pipeline.render(raw, settings: DevelopSettings(whiteBalance: .custom(temperatureKelvin: 5500, tint: 40))))
        #expect(p.x > p.y && p.z > p.y, "magenta = red and blue above green: \(p)")
    }

    @Test func coolerSettingWarmsTheImage() throws {
        let raw = greyCard(under: Planckian.chromaticity(kelvin: 5500))
        let warm = centre(try pipeline.render(raw, settings: DevelopSettings(whiteBalance: .custom(temperatureKelvin: 7500, tint: 0))))
        let cool = centre(try pipeline.render(raw, settings: DevelopSettings(whiteBalance: .custom(temperatureKelvin: 4000, tint: 0))))
        #expect(warm.x > warm.z, "setting a higher temperature should warm the picture: \(warm)")
        #expect(cool.z > cool.x, "setting a lower temperature should cool the picture: \(cool)")
    }

    @Test(arguments: [WhiteBalanceSetting.tungsten, .daylight, .shade])
    func clippedHighlightsStayWhite(setting: WhiteBalanceSetting) throws {
        let raw = greyCard(under: Planckian.chromaticity(kelvin: 3500), level: 4)  // every channel saturates
        let p = centre(try pipeline.render(raw, settings: DevelopSettings(whiteBalance: setting)))
        #expect(p.min() > 0.995, "\(setting): \(p)")
    }

    @Test func asShotReadsBackAsTemperature() {
        let raw = greyCard(under: Planckian.chromaticity(kelvin: 3400, tint: 12))
        let solution = WhiteBalanceSolution(xyzToCamera: raw.xyzToCamera,
                                            asShotMultipliers: raw.cameraWhiteBalance, setting: .asShot)
        let (k, t) = try! #require(solution.temperatureTint)
        #expect(abs(k - 3400) < 15, "\(k)")
        #expect(abs(t - 12) < 1, "\(t)")
    }

    @Test func pickerFindsTheLight() throws {
        let raw = greyCard(under: Planckian.chromaticity(kelvin: 4800, tint: -8))
        let rgb = try #require(raw.averageCameraRGB(x: 0.25, y: 0.25, width: 0.5, height: 0.5))
        let setting = try #require(WhiteBalanceSolution.setting(neutralCameraRGB: rgb, xyzToCamera: Self.matrix))
        guard case .custom(let k, let t) = setting else { Issue.record("expected custom"); return }
        #expect(abs(k - 4800) < 25, "\(k)")
        #expect(abs(t + 8) < 1.5, "\(t)")
        #expect(isNeutral(centre(try pipeline.render(raw, settings: DevelopSettings(whiteBalance: setting))), tolerance: 4e-3))
    }
}
