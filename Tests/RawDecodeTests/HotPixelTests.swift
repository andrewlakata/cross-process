import Foundation
import Testing
@testable import RawDecode

/// Hot pixels are filled in; stars, edges and noise are not taken for them.
@Suite struct HotPixelTests {
    typealias Channel = RawSensorData.Channel
    static let bayer: [Channel] = [.red, .green, .green, .blue]
    static let xtrans: [Channel] = [
        "GBGGRG", "RGRBGB", "GBGGRG", "GRGGBG", "BGBRGR", "GRGGBG",
    ].joined().map { $0 == "R" ? .red : $0 == "G" ? .green : .blue }

    /// The same numbers every run.
    struct Steady: RandomNumberGenerator {
        var state: UInt64
        mutating func next() -> UInt64 {
            state &+= 0x9E37_79B9_7F4A_7C15
            var z = state
            z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
            z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
            return z ^ (z >> 31)
        }
    }

    /// A raw whose photosites hold `value(x, y, channel)` over the black level.
    static func raw(_ width: Int, _ height: Int, cfa: [Channel] = bayer, black: [Float]? = nil,
                    value: (Int, Int, Channel) -> Double) -> RawSensorData {
        let black = black ?? [Float](repeating: 1000, count: cfa.count)
        let n = cfa.count == 36 ? 6 : 2
        var sites = [UInt16](repeating: 0, count: width * height)
        for y in 0..<height { for x in 0..<width {
            let p = (y % n) * n + x % n
            sites[y * width + x] = UInt16(min(16383, max(0, Double(black[p]) + value(x, y, cfa[p]))))
        } }
        return RawSensorData(width: width, height: height, photosites: sites, cfa: cfa, blackLevels: black,
                             whiteLevel: 16383, cameraWhiteBalance: [2, 1, 1.5], xyzToCamera: nil,
                             metadata: RawMetadata())
    }

    static func level(_ c: Channel) -> Double { c == .red ? 300 : c == .green ? 900 : 500 }

    /// One in every position of the tile, in the middle and at the corners
    /// and edges: each goes back to its own colour's level, and nothing
    /// else changes.
    @Test(arguments: [bayer, xtrans]) func hotPixelsOfEveryColourAreFilled(cfa: [Channel]) {
        let w = 97, h = 83
        let clean = Self.raw(w, h, cfa: cfa) { _, _, c in Self.level(c) }
        var places = [(w / 2, 0), (0, h / 2), (w - 1, h / 2)]
        // X-Trans has too few of a red or blue one's own colour to judge by there.
        if cfa.count == 4 { places += [(0, 0), (w - 1, 0), (0, h - 1), (w - 1, h - 1), (1, 1)] }
        for k in 0..<36 { places.append((12 + (k % 6) * 13, 12 + (k / 6) * 11)) }
        #expect(Set(places.suffix(36).map { clean.patternIndex(x: $0.0, y: $0.1) }).count == cfa.count)
        for hotness in [UInt16(2600), 16383] {
            var hot = clean
            for (x, y) in places { hot.photosites[y * w + x] = hotness }
            #expect(hot.repairHotPixels() == places.count)
            #expect(hot.photosites == clean.photosites)
        }
    }

    /// The fill is the neighbours' median, and each colour position's own
    /// black level is what "well above" is measured from.
    @Test func fillsWithTheMedianOfItsOwnColour() {
        var raw = Self.raw(40, 40, black: [1000, 1200, 800, 1000]) { _, _, c in Self.level(c) }
        let x = 20, y = 20
        for (k, o) in [(-2, -2), (0, -2), (2, -2), (-2, 0), (2, 0), (-2, 2), (0, 2), (2, 2)].enumerated() {
            raw.photosites[(y + o.1) * 40 + x + o.0] = UInt16(1300 + k * 10)
        }
        raw.photosites[y * 40 + x] = 9000
        #expect(raw.repairHotPixels() == 1)
        #expect(raw.photosites[y * 40 + x] == 1335)
    }

