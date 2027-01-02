import Foundation
import simd

/// The built-in Standard look: a lively rendering for photos without a film
/// look, close to a Nikon camera's Standard picture control. The base
/// rendering is deliberately neutral (gentle contrast, restrained colour,
/// room above white); this adds the contrast and colour people expect from a
/// photo with no edits.
///
/// Made here from a few settings, not from anyone's profile: a curve on OKLab
/// lightness (so hue and the balance between channels hold), and for each of
/// a ring of hues a chroma gain, a small turn of hue and a lightness change
/// in proportion to chroma (so greys follow the curve alone). The gains ease
/// off toward white. Baked into an RGB table so it runs through the same
/// stage, and Amount, as converted looks.
extension Look {
    public struct StandardSettings: Equatable, Sendable {
        /// OKLab lightness in → out, 0...1, through (0, 0) and (1, 1).
        public var lightness: ToneCurve.Points
        /// OKLab hues (degrees, ascending) where the per-hue settings below
        /// are given; between two, they blend (cos² weights, as Selective
        /// Color's bands do).
        public var hues: [Double]
        /// OKLab chroma scale at each hue, in the midtones.
        public var chromaByHue: [Double]
        /// Degrees of hue turn at each hue.
        public var hueShift: [Double]
        /// OKLab lightness added per unit of chroma at each hue (a vivid
        /// colour moves most, a grey not at all).
        public var lightnessByChroma: [Double]
        /// Every chroma gain's distance from 1, scaled: 1 as tuned.
        public var chroma: Double
        /// Lightness above which the chroma gain fades to 1 by white.
        public var chromaFadeFrom: Double
        /// Extra contrast on top of the lightness curve: its slope at middle
        /// grey is multiplied by this, with black, white and middle grey
        /// staying where the curve puts them. 1 leaves the curve as it is.
        public var contrast: Double
        /// Extra saturation on top of the per-hue gains: every colour's
        /// chroma in the midtones is multiplied by this (easing off toward
        /// white as the gains do). 1 leaves them as they are.
        public var saturation: Double
        /// OKLab (a, b) added in the shadows and in the highlights: a cast,
        /// as film and its scanner give. Black and white stay as they are.
        public var shadowTint = SIMD2<Double>.zero
        public var highlightTint = SIMD2<Double>.zero
        /// For black and white: how much each linear Display P3 channel
        /// makes the grey (summing to 1), as a film's sensitivity to colour.
        /// The lightness curve then shapes the grey; per-hue settings are unused.
        public var greyMix: SIMD3<Double>?

        public init(lightness: ToneCurve.Points, hues: [Double], chromaByHue: [Double], hueShift: [Double],
                    lightnessByChroma: [Double], chroma: Double = 1, chromaFadeFrom: Double,
                    contrast: Double = 1, saturation: Double = 1, shadowTint: SIMD2<Double> = .zero, highlightTint: SIMD2<Double> = .zero,
                    greyMix: SIMD3<Double>? = nil) {
            precondition(hues.count == chromaByHue.count && hues.count == hueShift.count
                         && hues.count == lightnessByChroma.count && hues.count >= 2)
            self.lightness = lightness
            self.hues = hues
            self.chromaByHue = chromaByHue
            self.hueShift = hueShift
            self.lightnessByChroma = lightnessByChroma
            self.chroma = chroma
            self.chromaFadeFrom = chromaFadeFrom
            self.contrast = contrast
            self.saturation = saturation
            self.shadowTint = shadowTint
            self.highlightTint = highlightTint
            self.greyMix = greyMix
        }

