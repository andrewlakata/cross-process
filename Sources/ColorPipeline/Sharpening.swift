import simd

/// Sharpening: an unsharp mask on luminance. Each pixel is compared with the
/// Gaussian-weighted mean of its neighbours `radius` pixels away, and the
/// difference, in stops, is added back `amount` times over. All three
/// channels move by the same factor, so edges sharpen without colour
/// fringes; the comparison eases off in deep shadow, where it would mostly
/// sharpen noise. Small enough to read straight from the scene image as
/// each pixel is developed: no blurred copy to keep.
public struct Sharpening: Equatable, Sendable {
    /// 0 (off) ... 150, as Lightroom's Amount.
    public var amount: Double
    /// The mask's radius in the photo's own (full-size) pixels, 0.5...3.
    public var radius: Double

    public static let amountRange = 0.0...150.0
    public static let radiusRange = 0.5...3.0
    public static let defaultRadius = 1.0
    /// Stops added per stop of difference at Amount 100.
    static let strength = 1.5
    /// The largest change it makes to any pixel, in stops.
    static let limit = 1.0
    /// Working-space luminance below which detail counts for less (about
    /// four stops under middle grey).
    static let shadowFloor = 0.01

    public init(amount: Double = 0, radius: Double = Sharpening.defaultRadius) {
        self.amount = amount
        self.radius = radius
    }

    public var isOn: Bool { amount > 0 }

    /// Strength per stop of difference on a scene image binned by `factor`,
    /// and the radius in its pixels. A radius under half a pixel of a
    /// binned preview can't be drawn: it stays at half a pixel and fades,
    /// as the detail it sharpens is lost in the binning too.
    func scaled(factor: Int) -> (strength: Double, radius: Double) {
        let r = radius / Double(max(factor, 1))
        let fade = min(1, r / 0.5)
        return (amount / 100 * Self.strength * fade * fade, max(r, 0.5))
    }

    /// The same mask on the CPU, for tests: log luminance with the shadow
    /// floor, of `centre` and its eight neighbours (four at `radius`, four
    /// diagonal).
    static func change(centre: Double, axis: [Double], diagonal: [Double], strength: Double, floor: Double) -> Double {
        func l(_ y: Double) -> Double { log2(max(y, 0) + floor) }
        let wa = exp(-0.5), wd = exp(-1.0)
        let blur = (l(centre) + wa * axis.map(l).reduce(0, +) + wd * diagonal.map(l).reduce(0, +)) / (1 + 4 * wa + 4 * wd)
        return min(max(strength * (l(centre) - blur), -limit), limit)
    }
}
