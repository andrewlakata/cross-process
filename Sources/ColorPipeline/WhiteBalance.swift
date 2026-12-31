import Foundation
import simd

/// White balance as the user sets it.
public enum WhiteBalanceSetting: Equatable, Sendable {
    case asShot
    /// Temperature of the light in the scene, and tint on Lightroom's scale
    /// (1 unit = 1/3000 Δuv). Positive tint describes greener light, so the
    /// picture gets more magenta; negative tint makes it greener.
    case custom(temperatureKelvin: Double, tint: Double)
    /// For a finished image (a JPEG), whose colors are already balanced:
    /// how far to move them, -100...100 each, 0 leaving them as they are.
    /// Positive temperature warms the picture and positive tint makes it
    /// more magenta, as with a raw's sliders. See `WhiteBalanceSolution.forImage`.
    case shift(temperature: Double, tint: Double)

    public static let daylight = custom(temperatureKelvin: 5500, tint: 10)
    public static let cloudy = custom(temperatureKelvin: 6500, tint: 10)
    public static let shade = custom(temperatureKelvin: 7500, tint: 10)
    public static let tungsten = custom(temperatureKelvin: 2850, tint: 0)
    public static let fluorescent = custom(temperatureKelvin: 3800, tint: 21)
    public static let flash = custom(temperatureKelvin: 5500, tint: 0)

    public static let presets: [(name: String, setting: WhiteBalanceSetting)] = [
        ("As shot", .asShot), ("Daylight", .daylight), ("Cloudy", .cloudy), ("Shade", .shade),
        ("Tungsten", .tungsten), ("Fluorescent", .fluorescent), ("Flash", .flash),
    ]

    public static let temperatureRange: ClosedRange<Double> = 2000...25000
    /// The range of a finished image's temperature and tint shifts.
    public static let shiftRange: ClosedRange<Double> = -100...100
    public static let tintRange: ClosedRange<Double> = -150...150
}

/// A CIE 1931 xy chromaticity.
public struct Chromaticity: Equatable, Sendable {
    public var x: Double
    public var y: Double

    public init(x: Double, y: Double) {
        self.x = x
        self.y = y
    }

    public static let d65 = Chromaticity(x: 0.312727, y: 0.329023)

    /// XYZ with luminance 1.
    public var xyz: SIMD3<Double> { SIMD3(x / y, 1, (1 - x - y) / y) }

    public init(xyz: SIMD3<Double>) {
        let sum = xyz.sum()
        self.init(x: xyz.x / sum, y: xyz.y / sum)
    }

    /// CIE 1960 UCS, where tint is measured.
    var uv: SIMD2<Double> {
        let d = -2 * x + 12 * y + 3
        return SIMD2(4 * x / d, 6 * y / d)
    }

    init(uv: SIMD2<Double>) {
        let d = 2 * uv.x - 8 * uv.y + 4
        self.init(x: 3 * uv.x / d, y: 2 * uv.y / d)
    }
}

/// The Planckian (black-body) locus, with Lightroom-style tint offsets:
/// positive tint moves the light toward green (above the locus).
public enum Planckian {
    static let tintScale = 3000.0
    static let kelvinLimits = 1667.0...25000.0

    /// Kang et al. (2002) cubic approximation of the locus, 1667 K to 25000 K.
    public static func chromaticity(kelvin: Double) -> Chromaticity {
        let t = min(max(kelvin, kelvinLimits.lowerBound), kelvinLimits.upperBound)
        let t1 = 1e3 / t, t2 = t1 * t1, t3 = t2 * t1
        let x = t <= 4000
            ? -0.2661239 * t3 - 0.2343589 * t2 + 0.8776956 * t1 + 0.179910
            : -3.0258469 * t3 + 2.1070379 * t2 + 0.2226347 * t1 + 0.240390
        let x2 = x * x, x3 = x2 * x
        let y: Double
        if t <= 2222 {
            y = -1.1063814 * x3 - 1.34811020 * x2 + 2.18555832 * x - 0.20219683
        } else if t <= 4000 {
            y = -0.9549476 * x3 - 1.37418593 * x2 + 2.09137015 * x - 0.16748867
        } else {
            y = 3.0817580 * x3 - 5.87338670 * x2 + 3.75112997 * x - 0.37001483
        }
        return Chromaticity(x: x, y: y)
    }

    /// Unit normal to the locus in uv, pointing toward green (higher v).
    static func normal(kelvin: Double) -> SIMD2<Double> {
        // Differentiate in mireds, where the locus is evenly spaced.
        let mired = 1e6 / kelvin
        let a = chromaticity(kelvin: 1e6 / (mired - 0.5)).uv
        let b = chromaticity(kelvin: 1e6 / (mired + 0.5)).uv
        let tangent = simd_normalize(b - a)
        var n = SIMD2(-tangent.y, tangent.x)
        if n.y < 0 { n = -n }
        return n
    }

