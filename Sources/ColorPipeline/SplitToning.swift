import Foundation
import simd

/// Split toning, as in Lightroom: one colour into the shadows and another
/// into the highlights, with a balance that moves where one hands over to
/// the other. On the developed image, after Selective Color and Black &
/// White (so it tones a black and white photo) and before the tone curve.
///
/// Works in OKLab: the tint is a push of the pixel's colour (a, b) toward
/// the hue, by up to `maxChroma` at saturation 100, so lightness is left
/// alone. Shadows and highlights blend smoothly across the middle tones,
/// and the tint fades out into pure black and pure white so they stay clean.
public struct SplitToning: Equatable, Sendable {
    /// Degrees on the colour wheel photo apps use (0 red, 60 yellow, 120
    /// green, 180 cyan, 240 blue, 300 magenta). The defaults are the
    /// classic warm highlights and cool shadows, so raising a saturation
    /// alone gives a familiar tone.
    public var highlightHue = 45.0
    /// 0...100.
    public var highlightSaturation = 0.0
    public var shadowHue = 220.0
    public var shadowSaturation = 0.0
    /// -100 (all shadows) ... 100 (all highlights).
    public var balance = 0.0

    public init() {}

    public var isNeutral: Bool { highlightSaturation == 0 && shadowSaturation == 0 }

    /// OKLab chroma added at saturation 100: a strong but not garish tint.
    public static let maxChroma = 0.08
    /// OKLab lightness where shadows hand over to highlights, at balance 0,
    /// and how far balance ±100 moves it.
    static let middle = 0.55, balanceRange = 0.35
    /// Half the width of the hand-over, in OKLab lightness.
    static let blend = 0.3
    /// The tint fades out below this lightness and above `whiteFade`.
    static let blackFade = 0.12, whiteFade = 0.97

    /// The tint at full weight, as an OKLab (a, b) push: shadows, highlights.
    public var pushes: (shadow: SIMD2<Double>, highlight: SIMD2<Double>) {
        (Self.direction(hue: shadowHue) * Self.maxChroma * min(max(shadowSaturation, 0), 100) / 100,
         Self.direction(hue: highlightHue) * Self.maxChroma * min(max(highlightSaturation, 0), 100) / 100)
    }

    /// The hand-over point (OKLab lightness): lower with a positive balance,
    /// so more of the picture counts as highlights.
    public var pivot: Double { Self.middle - min(max(balance, -100), 100) / 100 * Self.balanceRange }

    /// How much of the highlight tint (the rest is shadow tint) and of the
    /// tint at all, at an OKLab lightness.
    static func weights(lightness L: Double, pivot: Double) -> (highlight: Double, amount: Double) {
        let highlight = ColorMixer.smoothstep(pivot - blend, pivot + blend, L)
        let amount = ColorMixer.smoothstep(0, blackFade, L) * (1 - ColorMixer.smoothstep(whiteFade, 1, L))
        return (highlight, amount)
    }

    /// The OKLab (a, b) direction of a colour-wheel hue: the hue of the
    /// fully saturated Display P3 colour there, so the wheel's even steps
    /// look like the colours people expect.
    public static func direction(hue: Double) -> SIMD2<Double> {
        let h = ((hue.truncatingRemainder(dividingBy: 360)) + 360).truncatingRemainder(dividingBy: 360) / 60
        let x = 1 - abs(h.truncatingRemainder(dividingBy: 2) - 1)
        let rgb: SIMD3<Double>
        switch Int(h) {
        case 0: rgb = SIMD3(1, x, 0)
        case 1: rgb = SIMD3(x, 1, 0)
        case 2: rgb = SIMD3(0, 1, x)
        case 3: rgb = SIMD3(0, x, 1)
        case 4: rgb = SIMD3(x, 0, 1)
        default: rgb = SIMD3(1, 0, x)
        }
        // The wheel is on display-encoded values, as a colour picker's is.
        let linear = SIMD3(TransferFunction.decodeSRGB(Float(rgb.x)), TransferFunction.decodeSRGB(Float(rgb.y)),
                           TransferFunction.decodeSRGB(Float(rgb.z)))
        let lms = ColorMixer.p3ToLMS * SIMD3<Double>(linear)
        let lab = ColorMixer.lmsToLab * SIMD3(cbrt(lms.x), cbrt(lms.y), cbrt(lms.z))
        let ab = SIMD2(lab.y, lab.z)
        let length = (ab.x * ab.x + ab.y * ab.y).squareRoot()
        return length > 0 ? ab / length : .zero
    }

    /// The CPU reference: linear Display P3 (0...1) in and out.
    public func apply(_ c: SIMD3<Double>) -> SIMD3<Double> {
        guard !isNeutral else { return c }
        let lms = ColorMixer.p3ToLMS * simd_max(c, .zero)
        var lab = ColorMixer.lmsToLab * SIMD3(cbrt(lms.x), cbrt(lms.y), cbrt(lms.z))
        let (highlight, amount) = Self.weights(lightness: lab.x, pivot: pivot)
        let (s, h) = pushes
        let push = (s * (1 - highlight) + h * highlight) * amount
        lab.y += push.x
        lab.z += push.y
        let back = ColorMixer.labToLMS * lab
        return simd_clamp(ColorMixer.lmsToP3 * (back * back * back), .zero, SIMD3(repeating: 1))
    }

    /// The colour a hue and saturation tint toward, for the panel's swatch:
    /// sRGB-encoded, 0...1.
    public static func swatch(hue: Double, saturation: Double) -> SIMD3<Double> {
        var tone = SplitToning()
        tone.highlightHue = hue
        tone.highlightSaturation = max(saturation, 0)
        tone.shadowHue = hue
        tone.shadowSaturation = max(saturation, 0)
        let grey = Double(TransferFunction.decodeSRGB(0.6))
        let tinted = tone.apply(SIMD3(repeating: grey))
        return SIMD3(Double(TransferFunction.encodeSRGB(Float(tinted.x))),
                     Double(TransferFunction.encodeSRGB(Float(tinted.y))),
                     Double(TransferFunction.encodeSRGB(Float(tinted.z))))
    }
}
