import Foundation

/// A lens's corrections, ready for the pipeline: functions of the distance
/// from the image's centre, in half-diagonals of the image (1 at a corner).
/// The develop step maps each output point to the raw: out from the centre
/// by `geometry(r)` (distortion, and the zoom that fills the frame), then
/// red and blue further by their own factors (lateral chromatic
/// aberration), and divides out the falloff at the point it read.
public struct LensCorrection: Equatable, Sendable {
    /// Source radius over output radius: a0 + a1 r + a2 r² + a3 r³ + a4 r⁴.
    /// [1, 0, 0, 0, 0] for none.
    public var geometry: [Double] = [1, 0, 0, 0, 0]
    /// Red's and blue's radius over green's: v + c r + b r², at the green radius.
    public var red = SIMD3<Double>(1, 0, 0)
    public var blue = SIMD3<Double>(1, 0, 0)
    /// The falloff 1 + k1 r² + k2 r⁴ + k3 r⁶ at the source radius; the
    /// correction divides by it, raised to `vignetteAmount` (0...1).
    public var vignette = SIMD3<Double>(0, 0, 0)
    public var vignetteAmount: Double = 0

    public init() {}

    public var correctsGeometry: Bool { geometry != [1, 0, 0, 0, 0] || red != SIMD3(1, 0, 0) || blue != SIMD3(1, 0, 0) }
    public var correctsVignetting: Bool { vignetteAmount > 0 && vignette != .zero }
    public var isIdentity: Bool { !correctsGeometry && !correctsVignetting }

    public func ratio(_ r: Double) -> Double {
        geometry[0] + r * (geometry[1] + r * (geometry[2] + r * (geometry[3] + r * geometry[4])))
    }

    public func falloff(_ r: Double) -> Double {
        let r2 = r * r
        return 1 + r2 * (vignette.x + r2 * (vignette.y + r2 * vignette.z))
    }

    /// The zoom that keeps a distortion-corrected image inside the raw:
    /// the largest source-over-output ratio along the output's edges, for
    /// an image `aspect` (long over short) wide. Every output pixel then
    /// reads from inside the raw, as the camera's own corrected JPEG does.
    public static func fill(_ ratio: (Double) -> Double, aspect: Double) -> Double {
        let halfDiag = (aspect * aspect + 1).squareRoot()
        var worst = 0.0
        for i in 0...64 {
            let t = Double(i) / 64
            // Along the long edge (y = ±1, x from 0 to aspect) and the short one (x = ±aspect).
            for (x, y) in [(t * aspect, 1.0), (aspect, t)] {
                let r = (x * x + y * y).squareRoot() / halfDiag
                worst = max(worst, ratio(r))
            }
        }
        return worst > 0 ? worst : 1
    }
}

/// Which corrections to apply, as the edit panel sets them.
public struct LensCorrectionOptions: Equatable, Sendable, Codable {
    /// Distortion and lateral chromatic aberration.
    public var profile = false
    public var vignette = false
    /// 0...100.
    public var vignetteAmount: Double = Self.defaultVignetteAmount

    public static let amountRange: ClosedRange<Double> = 0...100
    /// Half: taking all of a lens's vignetting out tends to look too strong.
    public static let defaultVignetteAmount = 50.0

    public init(profile: Bool = false, vignette: Bool = false, vignetteAmount: Double = defaultVignetteAmount) {
        self.profile = profile
        self.vignette = vignette
        self.vignetteAmount = vignetteAmount
    }

    public var isOn: Bool { profile || (vignette && vignetteAmount > 0) }
}
