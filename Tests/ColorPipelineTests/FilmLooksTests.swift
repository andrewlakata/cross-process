import Foundation
import simd
import Testing
@testable import ColorPipeline

@Suite struct FilmLooksTests {
    func oklab(_ p3: SIMD3<Double>) -> SIMD3<Double> {
        let lms = ColorMixer.p3ToLMS * simd_max(p3, .zero)
        return ColorMixer.lmsToLab * SIMD3(cbrt(lms.x), cbrt(lms.y), cbrt(lms.z))
    }

    @Test func builtInsLoadByTheirPaths() throws {
        for look in Look.builtIns {
            let path = try #require(look.folder?.path)
            #expect(look.isBuiltIn)
            #expect(try Look.load(folder: URL(fileURLWithPath: path, isDirectory: true)) == look)
        }
        #expect(Look.builtIns.map(\.name) == ["Standard", "Color Film", "B&W Film"])
        #expect(Look.builtIn(atPath: "/cross-process/built-in/Nothing") == nil)
        #expect(Look.builtIn(atPath: "/cross-process/built-in/Film Color Negative") == Look.colorFilm)
        #expect(Look.builtIn(atPath: "/cross-process/built-in/Film Contrasty B&W") == Look.bwFilm)
    }

    @Test func blackAndWhiteIsGreyAndContrasty() {
        let look = Look.bwFilm
        #expect(look.monochrome)
        for c in [SIMD3(0.5, 0.1, 0.1), SIMD3(0.1, 0.4, 0.1), SIMD3(0.1, 0.2, 0.6), SIMD3(0.3, 0.3, 0.3)] {
            let out = look.applyDisplay(c, amount: 1)
            #expect(out.max() - out.min() < 1e-6, "\(c) → \(out)")
        }
        #expect(look.applyDisplay(.zero, amount: 1).max() < 0.002)
        #expect(look.applyDisplay(SIMD3(repeating: 1), amount: 1).min() > 0.995)
        // Steeper through the middle: shadows deeper, light tones brighter.
        #expect(oklab(look.applyDisplay(SIMD3(repeating: 0.01), amount: 1)).x < oklab(SIMD3(repeating: 0.01)).x)
        #expect(oklab(look.applyDisplay(SIMD3(repeating: 0.4), amount: 1)).x > oklab(SIMD3(repeating: 0.4)).x)
    }

    @Test func blueSkiesPrintLighterThanTheEyeSeesThem() {
        let sky = SIMD3(0.15, 0.3, 0.7)
        let eye = simd_dot(sky, Look.p3Luminance)
        #expect(Look.bwFilm.applyDisplay(sky, amount: 1).x > eye)
    }

    @Test func colorNegativeWarmsTheLightTonesButKeepsBlackAndWhite() {
        let look = Look.colorFilm
        #expect(!look.monochrome)
        let light = oklab(look.applyDisplay(SIMD3(repeating: 0.5), amount: 1))
        #expect(light.z > 0.005, "warm: OKLab b \(light.z)")
        #expect(look.applyDisplay(.zero, amount: 1).max() < 0.002)
        let white = oklab(look.applyDisplay(SIMD3(repeating: 1), amount: 1))
        #expect(simd_length(SIMD2(white.y, white.z)) < 0.004, "white stays white: \(white)")
    }

    @Test func colorNegativeIsPunchier() {
        for c in [SIMD3(0.45, 0.1, 0.06), SIMD3(0.4, 0.3, 0.05), SIMD3(0.1, 0.2, 0.5)] {
            let a = oklab(c), b = oklab(Look.colorFilm.applyDisplay(c, amount: 1))
            #expect(simd_length(SIMD2(b.y, b.z)) > simd_length(SIMD2(a.y, a.z)) * 1.1, "\(c)")
        }
    }

    func hue(_ lab: SIMD3<Double>) -> Double { atan2(lab.z, lab.y) * 180 / .pi }

    @Test func yellowishGreensTurnTowardBlue() {
        // Lime, sunlit leaf and grass: OKLab hues about 121°, 127° and 135°.
        for c in [SIMD3(0.3, 0.4, 0.05), SIMD3(0.18, 0.28, 0.05), SIMD3(0.12, 0.25, 0.05)] {
            let turn = hue(oklab(Look.colorFilm.applyDisplay(c, amount: 1))) - hue(oklab(c))
            #expect(turn > 4, "\(c): hue turns \(turn)°")
        }
        // A true yellow stays yellow rather than going green.
        let yellow = SIMD3(0.5, 0.45, 0.05)
        #expect(hue(oklab(Look.colorFilm.applyDisplay(yellow, amount: 1))) - hue(oklab(yellow)) < 1)
    }

    @Test func colorFilmHasStandardsExtraContrast() {
        #expect(Look.colorFilmSettings.contrast == Look.StandardSettings.tuned.contrast)
        var flat = Look.colorFilmSettings
        flat.contrast = 1
        let plain = Look.makeStandard(flat)
        func slope(_ l: Look) -> Double {
            oklab(l.applyDisplay(SIMD3(repeating: 0.21), amount: 1)).x - oklab(l.applyDisplay(SIMD3(repeating: 0.15), amount: 1)).x
        }
        #expect(slope(Look.colorFilm) / slope(plain) > 1.07)
    }

    @Test func standardIsUnchangedByTheNewSettings() {
        #expect(Look.standard.folder == Look.standardFolder)
        #expect(Look.StandardSettings.tuned.greyMix == nil)
        #expect(Look.StandardSettings.tuned.shadowTint == .zero && Look.StandardSettings.tuned.highlightTint == .zero)
    }
}
