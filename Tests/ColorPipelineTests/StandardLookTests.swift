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
