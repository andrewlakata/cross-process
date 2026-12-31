import Foundation
import simd

/// Scene-linear Rec. 2020 to display-linear Display P3: an AgX-style display
/// rendering transform (after Troy Sobotka's AgX, as in Blender and darktable),
/// changed so saturation holds across lightness.
///
/// 1. Inset: colors are pulled toward neutral by pretending they are expressed
///    in a smaller set of primaries.
/// 2. Tone: log2 exposure relative to middle grey, from `blackEV` to the white
///    point, is shaped by a curve with a power toe and shoulder that runs
///    exactly through middle grey with the requested contrast and reaches 1.0
///    exactly at white.
///    - Below the last `pathToWhiteStops` before white, the curve is applied to
///      the color's largest channel and all three channels are scaled by the
///      same factor. The ratios between channels, and so hue and saturation,
///      come through unchanged: a per-channel curve would oversaturate dark
///      colors (its toe steepens) and wash out bright ones (its shoulder flattens).
///    - Toward white it blends into the curve applied to each channel on its
///      own, which is what lets very bright colors fade to white. The inset
///      keeps that blend from skewing hues.
/// 3. Outset: the inverse inset.
///
/// Shadows, highlights, whites and blacks reshape the curve's output (see
/// `adjust`), so they act on the same largest channel and keep hue and
/// saturation too.
///
/// Neutral colors stay neutral, and middle grey (0.18) stays at 0.18.
public struct DisplayTransform: Equatable, Sendable {
    public static let midGrey = 0.18
    /// Darkest exposure that is not black, in stops below middle grey.
    public static let blackEV = -10.0
    /// The curve's output is treated as display-encoded with this gamma.
    static let curveGamma = 2.2
    static let toePower = 1.5
    static let shoulderPower = 1.5
    /// Over how many stops below white colors blend from keeping their
    /// saturation to fading to white. Chart colors (white patch included) sit
    /// below this range at normal exposure.
    static let pathToWhiteStops = 2.5

    /// How far each Rec. 2020 primary is moved toward white for the inset,
    /// and how far it is turned around white (degrees, counterclockwise in xy).
    /// Tuned to minimize Oklab hue drift, measured against the scene color, for
    /// red, skin, foliage, sky, deep blue and yellow from 1/4× to 8× exposure,
    /// keeping mid-tone saturation within 5% of a plain curve (see the tests).
    /// Stronger insets drift slightly less but wash out highlights faster.
    static let insetAmounts = SIMD3<Double>(0.5, 0.5, 0.5)
    static let insetRotations = SIMD3<Double>(0, -3, 0)

    static let rec2020Primaries: [Chromaticity] = [
        Chromaticity(x: 0.708, y: 0.292), Chromaticity(x: 0.170, y: 0.797), Chromaticity(x: 0.131, y: 0.046),
    ]
    /// The working space's own white, exactly as its matrix has it.
    static let workingWhite = Chromaticity(xyz: ColorMath.rec2020ToXYZ * SIMD3(1, 1, 1))

    /// Working RGB to inset RGB.
    public static let inset = insetMatrix(amounts: insetAmounts, rotations: insetRotations)

    /// Inset RGB (after the curve, linearized) back to working RGB.
    public static let outset = inset.inverse

    static func insetMatrix(amounts: SIMD3<Double>, rotations: SIMD3<Double>) -> simd_double3x3 {
        let w = workingWhite
        let primaries = (0..<3).map { i in
            let p = rec2020Primaries[i], f = 1 - amounts[i], a = rotations[i] * .pi / 180
            let dx = (p.x - w.x) * f, dy = (p.y - w.y) * f
            return Chromaticity(x: w.x + dx * cos(a) - dy * sin(a), y: w.y + dx * sin(a) + dy * cos(a))
        }
        return ColorMath.rec2020ToXYZ.inverse * rgbToXYZ(primaries: primaries, white: w)
    }

    static func rgbToXYZ(primaries: [Chromaticity], white: Chromaticity) -> simd_double3x3 {
        let m = simd_double3x3(columns: (primaries[0].xyz, primaries[1].xyz, primaries[2].xyz))
        let scale = m.inverse * white.xyz
        return m * simd_double3x3(diagonal: scale)
    }

    /// Slope of log(display) against log(scene) at middle grey.
    public let contrast: Double
    /// Scene value that lands exactly on display white.
    public let white: Double
    /// The tone sliders as amounts on the curve's output (encoded 0...1):
    /// shadows, highlights, whites, blacks.
    public let tones: SIMD4<Double>

    /// The most each slider moves the curve, at ±100. Small enough that
    /// the curve keeps rising with all four at either end (see the tests):
    /// shadows +100 is about a stop brighter in the darker shadows.
    static let toneReach = SIMD4<Double>(0.09, 0.09, 0.2, 0.1)

    /// Slider values, -100...100 each, as `tones`.
    public static func tones(shadows: Double, highlights: Double, whites: Double, blacks: Double) -> SIMD4<Double> {
        simd_clamp(SIMD4(shadows, highlights, whites, blacks) / 100, SIMD4(repeating: -1), SIMD4(repeating: 1))
            * toneReach
    }

