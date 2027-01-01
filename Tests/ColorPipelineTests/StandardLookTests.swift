import Foundation
import simd
import Testing
@testable import ColorPipeline

@Suite struct StandardLookTests {
    let look = Look.standard

    func oklab(_ p3: SIMD3<Double>) -> SIMD3<Double> {
        let lms = ColorMixer.p3ToLMS * simd_max(p3, .zero)
        return ColorMixer.lmsToLab * SIMD3(cbrt(lms.x), cbrt(lms.y), cbrt(lms.z))
    }

    @Test func greysStayNeutralAndEndsStayPut() {
        // Measured as OKLab chroma, which (unlike RGB spread) weighs a tint
        // as the eye does near white; 0.003 is a fraction of a visible step.
        for v in stride(from: 0.0, through: 1.0, by: 0.0125) {
            let lab = oklab(look.applyDisplay(SIMD3(repeating: v), amount: 1))
            #expect(simd_length(SIMD2(lab.y, lab.z)) < 0.003, "grey \(v) → \(lab)")
        }
        #expect(look.applyDisplay(.zero, amount: 1).max() < 0.002)
        #expect(look.applyDisplay(SIMD3(repeating: 1), amount: 1).min() > 0.995)
    }

    @Test func midtonesGainContrast() {
        let dark = oklab(look.applyDisplay(SIMD3(repeating: 0.03), amount: 1)).x
        let light = oklab(look.applyDisplay(SIMD3(repeating: 0.45), amount: 1)).x
        #expect(dark < oklab(SIMD3(repeating: 0.03)).x, "shadows deeper")
        #expect(light > oklab(SIMD3(repeating: 0.45)).x, "light tones brighter")
    }

    func chromaGain(_ c: SIMD3<Double>) -> Double {
        let a = oklab(c), b = oklab(look.applyDisplay(c, amount: 1))
        return simd_length(SIMD2(b.y, b.z)) / simd_length(SIMD2(a.y, a.z))
    }

    @Test func coloursGetStrongerAndKeepTheirHue() {
        let colours: [SIMD3<Double>] = [SIMD3(0.4, 0.12, 0.08), SIMD3(0.35, 0.22, 0.12), SIMD3(0.1, 0.3, 0.08),
                                        SIMD3(0.1, 0.2, 0.45), SIMD3(0.3, 0.1, 0.35)]
        for c in colours {
            let a = oklab(c), b = oklab(look.applyDisplay(c, amount: 1))
            #expect(chromaGain(c) > 1.05, "\(c): chroma gain \(chromaGain(c))")
            let turn = abs(atan2(b.z, b.y) - atan2(a.z, a.y)) * 180 / .pi
            #expect(min(turn, 360 - turn) < 6, "\(c): hue turns \(turn)°")
        }
    }

    @Test func greensAndBluesGainMoreThanOranges() {
        let orange = chromaGain(SIMD3(0.35, 0.22, 0.12))
        #expect(chromaGain(SIMD3(0.1, 0.3, 0.08)) > orange + 0.08, "green")
        #expect(chromaGain(SIMD3(0.1, 0.2, 0.45)) > orange + 0.08, "blue")
    }

    /// Tuned minus its contrast and saturation boosts: the fit alone.
    var fitOnly: Look {
        var s = Look.StandardSettings.tuned
        s.contrast = 1
        s.saturation = 1
        return Look.makeStandard(s)
    }

    @Test func contrastIsTenPercentAboveTheFit() {
        func slope(_ l: Look) -> Double {
            let lo = oklab(l.applyDisplay(SIMD3(repeating: 0.15), amount: 1)).x
            let hi = oklab(l.applyDisplay(SIMD3(repeating: 0.21), amount: 1)).x
            return hi - lo
        }
        let ratio = slope(look) / slope(fitOnly)
        #expect(ratio > 1.07 && ratio < 1.13, "slope at middle grey \(ratio)× the fit's")
        // Middle grey itself stays where the fit puts it.
        let grey = SIMD3(repeating: 0.18)
        #expect(abs(oklab(look.applyDisplay(grey, amount: 1)).x - oklab(fitOnly.applyDisplay(grey, amount: 1)).x) < 0.005)
    }

    @Test func saturationIsTenPercentAboveTheFit() {
        // Middle-grey-ish colours, not grey: their lightness barely moves
        // with contrast, so the chroma ratio is the saturation boost.
        for c in [SIMD3(0.24, 0.16, 0.14), SIMD3(0.14, 0.19, 0.2), SIMD3(0.16, 0.2, 0.14)] {
            let boosted = simd_length(SIMD2(oklab(look.applyDisplay(c, amount: 1)).y, oklab(look.applyDisplay(c, amount: 1)).z))
            let fit = simd_length(SIMD2(oklab(fitOnly.applyDisplay(c, amount: 1)).y, oklab(fitOnly.applyDisplay(c, amount: 1)).z))
            #expect(boosted / fit > 1.07 && boosted / fit < 1.13, "\(c): \(boosted / fit)× the fit's chroma")
        }
    }

    @Test func amountZeroLeavesThePhoto() {
        let c = SIMD3(0.4, 0.2, 0.1)
        #expect(simd_length(look.applyDisplay(c, amount: 0) - c) < 1e-9)
    }

    @Test func isBuiltInAndNamed() {
        #expect(look.isBuiltIn)
        #expect(look.name == "Standard")
        #expect(look.folder == Look.standardFolder)
        #expect(!look.monochrome)
    }
}
