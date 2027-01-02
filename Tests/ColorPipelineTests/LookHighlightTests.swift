@testable import ColorPipeline
import Foundation
import simd
import Testing

/// Highlights through a look: white reaches white, and the top stops keep
/// some separation instead of flattening into light grey (snow, clouds).
@Suite struct LookHighlightTests {
    /// A typical raw's display transform: recovery room about a stop over
    /// the sensor's clip, at the default baseline exposure.
    let display = DisplayTransform(contrast: Double(ColorMath.toneContrast(0)), white: 0.18 * exp2(4.71))

    /// A grey this many stops over middle grey through the look, as 8-bit sRGB.
    func level(_ look: Look, stops: Double) -> Double {
        let p3 = display.apply(SIMD3(repeating: 0.18 * exp2(stops)))
        return Double(TransferFunction.encodeSRGB(Float(look.applyDisplay(p3, amount: 1).y))) * 255
    }

    @Test(arguments: Look.builtIns.map(\.name))
    func builtInLooksReachWhiteAndKeepHighlightSteps(name: String) {
        let look = Look.builtIns.first { $0.name == name }!
        #expect(level(look, stops: 6) > 254.5, "\(name) reaches white")
        // Half a stop apart from +2.5 to +4 stays at least two levels apart;
        // the old curves had Standard at under one, and Color Film never
        // passed 251.
        for s in stride(from: 2.5, through: 3.5, by: 0.5) {
            #expect(level(look, stops: s + 0.5) - level(look, stops: s) >= 2, "\(name) at +\(s)")
        }
    }

    /// A film table that stops short of white (paper white at about 245)
    /// is lifted to reach it at load, leaving the midtones and saturated
    /// colours as they were and every channel still rising.
    @Test func aTableThatStopsShortOfWhiteIsLiftedNearWhiteOnly() {
        let n = 9
        var values: [SIMD3<Float>] = []
        for b in 0..<n { for g in 0..<n { for r in 0..<n {
            values.append(SIMD3(Float(r), Float(g), Float(b)) / Float(n - 1) * 0.94)
        }}}
        let table = Look.RGBTable(size: n, values: values).reachingWhite()
        #expect(table.values.last == SIMD3(repeating: 1))
        let middle = ((4 * n) + 4) * n + 4
        #expect(table.values[middle] == values[middle], "midtones untouched")
        let red = n - 1
        #expect(table.values[red] == values[red], "a saturated colour is untouched")
        for i in 0..<(n - 1) {
            let a = table.values[(i * n + i) * n + i], b = table.values[((i + 1) * n + i + 1) * n + i + 1]
            #expect(b.x > a.x, "the grey axis keeps rising")
        }
    }
}
