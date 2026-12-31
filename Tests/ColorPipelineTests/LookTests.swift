import Foundation
import RawDecode
import simd
import Testing
@testable import ColorPipeline

/// Synthetic looks only: converted commercial profiles never go in the repo.
enum SyntheticLook {
    static func identityHSV(_ hd: Int = 6, _ sd: Int = 4, _ vd: Int = 3) -> Look.HSVTable {
        Look.HSVTable(hueDivisions: hd, satDivisions: sd, valDivisions: vd,
                      entries: Array(repeating: SIMD3(0, 1, 1), count: hd * sd * vd))
    }
    static func identityRGB(_ n: Int = 9) -> Look.RGBTable {
        var v: [SIMD3<Float>] = []
        for b in 0..<n { for g in 0..<n { for r in 0..<n {
            v.append(SIMD3(Float(r), Float(g), Float(b)) / Float(n - 1))
        }}}
        return Look.RGBTable(size: n, values: v)
    }
    /// Smoothly varying shifts, so interpolation and wrap-around both matter.
    static func styledHSV() -> Look.HSVTable {
        let hd = 12, sd = 6, vd = 5
        var e: [SIMD3<Float>] = []
        for v in 0..<vd { for h in 0..<hd { for s in 0..<sd {
            let hue = Double(h) / Double(hd) * 2 * .pi, sat = Double(s) / Double(sd - 1), val = Double(v) / Double(vd - 1)
            e.append(SIMD3(Float(12 * sin(hue) * sat), Float(1 + 0.25 * cos(hue) * sat), Float(1 - 0.1 * val * sat)))
        }}}
        return Look.HSVTable(hueDivisions: hd, satDivisions: sd, valDivisions: vd, entries: e)
    }
    /// A warm, slightly crossed table.
    static func styledRGB(_ n: Int = 17) -> Look.RGBTable {
        var v: [SIMD3<Float>] = []
        for b in 0..<n { for g in 0..<n { for r in 0..<n {
            let c = SIMD3(Double(r), Double(g), Double(b)) / Double(n - 1)
            let o = SIMD3(pow(c.x, 0.9) * 0.95 + 0.05 * c.y, c.y * 0.97 + 0.03 * c.x, pow(c.z, 1.1) * 0.92 + 0.04 * c.y)
            v.append(SIMD3<Float>(simd_clamp(o, .zero, .one)))
        }}}
        return Look.RGBTable(size: n, values: v)
    }
    /// A black and white table, as the converted B&W profiles have: every
    /// colour to one grey, through a red-leaning filter, with a slight S.
    static func greyRGB(_ n: Int = 17) -> Look.RGBTable {
        var v: [SIMD3<Float>] = []
        for b in 0..<n { for g in 0..<n { for r in 0..<n {
            let c = SIMD3(Double(r), Double(g), Double(b)) / Double(n - 1)
            let y = 0.55 * c.x + 0.35 * c.y + 0.10 * c.z
            v.append(SIMD3(repeating: Float(y * y * (3 - 2 * y) * 0.3 + y * 0.7)))
        }}}
        return Look.RGBTable(size: n, values: v)
    }
    /// The styled table on sRGB-encoded values.
    static func srgbHSV() -> Look.HSVTable {
        var t = styledHSV()
        t.srgbValues = true
        return t
    }
    static let curve: [SIMD2<Double>] = [SIMD2(0, 0), SIMD2(0.1, 0.07), SIMD2(0.5, 0.5), SIMD2(0.9, 0.93), SIMD2(1, 1)]
}

@Suite struct LookMathTests {
    @Test func hsvRoundTrips() {
        for c in [SIMD3(0.8, 0.2, 0.1), SIMD3(0.1, 0.7, 0.3), SIMD3(0.2, 0.3, 0.9), SIMD3(0.5, 0.5, 0.5), SIMD3(0.9, 0.1, 0.6)] {
            let back = Look.rgb(Look.hsv(c))
            #expect(simd_reduce_max(abs(back - c)) < 1e-12, "\(c) → \(back)")
        }
    }

    @Test func hueWrapsAround() {
        let t = SyntheticLook.styledHSV()
        let below = Look.lookup(t, hue: 6 - 1e-9, sat: 0.6, val: 0.4)
        let above = Look.lookup(t, hue: 0, sat: 0.6, val: 0.4)
        #expect(simd_reduce_max(abs(below - above)) < 1e-6)
    }

