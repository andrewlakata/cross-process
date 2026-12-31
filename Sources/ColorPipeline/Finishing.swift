import Foundation
import simd

/// Selective color: hue, saturation and luminance for eight bands of hue,
/// on the developed image (after the display transform and the look).
///
/// Works in OKLab, where hue and chroma are perceptually even: a pixel's
/// hue blends the two bands either side of it (cos² weights, which sum to
/// one), so adjustments fade smoothly across the wheel. Greys have no hue:
/// hue and luminance changes fade out as chroma falls to zero, and
/// saturation, a scale on chroma, leaves them alone by itself.
public struct ColorMixer: Equatable, Sendable {
    public enum Band: Int, CaseIterable, Sendable, Identifiable {
        case red, orange, yellow, green, aqua, blue, purple, magenta
        public var id: Self { self }
        public var title: String {
            ["Red", "Orange", "Yellow", "Green", "Aqua", "Blue", "Purple", "Magenta"][rawValue]
        }
    }

    /// OKLab hue (degrees) at the center of each band: the hues of red,
    /// orange (#FF8000), yellow, green, cyan, blue, purple (#8000FF) and
    /// magenta on a display, nudged where photos need it (yellow toward
    /// foliage, blue toward sky).
    public static let centers: [Double] = [29, 55, 105, 142, 195, 260, 295, 330]
    /// Degrees of hue turn at ±100.
    public static let hueRange = 30.0
    /// Stops of OKLab lightness scaling at ±100 (L is a cube root, so a
    /// half-stop on L is about a stop and a half of light).
    public static let lightnessStops = 0.5
    /// Chroma below which hue and luminance changes fade out.
    public static let greyChroma = 0.06

    /// -100...100 for each band, in `Band` order.
    public var hue = [Double](repeating: 0, count: 8)
    public var saturation = [Double](repeating: 0, count: 8)
    public var luminance = [Double](repeating: 0, count: 8)

    public init() {}

    public var isNeutral: Bool {
        (hue + saturation + luminance).allSatisfy { $0 == 0 }
    }

    /// The two bands around an OKLab hue (degrees) and their weights.
    public static func weights(hue: Double) -> (Int, Double, Int, Double) {
        let h = (hue.truncatingRemainder(dividingBy: 360) + 360).truncatingRemainder(dividingBy: 360)
        let n = centers.count
        func pair(_ i: Int, _ j: Int, _ t: Double) -> (Int, Double, Int, Double) {
            let w = cos(.pi / 2 * t)
            return (i, w * w, j, 1 - w * w)
        }
        for i in 0..<(n - 1) where h >= centers[i] && h < centers[i + 1] {
            return pair(i, i + 1, (h - centers[i]) / (centers[i + 1] - centers[i]))
        }
        // Between the last center and the first, across 0°.
        let a = centers[n - 1], b = centers[0] + 360, x = h < centers[0] ? h + 360 : h
        return pair(n - 1, 0, (x - a) / (b - a))
    }

    // MARK: OKLab

    /// Linear Display P3 to OKLab's cone space, and back.
    public static let p3ToLMS: simd_double3x3 = {
        let xyzToLMS = simd_double3x3(rows: [
            SIMD3(0.8189330101, 0.3618667424, -0.1288597137),
            SIMD3(0.0329845436, 0.9293118715, 0.0361456387),
            SIMD3(0.0482003018, 0.2643662691, 0.6338517070),
        ])
        // Scaled so Display P3 white lands exactly on OKLab's neutral: the
        // published matrix assumes a D65 a hair off this one, which would
        // tint greys (about 0.02%) on the way back.
        let m = xyzToLMS * ColorMath.displayP3ToXYZ
        let white = m * SIMD3<Double>(1, 1, 1)
        return simd_double3x3(diagonal: 1 / white) * m
    }()
    public static let lmsToP3 = p3ToLMS.inverse
    static let lmsToLab = simd_double3x3(rows: [
        SIMD3(0.2104542553, 0.7936177850, -0.0040720468),
        SIMD3(1.9779984951, -2.4285922050, 0.4505937099),
        SIMD3(0.0259040371, 0.7827717662, -0.8086757660),
    ])
    static let labToLMS = simd_double3x3(rows: [
        SIMD3(1, 0.3963377774, 0.2158037573),
        SIMD3(1, -0.1055613458, -0.0638541728),
        SIMD3(1, -0.0894841775, -1.2914855480),
    ])

