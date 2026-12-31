import Foundation
import simd
import Testing
@testable import ColorPipeline

@Suite("Selective color")
struct ColorMixerTests {
    static let red = SIMD3<Double>(0.55, 0.08, 0.06)
    static let blue = SIMD3<Double>(0.05, 0.12, 0.6)
    static let grey = SIMD3<Double>(0.2, 0.2, 0.2)

    @Test func bandWeightsSumToOneAndPeakAtTheirCenters() {
        for h in stride(from: 0.0, to: 360, by: 7.3) {
            let (_, a, _, b) = ColorMixer.weights(hue: h)
            #expect(abs(a + b - 1) < 1e-12)
        }
        for (i, center) in ColorMixer.centers.enumerated() {
            let (band, w, _, _) = ColorMixer.weights(hue: center)
            #expect(band == i && abs(w - 1) < 1e-12)
        }
    }

    @Test func neutralChangesNothing() {
        #expect(ColorMixer().apply(Self.red) == Self.red)
    }

    @Test func greysStayGrey() {
        var m = ColorMixer()
        for i in 0..<8 { (m.hue[i], m.saturation[i], m.luminance[i]) = (100, 100, -100) }
        let out = m.apply(Self.grey)
        // A display grey has a hair of OKLab chroma from rounding; far below a visible step.
        #expect(simd_reduce_max(abs(out - Self.grey)) < 5e-4, "\(out)")
    }

    @Test func saturationScalesChromaKeepingHueAndLightness() {
        let mixer = ColorMixer()
        #expect(mixer.apply(Self.red, saturation: 0) == Self.red, "0 changes nothing")
        let grey = mixer.apply(Self.red, saturation: -100)
        #expect(grey.max() - grey.min() < 1e-6, "-100 is grey: \(grey)")
        func lab(_ c: SIMD3<Double>) -> SIMD3<Double> {
            let lms = ColorMixer.p3ToLMS * c
            return ColorMixer.lmsToLab * SIMD3(cbrt(lms.x), cbrt(lms.y), cbrt(lms.z))
        }
        let skin = SIMD3<Double>(0.35, 0.2, 0.13)
        let before = lab(skin), after = lab(mixer.apply(skin, saturation: 40))
        #expect(abs(after.x - before.x) < 1e-6, "lightness kept")
        #expect(abs(atan2(after.z, after.y) - atan2(before.z, before.y)) < 1e-6, "hue kept")
        #expect(abs(simd_length(SIMD2(after.y, after.z)) / simd_length(SIMD2(before.y, before.z)) - 1.4) < 1e-6)
    }

    @Test func vibranceFavoursMutedColoursAndSparesSkin() {
        func chroma(_ c: SIMD3<Double>) -> Double {
            let lms = ColorMixer.p3ToLMS * c
            let lab = ColorMixer.lmsToLab * SIMD3(cbrt(lms.x), cbrt(lms.y), cbrt(lms.z))
            return simd_length(SIMD2(lab.y, lab.z))
        }
        let mixer = ColorMixer()
        func gain(_ c: SIMD3<Double>, _ v: Double) -> Double { chroma(mixer.apply(c, vibrance: v)) / chroma(c) }
        let mutedSky = SIMD3<Double>(0.16, 0.2, 0.3), skin = SIMD3<Double>(0.35, 0.2, 0.13)
        #expect(mixer.apply(Self.red, vibrance: 0) == Self.red)
        #expect(gain(mutedSky, 60) > gain(Self.red, 60) + 0.2, "muted gains more than vivid")
        #expect(gain(Self.red, 60) < 1.1, "vivid red hardly moves")
        #expect(gain(skin, 60) < gain(mutedSky, 60) - 0.1, "skin spared")
        #expect(gain(skin, 60) > 1.05, "but still lifted")
        #expect(gain(Self.red, -60) < gain(mutedSky, -60), "down mutes vivid colours most")
        let grey = mixer.apply(Self.grey, vibrance: 80)
        #expect(grey.max() - grey.min() < 1e-6, "grey stays grey")
    }