    @Test func rgbTableIsExactOnGridPointsAndLinearBetween() {
        let t = SyntheticLook.styledRGB()
        let n = t.size
        let c = SIMD3<Double>(3, 7, 12) / Double(n - 1)
        #expect(simd_reduce_max(abs(Look.lookup(t, c) - SIMD3<Double>(t.values[(12 * n + 7) * n + 3]))) < 1e-6)
        let id = SyntheticLook.identityRGB()
        let x = SIMD3(0.123, 0.456, 0.789)
        #expect(simd_reduce_max(abs(Look.lookup(id, x) - x)) < 1e-6)
    }

    @Test func cubeRowsParseLikeSwiftDoes() {
        let rows = ["0.000000 0.000000 0.000000", "1 0.5 -0.25", "0.123457 0.987654 0.5", "1e-3 2E-2 .5",
                    "0.25\t0.5   0.75", "1.000000 1.000000 1.000000", "0.1 0.2 0.3", "0.4 0.5 0.6"]
        let text = "TITLE \"t\"\r\n# comment\r\nLUT_3D_SIZE 2\r\nDOMAIN_MIN 0 0 0\r\nDOMAIN_MAX 1 1 1\r\n"
            + rows.joined(separator: "\r\n") + "\r\n0.1 0.2\r\n0.1 0.2 0.3 0.4\r\n"
        let (size, values) = Look.parseCube(Data(text.utf8))
        #expect(size == 2)
        let want = rows.map { row in
            let p = row.split(whereSeparator: { $0 == " " || $0 == "\t" }).map { Float($0)! }
            return SIMD3(p[0], p[1], p[2])
        }
        #expect(values == want, "rows with two or four numbers are not rows")
    }

    @Test func toneCurvePassesThroughItsPoints() throws {
        let look = Look(name: "t", toneCurve: SyntheticLook.curve, useToneCurve: true)
        let baked = try #require(look.bakedToneCurve())
        for p in SyntheticLook.curve {
            let i = Int((p.x * Double(Look.curveSamples - 1)).rounded())
            #expect(abs(Double(baked[i]) - p.y) < 2e-3, "\(p)")
        }
        #expect(zip(baked, baked.dropFirst()).allSatisfy { $0 <= $1 + 1e-6 }, "monotonic for this curve")
        #expect(Look(name: "t", toneCurve: SyntheticLook.curve, useToneCurve: false).bakedToneCurve() == nil)
    }

    /// DNG's sRGB table encoding: the value axis is indexed, and its scale
    /// applied, on sRGB-encoded value.
    @Test func srgbTableScalesEncodedValue() {
        // Value scale 1 at black, 1.5 at white, whatever the hue and saturation.
        var e: [SIMD3<Float>] = []
        for v in 0..<2 { for _ in 0..<(2 * 2) { e.append(SIMD3(0, 1, v == 0 ? 1 : 1.5)) } }
        var t = Look.HSVTable(hueDivisions: 2, satDivisions: 2, valDivisions: 2, entries: e)
        let grey = SIMD3<Double>(repeating: 0.2), white = 1.0
        let linear = Look(name: "l", hsv: t).applyScene(grey, white: white, amount: 1)
        #expect(abs(linear.x - 0.2 * 1.1) < 1e-6, "linear: scale at 0.2 is 1.1")
        t.srgbValues = true
        let encoded = Look(name: "s", hsv: t).applyScene(grey, white: white, amount: 1)
        let key = Double(TransferFunction.encodeSRGB(0.2))
        let want = Double(TransferFunction.decodeSRGB(Float(key * (1 + 0.5 * key))))
        #expect(abs(encoded.x - want) < 1e-5, "\(encoded.x) vs \(want)")
        #expect(abs(encoded.x - encoded.y) < 1e-9 && abs(encoded.y - encoded.z) < 1e-9, "grey stays grey")
    }