        /// Fitted to a Nikon camera's own JPEGs (Standard picture control)
        /// of a ColorChecker shot at six exposures, against this app's base
        /// rendering of the same raws: the curve from the grey patches, the
        /// per-hue settings from the colours. Greens and blues gain the most
        /// colour, reds, oranges and yellows little. Then 10% more contrast
        /// and saturation than the fit, by preference: the fit alone looked
        /// a little flat.
        public static let tuned = StandardSettings(
            lightness: [SIMD2(0, 0), SIMD2(0.15, 0.142), SIMD2(0.2, 0.183), SIMD2(0.3, 0.276), SIMD2(0.45, 0.428),
                        SIMD2(0.6, 0.59), SIMD2(0.7, 0.718), SIMD2(0.75, 0.79), SIMD2(0.81, 0.857),
                        SIMD2(0.85, 0.898), SIMD2(0.9, 0.942), SIMD2(0.95, 0.973), SIMD2(1, 1)],
            hues: [20, 45, 70, 95, 122, 140, 180, 237, 268, 295, 318, 345],
            chromaByHue: [1.19, 1.173, 1.092, 1.041, 1.238, 1.256, 1.0, 1.16, 1.339, 1.326, 1.313, 1.187],
            hueShift: [2.78, 3.29, -5.52, -0.97, -0.31, -2.48, -3.98, 5.6, 0.8, -1.63, -2.32, -0.84],
            lightnessByChroma: [0.069, 0.054, -0.003, -0.17, -0.144, -0.04, 0.192, 0.168, 0.069, 0.065, 0.113, 0.168],
            chromaFadeFrom: 0.8, contrast: 1.1, saturation: 1.1)

        /// OKLab lightness of middle grey (0.18), which the display
        /// transform leaves at 0.18.
        static let midGreyL = cbrt(0.18)

        /// The lightness curve, then `contrast` about where it puts middle
        /// grey: a power on each side of it, so the slope there is scaled by
        /// `contrast` while 0 and 1 stay put.
        func curve(_ L: Double) -> Double {
            let y = ToneCurve.evaluate(lightness, at: min(max(L, 0), 1))
            guard contrast != 1 else { return y }
            let p = ToneCurve.evaluate(lightness, at: Self.midGreyL)
            return y < p ? p * pow(y / p, contrast) : 1 - (1 - p) * pow((1 - y) / (1 - p), contrast)
        }

        /// The settings at an OKLab hue (degrees): chroma gain, hue turn,
        /// lightness per chroma.
        func atHue(_ hue: Double) -> (gain: Double, turn: Double, lift: Double) {
            let h = (hue.truncatingRemainder(dividingBy: 360) + 360).truncatingRemainder(dividingBy: 360)
            let n = hues.count
            var i = n - 1, t = 0.0
            if let k = (0..<(n - 1)).first(where: { h >= hues[$0] && h < hues[$0 + 1] }) {
                i = k
                t = (h - hues[k]) / (hues[k + 1] - hues[k])
            } else {
                // Between the last hue and the first, across 0°.
                let a = hues[n - 1], b = hues[0] + 360, x = h < hues[0] ? h + 360 : h
                t = (x - a) / (b - a)
            }
            let j = (i + 1) % n
            let w = pow(cos(.pi / 2 * t), 2)
            func blend(_ v: [Double]) -> Double { w * v[i] + (1 - w) * v[j] }
            return ((1 + (blend(chromaByHue) - 1) * chroma) * saturation, blend(hueShift), blend(lightnessByChroma))
        }
    }

    /// Where Standard says it comes from: not a folder on disk, but a
    /// stable path, so a sidecar can name it like any other look.
    public static let standardFolder = builtInFolder("Standard")

    /// True for looks made by the app rather than loaded from a folder.
    public var isBuiltIn: Bool { folder?.path.hasPrefix(Self.builtInRoot) == true }

    static let builtInRoot = "/cross-process/built-in/"

    /// The stable path a built-in look is named by.
    static func builtInFolder(_ name: String) -> URL {
        URL(fileURLWithPath: builtInRoot + name, isDirectory: true)
    }

    public static let standard = makeStandard(.tuned)

    public static func makeStandard(_ s: StandardSettings, name: String = "Standard", size n: Int = 33) -> Look {
        var values: [SIMD3<Float>] = []
        values.reserveCapacity(n * n * n)
        for b in 0..<n { for g in 0..<n { for r in 0..<n {
            let encoded = SIMD3(Double(r), Double(g), Double(b)) / Double(n - 1)
            values.append(SIMD3<Float>(standardColor(encoded, s)))
        }}}
        var look = Look(name: name, rgb: RGBTable(size: n, values: values), amountRange: 0...2)
        look.folder = builtInFolder(name)
        look.monochrome = s.greyMix != nil
        return look
    }

