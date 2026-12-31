import Foundation
import simd

/// Film grain, after darktable's grain module (src/iop/grain.c, GPL 3 or
/// later, like this project).
///
/// The noise is three octaves of 3D simplex noise, whose frequencies and
/// weights darktable fitted to the power spectrum of real grain scans; the
/// third dimension only separates the octaves. It is measured in shorter
/// sides of the photo, so the grain has the same structure at every preview
/// size and in an export. It moves lightness (CIE L*) through a film paper's
/// response: an S-curve that is steepest in the midtones, so grain fades
/// toward black and white, more so with a higher midtones bias. Colour is
/// scaled with lightness, so grain never shifts hue.
///
/// It is applied to the display-referred image, after the look, as the last
/// step, so it sits on top of the photo as grain does on a print. The GPU
/// version is in Shaders.swift; this is its reference.
public struct Grain: Sendable, Equatable {
    /// Size, as the ISO of a film with grain that coarse (darktable's
    /// "coarseness"): 20...6400.
    public static let sizeRange: ClosedRange<Double> = 20...6400
    public static let defaultSize: Float = 1600
    public static let defaultMidtonesBias: Float = 100
    /// darktable's lightness strength scale: amount 100 moves the paper's
    /// exposure by 0.15 per unit of noise.
    static let strengthScale = 0.15

    /// Noise × amplitude is the change in paper exposure.
    public let amplitude: Double
    /// The finest structure, in shorter sides: the noise is sampled at
    /// (position × frequency / size).
    public let size: Double
    /// Shapes the paper's response: 2 is nearly straight (even grain), 0.0002
    /// fades it to nothing at black and white.
    public let paperDelta: Double
    /// One full-resolution pixel, in shorter sides.
    public let fullPixel: Double
    /// Texture coordinates (0...1) to shorter sides.
    public let space: SIMD2<Double>
    /// The photo's own place in the noise.
    public let offset: SIMD2<Double>

    /// nil when the settings have no grain.
    public init?(_ settings: DevelopSettings, fullWidth: Int, fullHeight: Int) {
        guard settings.grainAmount > 0, fullWidth > 0, fullHeight > 0 else { return nil }
        let short = Double(min(fullWidth, fullHeight))
        amplitude = Double(min(settings.grainAmount, 100)) / 100 * Self.strengthScale
        let iso = min(max(Double(settings.grainSize), Self.sizeRange.lowerBound), Self.sizeRange.upperBound)
        size = Self.size(iso: iso)
        let bias = min(max(Double(settings.grainMidtonesBias), 0), 100)
        paperDelta = 2 * pow(1e-4, bias / 100)
        fullPixel = 1 / short
        space = SIMD2(Double(fullWidth) / short, Double(fullHeight) / short)
        offset = Self.offset(seed: settings.grainSeed)
    }

    /// darktable's mapping from its coarseness to the noise scale.
    static func size(iso: Double) -> Double {
        (1 + 8 * (iso / 213.2) / 100) / 800
    }

    /// A different patch of the noise for each seed, so a series of photos
    /// does not share one grain pattern. The noise repeats every 256 units.
    static func offset(seed: UInt32) -> SIMD2<Double> {
        var h = seed &* 0x9E37_79B9
        h ^= h >> 16
        let x = Double(h & 0xFFFF) / 65536 * 256
        h = h &* 0x85EB_CA6B
        h ^= h >> 13
        let y = Double(h & 0xFFFF) / 65536 * 256
        return SIMD2(x, y)
    }

    /// A stable seed from a photo's file name (FNV-1a), so its grain is the
    /// same in the preview, the thumbnail and every export.
    public static func seed(forName name: String) -> UInt32 {
        var h: UInt32 = 0x811C_9DC5
        for byte in name.utf8 {
            h ^= UInt32(byte)
            h = h &* 0x0100_0193
        }
        return h
    }

    // MARK: Noise

    static let frequencies: [Double] = [0.4910, 0.9441, 1.7280]
    static let weights: [Double] = [0.2340, 0.7850, 1.2150]

    /// The three octaves at a point in shorter sides.
    func octaves(_ at: SIMD2<Double>) -> Double {
        var n = 0.0
        for k in 0..<3 {
            let p = at * (Self.frequencies[k] / size) + offset
            n += Self.weights[k] * Self.simplex(SIMD3(p.x, p.y, Double(k)))
        }
        return n
    }

    /// The noise over one output pixel: `uv` its center in texture
    /// coordinates, `footprint` its size in shorter sides. Larger than a
    /// full-size pixel, it averages samples on a Fibonacci lattice across the
    /// pixel: about one per full-size pixel it covers, up to 21 (darktable
    /// always takes 21, which is slow for a live preview).
    public func noise(uv: SIMD2<Double>, footprint: Double) -> Double {
        let at = uv * space
        let r = footprint / fullPixel
        guard r > 1.01 else { return octaves(at) }
        let count = min(max(Int((r * r).rounded(.up)), 2), 21)
        var n = 0.0
        for l in 0..<count {
            let s = Double(l) + 0.5
            let o = SIMD2(s / Double(count), (s * 1.6180340).truncatingRemainder(dividingBy: 1)) - 0.5
            n += octaves(at + o * footprint)
        }
        return n / Double(count)
    }

    // MARK: Applying it

    static func paper(_ exposure: Double, delta: Double) -> Double {
        (1 + 2 * delta) / (1 + exp(4 * (0.5 - exposure) / (1 + 2 * delta))) - delta
    }

    static func paperInverse(_ density: Double, delta: Double) -> Double {
        -log((1 + 2 * delta) / (density + delta) - 1) * (1 + 2 * delta) / 4 + 0.5
    }