    @Test func loadsAConvertedPresetFolder() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("look-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let preset: [String: Any] = ["name": "Test look", "look": [
            "hsvTable": ["file": "look-table.json"], "rgbTable": ["file": "rgb-table.cube"],
            "toneCurve": ["master": [[0, 0], [128, 140], [255, 255]]], "amount": ["min": 0.0, "max": 2.0]]]
        try JSONSerialization.data(withJSONObject: preset).write(to: dir.appendingPathComponent("preset.json"))
        let table: [String: Any] = ["hueDivisions": 2, "satDivisions": 2, "valDivisions": 1, "encoding": "linear",
                                    "entries": [[0, 1, 1], [5, 1.1, 1], [0, 1, 1], [-5, 0.9, 1]]]
        try JSONSerialization.data(withJSONObject: table).write(to: dir.appendingPathComponent("look-table.json"))
        var cube = "TITLE \"t\"\nLUT_3D_SIZE 2\n"
        for b in 0..<2 { for g in 0..<2 { for r in 0..<2 { cube += "\(r) \(g) \(b)\n" } } }
        try cube.write(to: dir.appendingPathComponent("rgb-table.cube"), atomically: true, encoding: .utf8)

        let look = try Look.load(folder: dir)
        #expect(look.name == "Test look")
        #expect(look.hsv?.entries.count == 4 && look.hsv?.entries[1] == SIMD3(5, 1.1, 1))
        #expect(look.rgb?.size == 2 && look.rgb?.values[1] == SIMD3(1, 0, 0), "red changes fastest")
        #expect(look.toneCurve?.count == 3 && look.useToneCurve)

        // A black and white profile's: sRGB-encoded values, monochrome.
        var bw = preset
        bw["look"] = (preset["look"] as! [String: Any]).merging(["monochrome": true]) { $1 }
        try JSONSerialization.data(withJSONObject: bw).write(to: dir.appendingPathComponent("preset.json"))
        var srgbTable = table
        srgbTable["encoding"] = "sRGB"
        try JSONSerialization.data(withJSONObject: srgbTable).write(to: dir.appendingPathComponent("look-table.json"))
        let monochrome = try Look.load(folder: dir)
        #expect(monochrome.monochrome && monochrome.hsv?.srgbValues == true)
        #expect(!look.monochrome && look.hsv?.srgbValues == false)
        srgbTable["encoding"] = "gamma 2.2"
        try JSONSerialization.data(withJSONObject: srgbTable).write(to: dir.appendingPathComponent("look-table.json"))
        #expect(throws: Look.LoadError.self) { try Look.load(folder: dir) }

        try "LUT_3D_SIZE 3\n0 0 0\n".write(to: dir.appendingPathComponent("rgb-table.cube"), atomically: true, encoding: .utf8)
        #expect(throws: Look.LoadError.self) { try Look.load(folder: dir) }
    }
}

@Suite(.serialized) struct LookPipelineTests {
    let pipeline: ColorPipeline
    init() throws { pipeline = try ColorPipeline() }

    func flatField(_ c: SIMD3<Float>) -> RawSensorData {
        let black: Float = 512, white: Float = 16383, w = 16, h = 16
        var sites = [UInt16](repeating: 0, count: w * h)
        for y in 0..<h { for x in 0..<w {
            let v = (y & 1, x & 1) == (0, 0) ? c.x : ((y & 1, x & 1) == (1, 1) ? c.z : c.y)
            sites[y * w + x] = UInt16((black + v * (white - black)).rounded())
        }}
        return RawSensorData(width: w, height: h, photosites: sites, cfa: [.red, .green, .green, .blue],
                             blackLevels: [black, black, black, black], whiteLevel: white,
                             cameraWhiteBalance: [1, 1, 1], xyzToCamera: nil, metadata: RawMetadata())
    }

    func centre(_ image: RenderedImage) -> SIMD3<Float> {
        let i = ((image.height / 2) * image.width + image.width / 2) * 3
        return SIMD3(Float(image.pixels[i]), Float(image.pixels[i + 1]), Float(image.pixels[i + 2])) / 65535
    }

    func expected(_ working: SIMD3<Double>, _ settings: DevelopSettings) -> SIMD3<Float> {
        let gain = Double(ColorMath.gain(exposureEV: settings.totalExposureEV))
        let ceiling = ColorPipeline.highlightCeiling(multipliers: SIMD3(1, 1, 1), recoverHighlights: true)
        let display = DisplayTransform(contrast: Double(ColorMath.toneContrast(settings.contrast)),
                                       white: ColorPipeline.displayWhite(gain: gain, ceiling: ceiling),
                                       tones: settings.tones)
        let amount = Double(settings.lookAmount)
        var w = working * gain
        if let look = settings.look { w = look.applyScene(w, white: display.white, amount: amount) }
        var d = display.apply(w)
        if let look = settings.look { d = look.applyDisplay(d, amount: amount) }
        return SIMD3(TransferFunction.encodeSRGB(Float(d.x)), TransferFunction.encodeSRGB(Float(d.y)), TransferFunction.encodeSRGB(Float(d.z)))
    }

    static let colors: [SIMD3<Float>] = [SIMD3(0.30, 0.12, 0.05), SIMD3(0.05, 0.10, 0.30), SIMD3(0.10, 0.22, 0.06), SIMD3(0.18, 0.18, 0.18), SIMD3(0.6, 0.5, 0.1)]