    /// Spots of light as a sharp lens draws them, centred anywhere on the
    /// photosites: white, and as orange and as blue as stars and lamps get.
    @Test(arguments: [bayer, xtrans]) func starsAreLeftAlone(cfa: [Channel]) {
        for color in [[0.5, 1, 0.6], [0.9, 0.7, 0.2], [0.1, 0.4, 1]] {
            for sigma in [0.5, 0.65, 0.85] {
                var random = Steady(state: 3)
                let size = 400, step = 20
                let spots = (0..<(size / step) * (size / step)).map { k in
                    (x: Double(k % (size / step) * step + 9) + Double.random(in: 0...2, using: &random),
                     y: Double(k / (size / step) * step + 9) + Double.random(in: 0...2, using: &random),
                     peak: Double.random(in: 600...14000, using: &random))
                }
                var raw = Self.raw(size, size, cfa: cfa) { x, y, c in
                    let s = spots[(y / step) * (size / step) + x / step]
                    let d = (Double(x) - s.x) * (Double(x) - s.x) + (Double(y) - s.y) * (Double(y) - s.y)
                    return 60 + Double.random(in: -15...15, using: &random)
                        + s.peak * exp(-d / (2 * sigma * sigma)) * color[Int(c.rawValue)]
                }
                let before = raw.photosites
                #expect(raw.repairHotPixels() == 0, "colour \(color), sigma \(sigma)")
                #expect(raw.photosites == before)
            }
        }
    }

    /// Edges, corners, and lines and their ends, one photosite wide, with
    /// no more blur than the sharpest lens.
    @Test(arguments: [bayer, xtrans]) func detailIsLeftAlone(cfa: [Channel]) {
        let bright = 9000.0, dark = 200.0
        let scenes: [(String, (Int, Int) -> Bool)] = [
            ("edge", { x, _ in x > 30 }), ("slanted edge", { x, y in 3 * x > 2 * y + 20 }),
            ("corner", { x, y in x > 30 && y > 30 }), ("line", { x, _ in x == 31 }),
            ("diagonal", { x, y in x == y }), ("line end", { x, y in x == 31 && y > 30 }),
            ("2 × 2 spot", { x, y in (30...31).contains(x) && (30...31).contains(y) }),
        ]
        for (name, isBright) in scenes {
            let weights = [0.11, 0.78, 0.11]
            var raw = Self.raw(64, 64, cfa: cfa) { x, y, _ in
                var sum = 0.0
                for dy in -1...1 { for dx in -1...1 {
                    sum += weights[dy + 1] * weights[dx + 1] * (isBright(x + dx, y + dy) ? bright : dark)
                } }
                return sum
            }
            #expect(raw.repairHotPixels() == 0, "\(name)")
        }
    }

    /// In a noisy midtone, a sky at high ISO: those half as bright again as
    /// what's around them are plain to see, and nearly all go.
    @Test func hotPixelsInANoisySkyAreFound() {
        var random = Steady(state: 5)
        let size = 400
        var raw = Self.raw(size, size) { _, _, _ in
            4000 + ((0..<12).reduce(0.0) { sum, _ in sum + Double.random(in: 0...1, using: &random) } - 6) * 150
        }
        let places = (0..<100).map { ($0 % 10 * 37 + 20) + ($0 / 10 * 37 + 20) * size }
        for p in places { raw.photosites[p] = 7500 }
        raw.repairHotPixels()
        #expect(places.filter { raw.photosites[$0] < 6000 }.count >= 85)
    }

    /// Noise of a dark high-ISO frame: hardly ever taken for a hot pixel,
    /// while real ones in it are still found.
    @Test func noiseIsLeftAlone() {
        var random = Steady(state: 11)
        func noise() -> Double {   // near enough a bell curve, sigma 60
            ((0..<12).reduce(0.0) { sum, _ in sum + Double.random(in: 0...1, using: &random) } - 6) * 60
        }
        let size = 400
        var raw = Self.raw(size, size) { _, _, c in Self.level(c) / 3 + noise() }
        #expect(raw.repairHotPixels() <= size * size / 10_000)
        let places = (0..<100).map { ($0 % 10 * 37 + 20) + ($0 / 10 * 37 + 20) * size }
        for p in places { raw.photosites[p] = 8000 }
        #expect(raw.repairHotPixels() >= 95)
        #expect(places.filter { raw.photosites[$0] < 2000 }.count >= 95)
    }

    /// Two beside each other can't be told from detail; and a raw too small
    /// to have neighbours is left as it is.
    @Test func whatCantBeJudgedIsLeftAlone() {
        var raw = Self.raw(40, 40) { _, _, c in Self.level(c) }
        raw.photosites[20 * 40 + 20] = 9000
        raw.photosites[20 * 40 + 22] = 9000
        #expect(raw.repairHotPixels() == 0)
        for (w, h) in [(0, 0), (1, 1), (2, 2), (3, 9)] {
            var tiny = Self.raw(w, h) { x, _, _ in x == 0 ? 9000 : 0 }
            #expect(tiny.photosites.count == w * h)
            tiny.repairHotPixels()
        }
    }
}