    /// Display P3 luminance weights.
    static let luminance = SIMD3<Double>(0.2289746, 0.6917385, 0.0792869)

    /// Linear Display P3 in 0...1, with `noise` added through the paper.
    public func apply(_ d: SIMD3<Double>, noise: Double) -> SIMD3<Double> {
        let y = max(simd_dot(Self.luminance, d), 0)
        let l = (y > 0.008856 ? 116 * cbrt(y) - 16 : 903.3 * y) / 100
        let x = min(max(noise * amplitude, -0.5), 0.5)
        let moved = Self.paper(Self.paperInverse(min(max(l, 0), 1), delta: paperDelta) + x, delta: paperDelta)
        let l2 = min(max(moved, 0), 1) * 100
        let y2 = l2 > 8 ? pow((l2 + 16) / 116, 3) : l2 / 903.3
        let out = y > 1e-4 ? d * (y2 / y) : d + (y2 - y)
        return simd_clamp(out, .zero, .one)
    }

    // MARK: Simplex noise

    /// Ken Perlin's permutation.
    static let perm: [Int] = [
        151, 160, 137, 91, 90, 15, 131, 13, 201, 95, 96, 53, 194, 233, 7, 225, 140, 36, 103, 30, 69, 142, 8, 99, 37,
        240, 21, 10, 23, 190, 6, 148, 247, 120, 234, 75, 0, 26, 197, 62, 94, 252, 219, 203, 117, 35, 11, 32, 57,
        177, 33, 88, 237, 149, 56, 87, 174, 20, 125, 136, 171, 168, 68, 175, 74, 165, 71, 134, 139, 48, 27, 166, 77,
        146, 158, 231, 83, 111, 229, 122, 60, 211, 133, 230, 220, 105, 92, 41, 55, 46, 245, 40, 244, 102, 143, 54,
        65, 25, 63, 161, 1, 216, 80, 73, 209, 76, 132, 187, 208, 89, 18, 169, 200, 196, 135, 130, 116, 188, 159, 86,
        164, 100, 109, 198, 173, 186, 3, 64, 52, 217, 226, 250, 124, 123, 5, 202, 38, 147, 118, 126, 255, 82, 85, 212,
        207, 206, 59, 227, 47, 16, 58, 17, 182, 189, 28, 42, 223, 183, 170, 213, 119, 248, 152, 2, 44, 154, 163, 70,
        221, 153, 101, 155, 167, 43, 172, 9, 129, 22, 39, 253, 19, 98, 108, 110, 79, 113, 224, 232, 178, 185, 112,
        104, 218, 246, 97, 228, 251, 34, 242, 193, 238, 210, 144, 12, 191, 179, 162, 241, 81, 51, 145, 235, 249, 14,
        239, 107, 49, 192, 214, 31, 181, 199, 106, 157, 184, 84, 204, 176, 115, 121, 50, 45, 127, 4, 150, 254, 138,
        236, 205, 93, 222, 114, 67, 29, 24, 72, 243, 141, 128, 195, 78, 66, 215, 61, 156, 180,
    ]
    static let gradients: [SIMD3<Double>] = [
        SIMD3(1, 1, 0), SIMD3(-1, 1, 0), SIMD3(1, -1, 0), SIMD3(-1, -1, 0), SIMD3(1, 0, 1), SIMD3(-1, 0, 1),
        SIMD3(1, 0, -1), SIMD3(-1, 0, -1), SIMD3(0, 1, 1), SIMD3(0, -1, 1), SIMD3(0, 1, -1), SIMD3(0, -1, -1),
    ]

    static func p(_ i: Int) -> Int { perm[i & 255] }

    /// Stefan Gustavson's 3D simplex noise, about -1...1.
    static func simplex(_ v: SIMD3<Double>) -> Double {
        let f3 = 1.0 / 3, g3 = 1.0 / 6
        let s = (v.x + v.y + v.z) * f3
        let c = (v + s).rounded(.down)
        let t = (c.x + c.y + c.z) * g3
        let x0 = v - (c - t)
        let i1: SIMD3<Double>, i2: SIMD3<Double>
        if x0.x >= x0.y {
            if x0.y >= x0.z { (i1, i2) = (SIMD3(1, 0, 0), SIMD3(1, 1, 0)) }
            else if x0.x >= x0.z { (i1, i2) = (SIMD3(1, 0, 0), SIMD3(1, 0, 1)) }
            else { (i1, i2) = (SIMD3(0, 0, 1), SIMD3(1, 0, 1)) }
        } else {
            if x0.y < x0.z { (i1, i2) = (SIMD3(0, 0, 1), SIMD3(0, 1, 1)) }
            else if x0.x < x0.z { (i1, i2) = (SIMD3(0, 1, 0), SIMD3(0, 1, 1)) }
            else { (i1, i2) = (SIMD3(0, 1, 0), SIMD3(1, 1, 0)) }
        }
        let x1 = x0 - i1 + g3, x2 = x0 - i2 + 2 * g3, x3 = x0 - 1 + 3 * g3
        let ii = Int(c.x) & 255, jj = Int(c.y) & 255, kk = Int(c.z) & 255
        func g(_ o: SIMD3<Double>) -> Int {
            p(ii + Int(o.x) + p(jj + Int(o.y) + p(kk + Int(o.z)))) % 12
        }
        var n = 0.0
        for (corner, x) in [(SIMD3<Double>.zero, x0), (i1, x1), (i2, x2), (SIMD3<Double>.one, x3)] {
            var t = 0.6 - simd_dot(x, x)
            if t > 0 {
                t *= t
                n += t * t * simd_dot(gradients[g(corner)], x)
            }
        }
        return 32 * n
    }
}