    @Test func identityLookChangesNothing() throws {
        let look = Look(name: "identity", hsv: SyntheticLook.identityHSV(), rgb: SyntheticLook.identityRGB())
        for c in Self.colors {
            let plain = centre(try pipeline.render(flatField(c)))
            let styled = centre(try pipeline.render(flatField(c), settings: DevelopSettings(look: look)))
            #expect(simd_reduce_max(abs(plain - styled)) < 3e-4, "\(c): \(plain) vs \(styled)")
        }
    }

    @Test func zeroAmountIsOff() throws {
        let look = Look(name: "styled", hsv: SyntheticLook.styledHSV(), rgb: SyntheticLook.styledRGB())
        let raw = flatField(Self.colors[0])
        let plain = try pipeline.render(raw).pixels
        #expect(try pipeline.render(raw, settings: DevelopSettings(look: look, lookAmount: 0)).pixels == plain)
    }

    @Test(arguments: [Float(0.5), 1, 1.6])
    func gpuMatchesTheCPU(amount: Float) throws {
        let look = Look(name: "styled", hsv: SyntheticLook.styledHSV(), rgb: SyntheticLook.styledRGB(),
                        toneCurve: SyntheticLook.curve, useToneCurve: true)
        let settings = DevelopSettings(exposureEV: 0.4, contrast: 15, look: look, lookAmount: amount)
        for c in Self.colors {
            let got = centre(try pipeline.render(flatField(c), settings: settings))
            let want = expected(SIMD3<Double>(c), settings)
            #expect(simd_reduce_max(abs(got - want)) < 1e-3, "\(c) amount \(amount): \(got) vs \(want)")
        }
    }

    /// A black and white look: GPU and CPU agree, and the photo is grey at
    /// every amount, including none.
    @Test(arguments: [Float(0), 0.5, 1, 1.6])
    func monochromeLookIsGreyAtAnyAmount(amount: Float) throws {
        var look = Look(name: "bw", hsv: SyntheticLook.srgbHSV(), rgb: SyntheticLook.greyRGB(),
                        toneCurve: SyntheticLook.curve, useToneCurve: true)
        look.monochrome = true
        let settings = DevelopSettings(exposureEV: 0.4, contrast: 15, look: look, lookAmount: amount)
        for c in Self.colors {
            let got = centre(try pipeline.render(flatField(c), settings: settings))
            let want = expected(SIMD3<Double>(c), settings)
            #expect(simd_reduce_max(abs(got - want)) < 1e-3, "\(c) amount \(amount): \(got) vs \(want)")
            #expect(got.max() - got.min() < 1e-3, "\(c) amount \(amount) is grey: \(got)")
        }
    }

    /// At 1 the look's own grey is kept: the filter decides how bright each
    /// colour comes out, not luminance.
    @Test func monochromeLookKeepsItsFilter() throws {
        var look = Look(name: "bw", rgb: SyntheticLook.greyRGB())
        look.monochrome = true
        let red = centre(try pipeline.render(flatField(Self.colors[0]), settings: DevelopSettings(look: look)))
        let blue = centre(try pipeline.render(flatField(Self.colors[1]), settings: DevelopSettings(look: look)))
        var plain = look
        plain.rgb = nil
        let redPlain = centre(try pipeline.render(flatField(Self.colors[0]), settings: DevelopSettings(look: plain)))
        let bluePlain = centre(try pipeline.render(flatField(Self.colors[1]), settings: DevelopSettings(look: plain)))
        #expect(red.x - blue.x > redPlain.x - bluePlain.x + 0.02, "the red filter lightens red against blue")
    }

    /// Black and white without a look: the photo's luminance, GPU as CPU.
    @Test func blackAndWhiteIsLuminance() throws {
        var settings = DevelopSettings(exposureEV: 0.4, contrast: 15)
        settings.blackAndWhite = true
        for c in Self.colors {
            let got = centre(try pipeline.render(flatField(c), settings: settings))
            var colour = settings
            colour.blackAndWhite = false
            let want = expected(SIMD3<Double>(c), colour)
            let linear = SIMD3<Double>(Double(TransferFunction.decodeSRGB(want.x)),
                                       Double(TransferFunction.decodeSRGB(want.y)),
                                       Double(TransferFunction.decodeSRGB(want.z)))
            let grey = TransferFunction.encodeSRGB(Float(simd_dot(linear, Look.p3Luminance)))
            #expect(got.max() - got.min() < 1e-3, "\(c) is grey: \(got)")
            #expect(abs(got.x - grey) < 1e-3, "\(c): \(got.x) vs \(grey)")
        }
    }

