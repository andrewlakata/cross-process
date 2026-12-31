import Foundation
import simd
import Testing
@testable import ColorPipeline

/// Oklab lightness, chroma and hue (degrees) of a display-linear P3 color.
func oklab(_ p3: SIMD3<Double>) -> (l: Double, chroma: Double, hue: Double) {
    let xyz = ColorMath.displayP3ToXYZ * p3
    let m1 = simd_double3x3(rows: [
        SIMD3(0.8189330101, 0.3618667424, -0.1288597137),
        SIMD3(0.0329845436, 0.9293118715, 0.0361456387),
        SIMD3(0.0482003018, 0.2643662691, 0.6338517070),
    ])
    let m2 = simd_double3x3(rows: [
        SIMD3(0.2104542553, 0.7936177850, -0.0040720468),
        SIMD3(1.9779984951, -2.4285922050, 0.4505937099),
        SIMD3(0.0259040371, 0.7827717662, -0.8086757660),
    ])
    let lms = m1 * xyz
    let lab = m2 * SIMD3(cbrt(lms.x), cbrt(lms.y), cbrt(lms.z))
    return (lab.x, hypot(lab.y, lab.z), atan2(lab.z, lab.y) * 180 / .pi)
}

func hueDifference(_ a: Double, _ b: Double) -> Double {
    let d = abs(a - b).truncatingRemainder(dividingBy: 360)
    return min(d, 360 - d)
}

@Suite struct DisplayTransformTests {
    static let display = DisplayTransform(contrast: Double(ColorMath.toneContrast(0)), white: 2)

    /// The same curve applied straight to each Rec. 2020 channel, without the
    /// inset and outset: what a plain per-channel tone curve does.
    static func perChannel(_ c: SIMD3<Double>) -> SIMD3<Double> {
        let shaped = SIMD3(display.channel(c.x), display.channel(c.y), display.channel(c.z))
        return simd_clamp(ColorMath.rec2020ToDisplayP3 * shaped, SIMD3(repeating: 0), SIMD3(repeating: 1))
    }

    static let colors: [(String, SIMD3<Double>)] = [
        ("red", SIMD3(0.50, 0.05, 0.03)), ("skin", SIMD3(0.45, 0.25, 0.15)),
        ("foliage", SIMD3(0.08, 0.25, 0.05)), ("sky", SIMD3(0.08, 0.15, 0.40)),
        ("deep blue", SIMD3(0.03, 0.04, 0.35)), ("yellow", SIMD3(0.45, 0.40, 0.03)),
    ]
    static let exposures = [0.25, 0.5, 1, 2, 4, 8]

    /// Largest difference from the scene color's own hue, over the exposures
    /// where the rendered color still has chroma.
    static func hueDrift(_ color: SIMD3<Double>, _ f: (SIMD3<Double>) -> SIMD3<Double>) -> Double {
        let scene = oklab(ColorMath.rec2020ToDisplayP3 * color).hue
        return exposures.map { oklab(f(color * $0)) }
            .filter { $0.chroma > 0.04 }
            .map { hueDifference($0.hue, scene) }.max() ?? 0
    }

    @Test func neutralsStayNeutral() {
        for v in [0.001, 0.05, 0.18, 0.7, 1.5, 2, 10] {
            let p = Self.display.apply(SIMD3(repeating: v))
            #expect(simd_reduce_max(p) - simd_reduce_min(p) < 1e-9, "\(v): \(p)")
        }
        #expect(abs(Self.display.apply(SIMD3(repeating: 0.18)).y - 0.18) < 1e-9)
        #expect(simd_reduce_min(Self.display.apply(SIMD3(repeating: 2))) > 1 - 1e-9)
    }

    @Test func contrastIsTheSlopeAtMiddleGrey() {
        for slider: Float in [-50, 0, 60] {
            let c = Double(ColorMath.toneContrast(slider))
            let d = DisplayTransform(contrast: c, white: 3)
            let h = 1e-4
            let slope = (log(d.channel(0.18 * exp(h))) - log(d.channel(0.18 * exp(-h)))) / (2 * h)
            #expect(abs(slope - c) < 1e-3, "slider \(slider): \(slope) vs \(c)")
        }
    }

    @Test func outOfGamutAndNegativeInputsStayFinite() {
        for c in [SIMD3(-0.2, 0.3, 0.1), SIMD3(0, 0, 0), SIMD3(5, -1, 0.2), SIMD3(.infinity, 0, 0)] {
            let p = Self.display.apply(c)
            #expect(p.x.isFinite && p.y.isFinite && p.z.isFinite && p.min() >= 0 && p.max() <= 1, "\(c): \(p)")
        }
    }

    @Test(arguments: colors)
    func brightColorsFadeToWhite(name: String, color: SIMD3<Double>) {
        let normal = oklab(Self.display.apply(color))
        let bright = oklab(Self.display.apply(color * 64))
        #expect(bright.l > 0.97, "\(name): L \(bright.l)")
        #expect(bright.chroma < 0.3 * normal.chroma, "\(name): chroma \(bright.chroma) vs \(normal.chroma)")
    }

    @Test(arguments: colors)
    func huesHoldAsExposureRises(name: String, color: SIMD3<Double>) {
        let drift = Self.hueDrift(color, Self.display.apply)
        print("\(name): hue drift \(String(format: "%.1f", drift))° (per-channel curve: \(String(format: "%.1f", Self.hueDrift(color, Self.perChannel)))°)")
        #expect(drift < 11, "\(name): \(drift)°")
    }