    /// One table entry: display-encoded ProPhoto (gamma 1.8) in and out, the
    /// RGB table's own space.
    static func standardColor(_ encoded: SIMD3<Double>, _ s: StandardSettings) -> SIMD3<Double> {
        let linear = SIMD3(pow(encoded.x, proPhotoGamma), pow(encoded.y, proPhotoGamma), pow(encoded.z, proPhotoGamma))
        let input = proPhotoToDisplayP3 * linear
        if let mix = s.greyMix { return greyColor(input, mix: mix, s) }
        let lms = ColorMixer.p3ToLMS * simd_max(input, .zero)
        let lab = ColorMixer.lmsToLab * SIMD3(cbrt(lms.x), cbrt(lms.y), cbrt(lms.z))
        let L = lab.x
        let chroma = (lab.y * lab.y + lab.z * lab.z).squareRoot()
        let hue = atan2(lab.z, lab.y) * 180 / .pi
        let (hueGain, turn, lift) = s.atHue(hue)
        // Hue settings fade in from grey, which has no hue to go by.
        let colourful = ColorMixer.smoothstep(0, 0.02, chroma)
        let curved = s.curve(L)
        // Full effect through the midtones, none at white, so highlights
        // stay clean (and near-white greys, which the table blends from
        // colours around them, stay neutral).
        let fade = 1 - ColorMixer.smoothstep(s.chromaFadeFrom, 1, curved)
        let newL = min(max(curved + lift * chroma * fade, 0), 1)
        var gain = 1 + (hueGain - 1) * fade
        let angle = (hue + turn * colourful * fade) * .pi / 180
        let cast = tint(at: newL, s)
        func shaped(_ gain: Double) -> SIMD3<Double> {
            let c = chroma * gain
            let back = ColorMixer.labToLMS * SIMD3(newL, c * cos(angle) + cast.x, c * sin(angle) + cast.y)
            return ColorMixer.lmsToP3 * (back * back * back)
        }
        // Stay inside Display P3: less gain where the full one would leave it.
        var out = shaped(gain)
        if out.min() < 0 || out.max() > 1, gain > 1 {
            var lo = 1.0, hi = gain
            for _ in 0..<20 {
                let mid = (lo + hi) / 2
                let c = shaped(mid)
                if c.min() < 0 || c.max() > 1 { hi = mid } else { lo = mid }
            }
            gain = lo
            out = shaped(gain)
        }
        return encodedProPhoto(out)
    }

    /// The shadow and highlight casts at an OKLab lightness: the shadow one
    /// strongest in the lower midtones, the highlight one in the upper,
    /// neither at black or white. The highlight cast is gone before the
    /// brightest tones, so snow, clouds and white walls stay clean: laid on
    /// a cool white it made a muddy lavender grey.
    static func tint(at L: Double, _ s: StandardSettings) -> SIMD2<Double> {
        let shadows = ColorMixer.smoothstep(0, 0.18, L) * (1 - ColorMixer.smoothstep(0.18, 0.6, L))
        let highlights = ColorMixer.smoothstep(0.4, 0.78, L) * (1 - ColorMixer.smoothstep(0.8, 0.93, L))
        return s.shadowTint * shadows + s.highlightTint * highlights
    }

    /// A black and white entry: the film's grey from the colour, through
    /// the lightness curve.
    static func greyColor(_ input: SIMD3<Double>, mix: SIMD3<Double>, _ s: StandardSettings) -> SIMD3<Double> {
        let grey = max(simd_dot(simd_max(input, .zero), mix / mix.sum()), 0)
        // OKLab lightness of a grey is its cube root.
        let L = s.curve(cbrt(grey))
        let out = SIMD3<Double>(repeating: L * L * L)
        return encodedProPhoto(out)
    }

    /// Display P3 (linear) to the RGB table's space.
    static func encodedProPhoto(_ p3: SIMD3<Double>) -> SIMD3<Double> {
        let back = displayP3ToProPhoto * simd_clamp(p3, .zero, SIMD3(repeating: 1))
        let clamped = simd_clamp(back, .zero, SIMD3(repeating: 1))
        return SIMD3(pow(clamped.x, 1 / proPhotoGamma), pow(clamped.y, 1 / proPhotoGamma), pow(clamped.z, 1 / proPhotoGamma))
    }
}