    /// In black and white, Selective Color's luminance acts as a colour
    /// filter: lightening reds lightens the red patch's grey, not the blue one's.
    @Test func selectiveColorFiltersBlackAndWhite() throws {
        var plain = DevelopSettings()
        plain.blackAndWhite = true
        var filtered = plain
        filtered.colorMixer.luminance[0] = 100
        let red = flatField(Self.colors[0]), blue = flatField(Self.colors[1])
        let redPlain = centre(try pipeline.render(red, settings: plain))
        let redFiltered = centre(try pipeline.render(red, settings: filtered))
        let bluePlain = centre(try pipeline.render(blue, settings: plain))
        let blueFiltered = centre(try pipeline.render(blue, settings: filtered))
        #expect(redFiltered.max() - redFiltered.min() < 1e-3, "still grey")
        #expect(redFiltered.x > redPlain.x + 0.02, "red lighter: \(redPlain.x) → \(redFiltered.x)")
        #expect(abs(blueFiltered.x - bluePlain.x) < 0.01, "blue barely moves")
    }

    @Test func styledLookActuallyChangesColor() throws {
        let look = Look(name: "styled", hsv: SyntheticLook.styledHSV(), rgb: SyntheticLook.styledRGB())
        let raw = flatField(Self.colors[1])
        let plain = centre(try pipeline.render(raw))
        let styled = centre(try pipeline.render(raw, settings: DevelopSettings(look: look)))
        #expect(simd_reduce_max(abs(plain - styled)) > 0.01)
    }
}

/// Converted looks stay out of the repo; point CROSS_PROCESS_LOOK_FOLDER at
/// a folder of them (one converted preset folder each).
private let lookFolder = ProcessInfo.processInfo.environment["CROSS_PROCESS_LOOK_FOLDER"].map { URL(fileURLWithPath: $0) }

extension LookPipelineTests {
    /// Every look in a converted pack loads and behaves: the GPU agrees
    /// with the CPU reference, black stays dark, a bright highlight stays
    /// near white, and nothing comes out of range. Prints each look's grey
    /// tint, for comparing looks without a reference render.
    @Test(.enabled(if: lookFolder != nil, "set CROSS_PROCESS_LOOK_FOLDER to a folder of converted looks"))
    func everyConvertedLookLoadsAndBehaves() throws {
        let root = try #require(lookFolder)
        let folders = try FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: nil)
            .filter { FileManager.default.fileExists(atPath: $0.appendingPathComponent("preset.json").path) }
            .sorted { $0.lastPathComponent < $1.lastPathComponent }
        #expect(!folders.isEmpty)
        let clock = ContinuousClock(), started = clock.now
        let loaded = try folders.map { try Look.load(folder: $0) }
        print("loaded \(loaded.count) looks in \(clock.now - started)")
        let black = SIMD3<Float>(0.0004, 0.0004, 0.0004), grey = SIMD3<Float>(0.18, 0.18, 0.18)
        let bright = SIMD3<Float>(0.9, 0.9, 0.9)
        for folder in folders {
            let look = try Look.load(folder: folder)
            let name = folder.lastPathComponent
            #expect(look.hsv != nil || look.rgb != nil, "\(name): no tables")
            #expect(look.amountRange.upperBound >= 1, "\(name): amount range \(look.amountRange)")
            let settings = DevelopSettings(look: look)
            for c in Self.colors + [black, grey, bright] {
                let got = centre(try pipeline.render(flatField(c), settings: settings))
                let want = expected(SIMD3<Double>(c), settings)
                #expect(simd_reduce_max(abs(got - want)) < 2e-3, "\(name) \(c): GPU \(got) vs CPU \(want)")
                #expect(got.x.isFinite && got.y.isFinite && got.z.isFinite && simd_reduce_min(got) >= 0
                        && simd_reduce_max(got) <= 1, "\(name) \(c): \(got)")
            }
            let dark = centre(try pipeline.render(flatField(black), settings: settings))
            let light = centre(try pipeline.render(flatField(bright), settings: settings))
            #expect(simd_reduce_max(dark) < 0.1, "\(name): black lifts to \(dark)")
            #expect(simd_reduce_min(light) > 0.75, "\(name): a bright highlight drops to \(light)")
            let g = centre(try pipeline.render(flatField(grey), settings: settings))
            print(String(format: "look %@: grey %.3f %.3f %.3f, black %.3f, highlight %.3f",
                         name, g.x, g.y, g.z, simd_reduce_max(dark), simd_reduce_min(light)))
        }
    }
}