    @Test func desaturatingRedLeavesBlueAlone() {
        var m = ColorMixer()
        m.saturation[ColorMixer.Band.red.rawValue] = -100
        #expect(oklab(m.apply(Self.red)).chroma < 0.02)
        #expect(simd_reduce_max(abs(m.apply(Self.blue) - Self.blue)) < 1e-6)
    }

    @Test func darkeningBlueDarkensTheSkyOnly() {
        var m = ColorMixer()
        m.luminance[ColorMixer.Band.blue.rawValue] = -100
        #expect(oklab(m.apply(Self.blue)).l < oklab(Self.blue).l * 0.8)
        #expect(abs(oklab(m.apply(Self.red)).l - oklab(Self.red).l) < 1e-6)
    }

    @Test func hueTurnsRedTowardOrange() {
        var m = ColorMixer()
        m.hue[ColorMixer.Band.red.rawValue] = 100
        let before = oklab(Self.red).hue, after = oklab(m.apply(Self.red)).hue
        #expect(after > before + 10)
    }
}

@Suite("Tone curve")
struct ToneCurveTests {
    @Test func aStraightCurveChangesNothing() {
        for x in stride(from: 0.0, through: 1, by: 0.1) {
            #expect(abs(ToneCurve.evaluate(ToneCurve.straight, at: x) - x) < 1e-12)
        }
        #expect(ToneCurve().isIdentity)
        #expect(ToneCurve().apply(SIMD3(0.2, 0.4, 0.6)) == SIMD3(0.2, 0.4, 0.6))
    }

    @Test func passesThroughItsPointsWithoutOvershooting() {
        let s: ToneCurve.Points = [SIMD2(0, 0), SIMD2(0.25, 0.15), SIMD2(0.75, 0.88), SIMD2(1, 1)]
        for p in s { #expect(abs(ToneCurve.evaluate(s, at: p.x) - p.y) < 1e-12) }
        var last = -1.0
        for x in stride(from: 0.0, through: 1, by: 0.005) {
            let y = ToneCurve.evaluate(s, at: x)
            #expect(y >= last - 1e-12)      // rising points: a rising curve
            #expect(y >= 0 && y <= 1)
            last = y
        }
    }

    @Test func flatPastTheEndPoints() {
        let lifted: ToneCurve.Points = [SIMD2(0.1, 0.2), SIMD2(0.9, 0.8)]
        #expect(ToneCurve.evaluate(lifted, at: 0) == 0.2)
        #expect(ToneCurve.evaluate(lifted, at: 1) == 0.8)
    }

    @Test func aRedCurveMovesRedOnly() {
        var c = ToneCurve()
        c.red = [SIMD2(0, 0), SIMD2(0.5, 0.65), SIMD2(1, 1)]
        let out = c.apply(SIMD3(0.2, 0.2, 0.2))
        #expect(out.x > 0.25)
        #expect(abs(out.y - 0.2) < 2e-3 && abs(out.z - 0.2) < 2e-3)
    }
}

extension ColorPipelineGPUTests {
    @Test(arguments: [SIMD3<Float>(0.18, 0.18, 0.18), SIMD3(0.30, 0.06, 0.04), SIMD3(0.03, 0.06, 0.25),
                      SIMD3(0.12, 0.2, 0.04)])
    func selectiveColorAndTheCurveMatchTheCPU(color: SIMD3<Float>) throws {
        var settings = DevelopSettings(contrast: 10)
        settings.saturation = 25
        settings.colorMixer.hue = [40, -20, 10, 60, 0, -30, 0, 15]
        settings.colorMixer.saturation = [-50, 30, 0, 80, 20, -40, 10, 0]
        settings.colorMixer.luminance = [20, 0, -30, -60, 0, -80, 0, 40]
        settings.toneCurve.master = [SIMD2(0, 0.03), SIMD2(0.3, 0.22), SIMD2(0.7, 0.8), SIMD2(1, 0.97)]
        settings.toneCurve.blue = [SIMD2(0, 0), SIMD2(0.5, 0.56), SIMD2(1, 1)]
        let raw = flatField(r: color.x, g: color.y, b: color.z, width: 16, height: 16)
        let image = try pipeline.render(raw, settings: settings)

        let gain = Double(ColorMath.gain(exposureEV: settings.totalExposureEV))
        let ceiling = ColorPipeline.highlightCeiling(multipliers: SIMD3(1, 1, 1), recoverHighlights: true)
        let display = DisplayTransform(contrast: Double(ColorMath.toneContrast(settings.contrast)),
                                       white: ColorPipeline.displayWhite(gain: gain, ceiling: ceiling))
        let plain = display.apply(SIMD3<Double>(color) * gain)
        let finished = settings.toneCurve.apply(settings.colorMixer.apply(plain, saturation: Double(settings.saturation)))
        let want = SIMD3<Float>(Float(TransferFunction.encodeSRGB(Float(finished.x))),
                                TransferFunction.encodeSRGB(Float(finished.y)),
                                TransferFunction.encodeSRGB(Float(finished.z)))
        let got = pixel(image, x: 8, y: 8)
        #expect(simd_reduce_max(abs(got - want)) < 3e-3, "\(got) vs \(want)")
        // And they did something.
        let untouched = SIMD3<Float>(TransferFunction.encodeSRGB(Float(plain.x)),
                                     TransferFunction.encodeSRGB(Float(plain.y)),
                                     TransferFunction.encodeSRGB(Float(plain.z)))
        #expect(simd_reduce_max(abs(got - untouched)) > 0.01)
    }