    public static func chromaticity(kelvin: Double, tint: Double) -> Chromaticity {
        let base = chromaticity(kelvin: kelvin).uv
        return Chromaticity(uv: base + (tint / tintScale) * normal(kelvin: kelvin))
    }

    /// The temperature and tint whose locus point is nearest to `c`.
    public static func temperatureTint(of c: Chromaticity) -> (kelvin: Double, tint: Double) {
        let target = c.uv
        func distance(_ mired: Double) -> Double {
            simd_distance_squared(chromaticity(kelvin: 1e6 / mired).uv, target)
        }
        // Coarse scan in mireds, then golden-section refinement.
        let lo = 1e6 / kelvinLimits.upperBound, hi = 1e6 / kelvinLimits.lowerBound
        var best = lo
        var bestDistance = Double.infinity
        var m = lo
        while m <= hi {
            let d = distance(m)
            if d < bestDistance { bestDistance = d; best = m }
            m += 2
        }
        var a = max(lo, best - 2), b = min(hi, best + 2)
        let phi = (sqrt(5.0) - 1) / 2
        for _ in 0..<60 {
            let c1 = b - phi * (b - a), c2 = a + phi * (b - a)
            if distance(c1) < distance(c2) { b = c2 } else { a = c1 }
        }
        let kelvin = 1e6 / ((a + b) / 2)
        let offset = target - chromaticity(kelvin: kelvin).uv
        return (kelvin, simd_dot(offset, normal(kelvin: kelvin)) * tintScale)
    }
}

/// CAT16 chromatic adaptation (Li et al. 2017), full adaptation.
public enum CAT16 {
    static let m16 = simd_double3x3(rows: [
        SIMD3(0.401288, 0.650173, -0.051461),
        SIMD3(-0.250268, 1.204414, 0.045854),
        SIMD3(-0.002079, 0.048952, 0.953127),
    ])

    /// XYZ to XYZ: makes colors seen under `source` light look as they would under `destination`.
    public static func adaptation(from source: Chromaticity, to destination: Chromaticity) -> simd_double3x3 {
        let s = m16 * source.xyz, d = m16 * destination.xyz
        return m16.inverse * simd_double3x3(diagonal: d / s) * m16
    }
}

/// How the pipeline applies white balance to one photo.
///
/// The raw is scaled by camera multipliers that make the scene light neutral
/// (so clipped highlights stay white), then one matrix takes it to the
/// working space with CAT16 adaptation from the scene light to D65:
/// matrix = CAT16(scene → D65) · camera-to-Rec.2020 · diag(m_D65 / m_scene).
public struct WhiteBalanceSolution: Sendable {
    /// Camera RGB multipliers, smallest = 1, applied before demosaicing.
    public var multipliers: SIMD3<Double>
    /// White-balanced camera RGB to adapted linear Rec. 2020.
    public var cameraToWorking: simd_double3x3
    /// The scene light, if the camera has a color matrix.
    public var sceneWhite: Chromaticity?
    /// The camera's colour matrix, for the white balance picker.
    public var xyzToCamera: [Float]?

    public var temperatureTint: (kelvin: Double, tint: Double)? {
        sceneWhite.map(Planckian.temperatureTint(of:))
    }

    public init(xyzToCamera: [Float]?, asShotMultipliers: [Float], setting: WhiteBalanceSetting) {
        let asShot = ColorMath.normalizedWhiteBalance(asShotMultipliers)
        let asShotD = SIMD3<Double>(Double(asShot.x), Double(asShot.y), Double(asShot.z))
        self.xyzToCamera = xyzToCamera?.count == 9 ? xyzToCamera : nil
        guard let flat = xyzToCamera, flat.count == 9 else {
            // No calibration: as-shot multipliers only, no adaptation possible.
            multipliers = asShotD
            cameraToWorking = matrix_identity_double3x3
            sceneWhite = nil
            return
        }
        let xyzToCam = simd_double3x3(rows: [
            SIMD3(Double(flat[0]), Double(flat[1]), Double(flat[2])),
            SIMD3(Double(flat[3]), Double(flat[4]), Double(flat[5])),
            SIMD3(Double(flat[6]), Double(flat[7]), Double(flat[8])),
        ])

        // Scene light: from the user's temperature and tint, or from the
        // camera's as-shot multipliers (the camera's reading of a neutral).
        let scene: Chromaticity
        // A shift is for finished images; on a raw it means as shot.
        switch setting {
        case .asShot, .shift:
            scene = Chromaticity(xyz: xyzToCam.inverse * (1 / asShotD))
        case .custom(let kelvin, let tint):
            scene = Planckian.chromaticity(
                kelvin: min(max(kelvin, WhiteBalanceSetting.temperatureRange.lowerBound),
                            WhiteBalanceSetting.temperatureRange.upperBound),
                tint: min(max(tint, WhiteBalanceSetting.tintRange.lowerBound),
                          WhiteBalanceSetting.tintRange.upperBound))
        }

        func neutralizing(_ white: Chromaticity) -> SIMD3<Double> {
            let response = simd_max(xyzToCam * white.xyz, SIMD3(repeating: 1e-6))
            let m = 1 / response
            return m / m.min()
        }
        let mScene: SIMD3<Double>
        if case .custom = setting { mScene = neutralizing(scene) } else { mScene = asShotD }
        let mD65 = neutralizing(.d65)

        let toWorking = ColorMath.cameraToWorking(xyzToCamera: flat)
        let cat = ColorMath.rec2020ToXYZ.inverse
            * CAT16.adaptation(from: scene, to: .d65)
            * ColorMath.rec2020ToXYZ
        var matrix = cat * toWorking * simd_double3x3(diagonal: mD65 / mScene)
        // Scale so neutral (1, 1, 1) lands at luminance 1.
        let white = matrix * SIMD3<Double>(1, 1, 1)
        let luminance = simd_dot(ColorMath.rec2020ToXYZ.transpose.columns.1, white)
        if luminance > 0 { matrix = matrix * (1 / luminance) }

        multipliers = mScene
        cameraToWorking = matrix
        sceneWhite = scene
    }