    /// The CPU reference: linear Display P3 (0...1) in and out.
    /// Vibrance's chroma gain at a colour (-100...100): up, muted colours
    /// gain most and vivid ones hardly at all, and skin tones (OKLab hue
    /// near 55° at modest chroma) half as much; down, vivid colours lose most.
    public static func vibranceGain(_ vibrance: Double, chroma: Double, hue: Double) -> Double {
        guard vibrance != 0 else { return 1 }
        let v = min(max(vibrance, -100), 100) / 100
        let vivid = min(max(chroma / vibranceFullChroma, 0), 1)
        if v < 0 { return max(0, 1 + v * (0.3 + 0.7 * vivid)) }
        var turn = abs((hue - skinHue).truncatingRemainder(dividingBy: 360))
        turn = min(turn, 360 - turn)
        let near = turn < skinHalfWidth ? pow(cos(turn / skinHalfWidth * .pi / 2), 2) : 0
        let skin = near * (1 - smoothstep(0.08, 0.14, chroma))
        return 1 + v * (1 - vivid) * (1 - 0.5 * skin)
    }
    /// OKLab chroma treated as fully vivid by vibrance.
    static let vibranceFullChroma = 0.2
    static let skinHue = 55.0
    static let skinHalfWidth = 25.0

    /// `saturation` and `vibrance` are Basic's sliders, -100...100: chroma
    /// everywhere, greys included, and chroma weighted toward muted colours
    /// (see `vibranceGain`), on top of the bands.
    public func apply(_ c: SIMD3<Double>, saturation global: Double = 0, vibrance: Double = 0) -> SIMD3<Double> {
        guard !isNeutral || global != 0 || vibrance != 0 else { return c }
        let lms = Self.p3ToLMS * simd_max(c, .zero)
        let lab = Self.lmsToLab * SIMD3(cbrt(lms.x), cbrt(lms.y), cbrt(lms.z))
        var L = lab.x
        var chroma = (lab.y * lab.y + lab.z * lab.z).squareRoot()
        var h = atan2(lab.z, lab.y) * 180 / .pi
        let (i, wi, j, wj) = Self.weights(hue: h)
        let dh = wi * hue[i] + wj * hue[j]
        let ds = wi * saturation[i] + wj * saturation[j]
        let dl = wi * luminance[i] + wj * luminance[j]
        let g = Self.smoothstep(0, Self.greyChroma, chroma)
        h += dh / 100 * Self.hueRange * g
        chroma *= Self.vibranceGain(vibrance, chroma: chroma, hue: (h + 360).truncatingRemainder(dividingBy: 360))
        chroma *= max(0, 1 + ds / 100) * max(0, 1 + global / 100)
        L *= exp2(dl / 100 * Self.lightnessStops * g)
        let a = chroma * cos(h * .pi / 180), b = chroma * sin(h * .pi / 180)
        let back = Self.labToLMS * SIMD3(L, a, b)
        let out = Self.lmsToP3 * (back * back * back)
        return simd_clamp(out, .zero, SIMD3(repeating: 1))
    }

    static func smoothstep(_ a: Double, _ b: Double, _ x: Double) -> Double {
        let t = min(max((x - a) / (b - a), 0), 1)
        return t * t * (3 - 2 * t)
    }
}

/// A point curve on the developed image's display-encoded values (the
/// sRGB curve Display P3 uses), as in Lightroom: a master curve on all three
/// channels, then one for each of red, green and blue.
public struct ToneCurve: Equatable, Sendable {
    public enum Channel: Int, CaseIterable, Sendable, Identifiable {
        case master, red, green, blue
        public var id: Self { self }
        public var title: String { ["RGB", "Red", "Green", "Blue"][rawValue] }
    }

    /// Points (input, output), 0...1, sorted by input.
    public typealias Points = [SIMD2<Double>]
    public static let straight: Points = [SIMD2(0, 0), SIMD2(1, 1)]
    public static let samples = 256

    public var master = straight
    public var red = straight
    public var green = straight
    public var blue = straight

    public init() {}

    public subscript(channel: Channel) -> Points {
        get { [master, red, green, blue][channel.rawValue] }
        set {
            switch channel {
            case .master: master = newValue
            case .red: red = newValue
            case .green: green = newValue
            case .blue: blue = newValue
            }
        }
    }