    @Test func worstHueDriftIsFarBelowAPerChannelCurve() {
        let ours = Self.colors.map { Self.hueDrift($0.1, Self.display.apply) }.max()!
        let plain = Self.colors.map { Self.hueDrift($0.1, Self.perChannel) }.max()!
        #expect(ours < 0.5 * plain, "\(ours)° vs \(plain)°")
    }

    /// Oklab chroma over lightness, which scaling a color leaves unchanged:
    /// how saturated it looks, whatever its brightness.
    static func saturation(_ p3: SIMD3<Double>) -> Double {
        let c = oklab(p3)
        return c.chroma / max(c.l, 1e-9)
    }

    /// Saturation from 6 stops under to just under where the path to white
    /// starts, against the scene color's own: its largest and smallest ratio.
    static func saturationSpread(_ color: SIMD3<Double>, _ f: (SIMD3<Double>) -> SIMD3<Double>) -> (Double, Double) {
        let scene = saturation(ColorMath.rec2020ToDisplayP3 * color)
        let ratios = [1.0 / 64, 1.0 / 16, 1.0 / 4, 0.5].map { saturation(f(color * $0)) / scene }
        return (ratios.min()!, ratios.max()!)
    }

    @Test(arguments: colors)
    func saturationHoldsAcrossLightness(name: String, color: SIMD3<Double>) {
        let (low, high) = Self.saturationSpread(color, Self.display.apply)
        let (plainLow, plainHigh) = Self.saturationSpread(color, Self.perChannel)
        print("\(name): saturation \(String(format: "%.2f…%.2f", low, high)) of the scene's (per-channel curve: \(String(format: "%.2f…%.2f", plainLow, plainHigh)))")
        #expect(low > 0.97 && high < 1.03, "\(name): \(low)…\(high)")
    }
}

/// Shadows, highlights, whites and blacks.
@Suite struct ToneSliderTests {
    static let white = 4.0
    func transform(shadows: Double = 0, highlights: Double = 0, whites: Double = 0, blacks: Double = 0,
                   contrast: Float = 0) -> DisplayTransform {
        DisplayTransform(contrast: Double(ColorMath.toneContrast(contrast)), white: Self.white,
                         tones: DisplayTransform.tones(shadows: shadows, highlights: highlights,
                                                       whites: whites, blacks: blacks))
    }

    /// Each slider alone, as a unit vector of (shadows, highlights, whites, blacks).
    static let sliders: [(String, SIMD4<Double>)] = [
        ("shadows", SIMD4(1, 0, 0, 0)), ("highlights", SIMD4(0, 1, 0, 0)),
        ("whites", SIMD4(0, 0, 1, 0)), ("blacks", SIMD4(0, 0, 0, 1)),
    ]

    @Test func middleGreyStaysPut() {
        for (name, unit) in Self.sliders {
            for v in [-100.0, 100] {
                let s = unit * v
                let d = transform(shadows: s.x, highlights: s.y, whites: s.z, blacks: s.w)
                #expect(abs(d.channel(DisplayTransform.midGrey) - DisplayTransform.midGrey) < 1e-9, "\(name) \(v)")
            }
        }
    }

    @Test func eachMovesItsOwnPartOfTheRange() {
        let plain = transform()
        let dark = DisplayTransform.midGrey / 16, bright = Self.white / 4, deep = DisplayTransform.midGrey / 64
        // Shadows: the darker tones, not the brighter ones.
        #expect(transform(shadows: 100).channel(dark) > plain.channel(dark) * 1.5)
        #expect(transform(shadows: -100).channel(dark) < plain.channel(dark) / 1.5)
        #expect(transform(shadows: 100).channel(bright) == plain.channel(bright))
        // Highlights: the brighter tones, not the darker ones.
        #expect(transform(highlights: 100).channel(bright) > plain.channel(bright) + 0.05)
        #expect(transform(highlights: -100).channel(bright) < plain.channel(bright) - 0.05)
        #expect(transform(highlights: -100).channel(dark) == plain.channel(dark))
        // Whites: below, nothing reaches white; above, more clips.
        #expect(plain.channel(Self.white) > 0.999)
        #expect(transform(whites: -100).channel(Self.white) < 0.7)
        #expect(plain.channel(bright * 1.5) < 0.99 && transform(whites: 100).channel(bright * 1.5) > 0.999)
        // Blacks: above, black is lifted; below, more crushes.
        #expect(plain.channel(0) < 1e-6 && transform(blacks: 100).channel(0) > 0.005)
        #expect(plain.channel(deep) > 1e-4 && transform(blacks: -100).channel(deep) < plain.channel(deep) / 4)
    }

    @Test(arguments: [Float(-100), 0, 100])
    func theCurveKeepsRisingWithEverySetting(contrast: Float) {
        let ends = [-100.0, 0, 100]
        for s in ends { for h in ends { for w in ends { for b in ends {
            let d = transform(shadows: s, highlights: h, whites: w, blacks: b, contrast: contrast)
            var last = -Double.infinity
            for i in 0...2000 {
                let y = d.curve(Double(i) / 2000)
                #expect(y >= last - 1e-12, "falls at \(i) with \(s), \(h), \(w), \(b), contrast \(contrast)")
                if y < last - 1e-12 { return }
                last = y
            }
        } } } }
    }

    @Test func hueHoldsInTheShadows() {
        // The sliders act on the largest channel and scale all three alike.
        let color = SIMD3(0.012, 0.006, 0.003)
        let plain = transform().apply(color), lifted = transform(shadows: 100).apply(color)
        #expect(lifted.x > plain.x)
        #expect(abs(lifted.y / lifted.x - plain.y / plain.x) < 0.02)
        #expect(abs(lifted.z / lifted.x - plain.z / plain.x) < 0.02)
    }
}