    /// Saturation and vibrance, without any Selective Color bands.
    @Test func saturationAloneMatchesTheCPU() throws {
        for (amount, vibrance): (Float, Float) in [(-100, 0), (-40, 0), (60, 0), (0, 70), (0, -50), (20, 40)] {
            var settings = DevelopSettings()
            settings.saturation = amount
            settings.vibrance = vibrance
            let color = SIMD3<Float>(0.30, 0.12, 0.05)
            let image = try pipeline.render(flatField(r: color.x, g: color.y, b: color.z, width: 16, height: 16),
                                            settings: settings)
            let gain = Double(ColorMath.gain(exposureEV: settings.totalExposureEV))
            let ceiling = ColorPipeline.highlightCeiling(multipliers: SIMD3(1, 1, 1), recoverHighlights: true)
            let display = DisplayTransform(contrast: Double(ColorMath.toneContrast(settings.contrast)),
                                           white: ColorPipeline.displayWhite(gain: gain, ceiling: ceiling))
            let done = ColorMixer().apply(display.apply(SIMD3<Double>(color) * gain), saturation: Double(amount),
                                          vibrance: Double(vibrance))
            let want = SIMD3<Float>(TransferFunction.encodeSRGB(Float(done.x)), TransferFunction.encodeSRGB(Float(done.y)),
                                    TransferFunction.encodeSRGB(Float(done.z)))
            let got = pixel(image, x: 8, y: 8)
            #expect(simd_reduce_max(abs(got - want)) < 3e-3, "\(amount), \(vibrance): \(got) vs \(want)")
            if amount == -100 { #expect(got.max() - got.min() < 2e-3, "grey") }
        }
    }

    // MARK: Split toning

    func lab(_ c: SIMD3<Double>) -> SIMD3<Double> {
        let lms = ColorMixer.p3ToLMS * c
        return ColorMixer.lmsToLab * SIMD3(cbrt(lms.x), cbrt(lms.y), cbrt(lms.z))
    }

    @Test func splitToningTintsShadowsAndHighlightsAndKeepsLightness() {
        var tone = SplitToning()
        tone.shadowHue = 240; tone.shadowSaturation = 60        // blue shadows
        tone.highlightHue = 40; tone.highlightSaturation = 60   // warm highlights
        let dark = SIMD3<Double>(repeating: 0.04), light = SIMD3<Double>(repeating: 0.6)
        let d = lab(tone.apply(dark)), l = lab(tone.apply(light))
        #expect(d.z < -0.01, "shadows go blue: \(d)")
        #expect(l.y > 0.005 && l.z > 0.01, "highlights go warm: \(l)")
        #expect(abs(d.x - lab(dark).x) < 1e-3 && abs(l.x - lab(light).x) < 1e-3, "lightness kept")
        // Pure black and white stay clean; nothing set changes nothing.
        #expect(tone.apply(.zero) == .zero)
        #expect(simd_reduce_max(abs(tone.apply(SIMD3(repeating: 1)) - SIMD3(repeating: 1))) < 1e-6)
        #expect(SplitToning().apply(light) == light)
    }

    @Test func balanceMovesTheHandOver() {
        var tone = SplitToning()
        tone.highlightSaturation = 80; tone.shadowSaturation = 80
        tone.highlightHue = 40; tone.shadowHue = 240
        let mid = SIMD3<Double>(repeating: 0.18)
        let warm = { (balance: Double) -> Double in tone.balance = balance; return self.lab(tone.apply(mid)).z }
        #expect(warm(100) > warm(0) && warm(0) > warm(-100))
    }

    @Test func wheelHuesPointWherePeopleExpect() {
        let red = SplitToning.direction(hue: 0), blue = SplitToning.direction(hue: 240)
        let yellow = SplitToning.direction(hue: 60), green = SplitToning.direction(hue: 120)
        #expect(red.x > 0.8)                    // OKLab +a
        #expect(blue.y < -0.8)                  // OKLab -b
        #expect(yellow.y > 0.8)                 // +b
        #expect(green.x < -0.6)                 // -a
    }

    @Test func splitToningMatchesTheCPU() throws {
        for monochrome in [false, true] {
            for color in [SIMD3<Float>(0.02, 0.015, 0.01), SIMD3<Float>(0.30, 0.12, 0.05), SIMD3<Float>(0.5, 0.55, 0.6)] {
                var settings = DevelopSettings()
                settings.blackAndWhite = monochrome
                settings.splitToning.shadowHue = 200; settings.splitToning.shadowSaturation = 70
                settings.splitToning.highlightHue = 35; settings.splitToning.highlightSaturation = 50
                settings.splitToning.balance = 20
                let image = try pipeline.render(flatField(r: color.x, g: color.y, b: color.z, width: 16, height: 16),
                                                settings: settings)
                let gain = Double(ColorMath.gain(exposureEV: settings.totalExposureEV))
                let ceiling = ColorPipeline.highlightCeiling(multipliers: SIMD3(1, 1, 1), recoverHighlights: true)
                let display = DisplayTransform(contrast: Double(ColorMath.toneContrast(settings.contrast)),
                                               white: ColorPipeline.displayWhite(gain: gain, ceiling: ceiling))
                var developed = display.apply(SIMD3<Double>(color) * gain)
                if monochrome {
                    let y = simd_dot(developed, SIMD3(0.2289746, 0.6917385, 0.0792869))
                    developed = SIMD3(repeating: y)
                }
                let done = settings.splitToning.apply(developed)
                let want = SIMD3<Float>(TransferFunction.encodeSRGB(Float(done.x)), TransferFunction.encodeSRGB(Float(done.y)),
                                        TransferFunction.encodeSRGB(Float(done.z)))
                let got = pixel(image, x: 8, y: 8)
                #expect(simd_reduce_max(abs(got - want)) < 3e-3, "\(monochrome) \(color): \(got) vs \(want)")
            }
        }
    }
}