    public static func isStraight(_ points: Points) -> Bool {
        points.allSatisfy { abs($0.x - $0.y) < 1e-9 }
    }

    public var isIdentity: Bool { Channel.allCases.allSatisfy { Self.isStraight(self[$0]) } }

    /// The curve through `points` at `x`: a monotone cubic (Fritsch–Carlson),
    /// so it never overshoots between points; flat past the end points.
    public static func evaluate(_ points: Points, at x: Double) -> Double {
        guard let first = points.first, let last = points.last else { return x }
        if points.count == 1 { return first.y }
        if x <= first.x { return first.y }
        if x >= last.x { return last.y }
        let n = points.count
        var slopes = [Double](repeating: 0, count: n - 1)
        for k in 0..<(n - 1) {
            let dx = points[k + 1].x - points[k].x
            slopes[k] = dx > 1e-12 ? (points[k + 1].y - points[k].y) / dx : 0
        }
        var tangents = [Double](repeating: 0, count: n)
        tangents[0] = slopes[0]
        tangents[n - 1] = slopes[n - 2]
        for k in 1..<(n - 1) {
            tangents[k] = slopes[k - 1] * slopes[k] <= 0 ? 0 : (slopes[k - 1] + slopes[k]) / 2
        }
        for k in 0..<(n - 1) where slopes[k] == 0 {
            tangents[k] = 0
            tangents[k + 1] = 0
        }
        for k in 0..<(n - 1) where slopes[k] != 0 {
            let a = tangents[k] / slopes[k], b = tangents[k + 1] / slopes[k]
            let s = a * a + b * b
            if s > 9 {
                let t = 3 / s.squareRoot()
                tangents[k] = t * a * slopes[k]
                tangents[k + 1] = t * b * slopes[k]
            }
        }
        var k = 0
        while k < n - 2 && x > points[k + 1].x { k += 1 }
        let p0 = points[k], p1 = points[k + 1]
        let h = p1.x - p0.x
        guard h > 1e-12 else { return p1.y }
        let t = (x - p0.x) / h, t2 = t * t, t3 = t2 * t
        let y = (2 * t3 - 3 * t2 + 1) * p0.y + (t3 - 2 * t2 + t) * h * tangents[k]
            + (-2 * t3 + 3 * t2) * p1.y + (t3 - t2) * h * tangents[k + 1]
        return min(max(y, 0), 1)
    }

    /// The four curves sampled at `samples` inputs each (master, red,
    /// green, blue), for the GPU.
    public func table() -> [Float] {
        Channel.allCases.flatMap { channel in
            let points = self[channel]
            return (0..<Self.samples).map { i in
                Float(Self.evaluate(points, at: Double(i) / Double(Self.samples - 1)))
            }
        }
    }

    /// Linear interpolation in one curve of `table`, as the GPU reads it.
    static func lookup(_ table: [Float], _ channel: Int, _ x: Double) -> Double {
        let f = min(max(x, 0), 1) * Double(samples - 1)
        let i = min(Int(f), samples - 2)
        let t = f - Double(i)
        let base = channel * samples
        return Double(table[base + i]) * (1 - t) + Double(table[base + i + 1]) * t
    }

    /// The CPU reference: linear Display P3 (0...1) in and out.
    public func apply(_ c: SIMD3<Double>, table: [Float]? = nil) -> SIMD3<Double> {
        guard !isIdentity else { return c }
        let t = table ?? self.table()
        var e = SIMD3(TransferFunction.encodeSRGB(Float(c.x)), TransferFunction.encodeSRGB(Float(c.y)),
                      TransferFunction.encodeSRGB(Float(c.z))).map(Double.init)
        e = SIMD3(Self.lookup(t, 0, e.x), Self.lookup(t, 0, e.y), Self.lookup(t, 0, e.z))
        e = SIMD3(Self.lookup(t, 1, e.x), Self.lookup(t, 2, e.y), Self.lookup(t, 3, e.z))
        return SIMD3(Double(TransferFunction.decodeSRGB(Float(e.x))), Double(TransferFunction.decodeSRGB(Float(e.y))),
                     Double(TransferFunction.decodeSRGB(Float(e.z))))
    }
}

private extension SIMD3 where Scalar == Float {
    func map(_ f: (Float) -> Double) -> SIMD3<Double> { SIMD3<Double>(f(x), f(y), f(z)) }
}