    /// The white balance that makes a sampled camera RGB (from the picker,
    /// before any white balance) neutral, as temperature and tint.
    public static func setting(neutralCameraRGB rgb: SIMD3<Double>, xyzToCamera: [Float]) -> WhiteBalanceSetting? {
        guard xyzToCamera.count == 9, rgb.min() > 0 else { return nil }
        let f = xyzToCamera.map(Double.init)
        let xyzToCam = simd_double3x3(rows: [
            SIMD3(f[0], f[1], f[2]), SIMD3(f[3], f[4], f[5]), SIMD3(f[6], f[7], f[8]),
        ])
        let (kelvin, tint) = Planckian.temperatureTint(of: Chromaticity(xyz: xyzToCam.inverse * rgb))
        return .custom(temperatureKelvin: kelvin.rounded(), tint: tint.rounded())
    }
}

extension WhiteBalanceSolution {
    /// Mireds of light per unit of temperature shift: ±100 moves the light
    /// 75 mireds either way, about 4300 K to 12700 K from daylight.
    static let miredsPerShift = 0.75

    /// White balance for a finished image (a JPEG) in linear Rec. 2020: its
    /// colors are taken as already balanced to D65, and a shift adapts them
    /// as if the light had been that much bluer or yellower, greener or more
    /// magenta. No shift (or any other setting) leaves them as they are.
    public static func forImage(_ setting: WhiteBalanceSetting) -> WhiteBalanceSolution {
        var solution = WhiteBalanceSolution(xyzToCamera: nil, asShotMultipliers: [1, 1, 1], setting: .asShot)
        solution.sceneWhite = .d65
        guard case .shift(let temperature, let tint) = setting, temperature != 0 || tint != 0 else { return solution }
        // Move along the locus from D65's own temperature and tint, kept
        // relative so no shift is exactly D65.
        let (kelvin, baseTint) = Planckian.temperatureTint(of: .d65)
        let mired = 1e6 / kelvin - temperature * miredsPerShift
        let moved = Planckian.chromaticity(kelvin: 1e6 / mired, tint: baseTint + tint).uv
        let light = Chromaticity(uv: Chromaticity.d65.uv + moved - Planckian.chromaticity(kelvin: kelvin, tint: baseTint).uv)
        solution.sceneWhite = light
        solution.cameraToWorking = ColorMath.rec2020ToXYZ.inverse * CAT16.adaptation(from: light, to: .d65)
            * ColorMath.rec2020ToXYZ
        return solution
    }

    /// The shift that makes a finished image's colour (linear Rec. 2020)
    /// neutral: the inverse of `forImage`, clamped to the shift range.
    public static func shift(neutralizing rgb: SIMD3<Double>) -> WhiteBalanceSetting? {
        guard rgb.min() > 0 else { return nil }
        let light = Chromaticity(xyz: ColorMath.rec2020ToXYZ * rgb)
        let (kelvin, baseTint) = Planckian.temperatureTint(of: .d65)
        let moved = Chromaticity(uv: light.uv - Chromaticity.d65.uv + Planckian.chromaticity(kelvin: kelvin, tint: baseTint).uv)
        let (k, t) = Planckian.temperatureTint(of: moved)
        let range = WhiteBalanceSetting.shiftRange
        let temperature = ((1e6 / kelvin - 1e6 / k) / miredsPerShift).rounded()
        return .shift(temperature: min(max(temperature, range.lowerBound), range.upperBound),
                      tint: min(max((t - baseTint).rounded(), range.lowerBound), range.upperBound))
    }
}