    let range: Double        // stops from black to white
    let pivotT: Double       // where middle grey sits in 0...1
    let pivotY: Double       // middle grey, curve-encoded
    let toeScale: Double
    let shoulderScale: Double
    let toeNorm: Double
    let shoulderNorm: Double

    public init(contrast: Double, white: Double, tones: SIMD4<Double> = .zero) {
        let g = Self.midGrey
        let whiteEV = max(1, log2(white / g))
        self.contrast = contrast
        self.tones = tones
        self.white = g * exp2(whiteEV)
        range = whiteEV - Self.blackEV
        pivotT = -Self.blackEV / range
        pivotY = pow(g, 1 / Self.curveGamma)
        // Slope at the pivot in curve units: d(encoded)/d(log2 scene) · stops per unit.
        let slope = pivotY * log(2) / Self.curveGamma * contrast * range

        // g(u) = u / (1 + u^p)^(1/p) rises from slope 1 to an asymptote of 1.
        // Scaling it to end exactly at (1, 1) and start with `slope` has a
        // closed form; a slope too low for that just gets a straight line.
        func scale(span: Double, height: Double, power p: Double) -> Double {
            let need = slope * span / height
            guard need > 1 else { return 1e-4 }
            return pow(pow(need, p) - 1, 1 / p) / span
        }
        shoulderScale = scale(span: 1 - pivotT, height: 1 - pivotY, power: Self.shoulderPower)
        toeScale = scale(span: pivotT, height: pivotY, power: Self.toePower)
        shoulderNorm = Self.g(shoulderScale * (1 - pivotT), Self.shoulderPower)
        toeNorm = Self.g(toeScale * pivotT, Self.toePower)
    }

    static func g(_ u: Double, _ p: Double) -> Double { u / pow(1 + pow(u, p), 1 / p) }

    /// The curve, from log position 0...1 to encoded display 0...1, with
    /// the tone sliders applied.
    public func curve(_ t: Double) -> Double {
        let t = min(max(t, 0), 1)
        let y = t >= pivotT
            ? pivotY + (1 - pivotY) * Self.g(shoulderScale * (t - pivotT), Self.shoulderPower) / shoulderNorm
            : pivotY - pivotY * Self.g(toeScale * (pivotT - t), Self.toePower) / toeNorm
        return adjust(y)
    }

    /// The tone sliders on an encoded value. Middle grey stays where it is.
    /// - Shadows: a smooth rise or dip between black and middle grey,
    ///   most at halfway.
    /// - Highlights: the same between middle grey and white.
    /// - Whites: moves white up (more clips) or down (nothing reaches
    ///   white), fading out toward middle grey.
    /// - Blacks: moves black up (lifted) or down (more crushes), fading
    ///   out toward middle grey.
    public func adjust(_ y: Double) -> Double {
        guard tones != .zero else { return y }
        let below = min(max(y / pivotY, 0), 1), above = min(max((y - pivotY) / (1 - pivotY), 0), 1)
        func bump(_ u: Double) -> Double { let s = sin(.pi * u); return s * s }
        func smooth(_ u: Double) -> Double { u * u * (3 - 2 * u) }
        return y + tones.x * bump(below) + tones.y * bump(above)
            + tones.z * smooth(above) + tones.w * (1 - smooth(below))
    }

    /// One channel: scene-linear to display-linear.
    public func channel(_ x: Double) -> Double {
        let floor = Self.midGrey * exp2(Self.blackEV)
        let t = (log2(max(x, floor) / Self.midGrey) - Self.blackEV) / range
        // Rounding can leave the curve a hair below 0, and pow would make that NaN.
        return pow(min(max(curve(t), 0), 1), Self.curveGamma)
    }

    /// How far toward a per-channel curve a color with this largest inset
    /// channel goes: 0 up to `pathToWhiteStops` below white, 1 at white.
    func pathToWhite(_ norm: Double) -> Double {
        let u = min(max((log2(max(norm, 1e-30) / white) + Self.pathToWhiteStops) / Self.pathToWhiteStops, 0), 1)
        return u * u * (3 - 2 * u)
    }

    /// Scene-linear Rec. 2020 to display-linear Display P3, clamped to 0...1.
    public func apply(_ rec2020: SIMD3<Double>) -> SIMD3<Double> {
        let inset = simd_min(Self.inset * rec2020, SIMD3(repeating: white * 1e4))
        let floor = Self.midGrey * exp2(Self.blackEV)
        let norm = max(inset.max(), floor)
        let kept = simd_max(inset, .zero) / norm * channel(norm)
        let separate = SIMD3(channel(inset.x), channel(inset.y), channel(inset.z))
        let shaped = kept + (separate - kept) * pathToWhite(norm)
        let p3 = ColorMath.rec2020ToDisplayP3 * (Self.outset * shaped)
        return simd_clamp(p3, SIMD3(repeating: 0), SIMD3(repeating: 1))
    }
}
