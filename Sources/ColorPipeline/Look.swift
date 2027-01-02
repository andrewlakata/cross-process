import Foundation
import simd

/// A creative look, loaded at run time from a converted preset folder
/// (preset.json, look-table.json, rgb-table.cube). Look files are never
/// bundled: converted commercial profiles stay on the user's own disk.
///
/// Stages, following where Lightroom applies a Look profile:
/// - `hsv`: a DNG-style hue/saturation/value table, applied to scene-linear
///   ProPhoto RGB before the display transform, with value measured against
///   display white.
/// - `toneCurve` (optional): a point curve on display-encoded ProPhoto
///   (gamma 1.8), before the RGB table.
/// - `rgb`: a 3D table on display-encoded ProPhoto (gamma 1.8), after the
///   display transform. Red changes fastest in `values`, blue slowest.
///
/// `amount` scales the whole look: 0 is off, 1 as designed, up to 2.
public struct Look: Equatable, Sendable {
    public struct HSVTable: Equatable, Sendable {
        public var hueDivisions: Int
        public var satDivisions: Int
        public var valDivisions: Int
        /// (hue shift in degrees, saturation scale, value scale), value
        /// outermost, then hue, then saturation.
        public var entries: [SIMD3<Float>]
        /// The DNG "sRGB" table encoding: value is looked up, and scaled, on
        /// sRGB-encoded values (0...1 of display white) rather than linear ones.
        public var srgbValues = false
    }

    public struct RGBTable: Equatable, Sendable {
        public var size: Int
        public var values: [SIMD3<Float>]

        /// The table with its top lifted so white comes out white. Many film
        /// tables stop short of it (a print's paper white: 245 of 255, say),
        /// which leaves everything above the upper midtones squeezed into a
        /// flat light grey. The lift fades in from `from` by each entry's
        /// lowest channel, so midtones and saturated colours are untouched
        /// and the table stays rising in every channel.
        public func reachingWhite(from start: Float = 0.7) -> RGBTable {
            let n = size, white = values[n * n * n - 1]
            let lift = SIMD3<Float>(repeating: 1) - white
            guard lift.max() > 1e-4 else { return self }
            var out = self
            for b in 0..<n { for g in 0..<n { for r in 0..<n {
                let lowest = Float(min(r, g, b)) / Float(n - 1)
                let u = min(max((lowest - start) / (1 - start), 0), 1)
                let i = (b * n + g) * n + r
                out.values[i] = simd_clamp(values[i] + lift * (u * u * (3 - 2 * u)), .zero, SIMD3(repeating: 1))
            }}}
            return out
        }
    }

    public var name: String
    /// The folder it was loaded from, if any.
    public var folder: URL?
    public var hsv: HSVTable?
    public var rgb: RGBTable?
    /// Control points in 0...1, applied only when `useToneCurve` is set.
    public var toneCurve: [SIMD2<Double>]?
    public var useToneCurve: Bool
    public var amountRange: ClosedRange<Double>
    /// A black and white look (Lightroom's ConvertToGrayscale): the result
    /// stays grey at any amount. At 1 the look's own grey passes unchanged;
    /// at other amounts, its blend with the colour photo is made grey by
    /// luminance.
    public var monochrome = false
    /// A camera profile (a .dcp file) instead of tables on the app's own
    /// rendering: it replaces that rendering, and has no amount.
    public var cameraProfile: CameraProfile?

    /// A look for a camera profile read from `url`.
    public init(profile: CameraProfile, url: URL) {
        self.init(name: profile.name, amountRange: 1...1)
        cameraProfile = profile
        folder = url
        monochrome = profile.isMonochrome
    }

    public init(name: String, hsv: HSVTable? = nil, rgb: RGBTable? = nil,
                toneCurve: [SIMD2<Double>]? = nil, useToneCurve: Bool = false,
                amountRange: ClosedRange<Double> = 0...2) {
        self.name = name
        self.hsv = hsv
        self.rgb = rgb
        self.toneCurve = toneCurve
        self.useToneCurve = useToneCurve
        self.amountRange = amountRange
    }

    public enum LoadError: Error, CustomStringConvertible {
        case missing(String)
        case malformed(String)
        public var description: String {
            switch self {
            case .missing(let f): "look file missing: \(f)"
            case .malformed(let m): "look file malformed: \(m)"
            }
        }
    }

    /// Loads a preset folder written by Tools/convert_profile.py.
    public static func load(folder: URL) throws -> Look {
        if let builtIn = builtIn(atPath: folder.path) { return builtIn }
        if folder.pathExtension.lowercased() == "dcp" {
            let file = URL(fileURLWithPath: folder.path)
            return Look(profile: try CameraProfile.load(file), url: file)
        }
        func json(_ name: String) throws -> [String: Any] {
            let url = folder.appendingPathComponent(name)
            guard let data = try? Data(contentsOf: url) else { throw LoadError.missing(name) }
            guard let obj = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
                throw LoadError.malformed(name)
            }
            return obj
        }
        let preset = try json("preset.json")
        let look = preset["look"] as? [String: Any] ?? [:]
        var result = Look(name: preset["name"] as? String ?? folder.lastPathComponent)
        result.folder = folder.standardizedFileURL

        if let hsvInfo = look["hsvTable"] as? [String: Any], let file = hsvInfo["file"] as? String {
            let t = try json(file)
            guard let hd = t["hueDivisions"] as? Int, let sd = t["satDivisions"] as? Int,
                  let vd = t["valDivisions"] as? Int, let entries = t["entries"] as? [[Double]],
                  entries.count == hd * sd * vd, entries.allSatisfy({ $0.count == 3 })
            else { throw LoadError.malformed(file) }
            let encoding = t["encoding"] as? String ?? "linear"
            guard encoding == "linear" || encoding == "sRGB" else {
                throw LoadError.malformed("\(file): unsupported value encoding \(encoding)")
            }
            result.hsv = HSVTable(hueDivisions: hd, satDivisions: sd, valDivisions: vd,
                                  entries: entries.map { SIMD3(Float($0[0]), Float($0[1]), Float($0[2])) },
                                  srgbValues: encoding == "sRGB")
        }

        if let rgbInfo = look["rgbTable"] as? [String: Any], let file = rgbInfo["file"] as? String {
            guard let data = try? Data(contentsOf: folder.appendingPathComponent(file)) else {
                throw LoadError.missing(file)
            }
            let (size, values) = parseCube(data)
            guard size >= 2, values.count == size * size * size else { throw LoadError.malformed(file) }
            result.rgb = RGBTable(size: size, values: values).reachingWhite()
        }

        if let curve = look["toneCurve"] as? [String: Any], let master = curve["master"] as? [[Double]],
           master.count >= 2 {
            result.toneCurve = master.map { SIMD2($0[0] / 255, $0[1] / 255) }
            // On by default, as Lightroom applies it. Measured against Lightroom's own
            // renders of a ColorChecker with the look applied, it brings this pipeline closer.
            result.useToneCurve = true
        }
        if let amount = look["amount"] as? [String: Any], let lo = amount["min"] as? Double, let hi = amount["max"] as? Double {
            result.amountRange = lo...hi
        }
        result.monochrome = look["monochrome"] as? Bool ?? false
        return result
    }

    /// A .cube file's size and its rows of three numbers, read straight
    /// from the bytes: a 32³ table is 32,768 lines, and a pack has many.
    static func parseCube(_ data: Data) -> (size: Int, values: [SIMD3<Float>]) {
        var size = 0
        var values: [SIMD3<Float>] = []
        data.withUnsafeBytes { (raw: UnsafeRawBufferPointer) in
            guard let base = raw.baseAddress?.assumingMemoryBound(to: CChar.self) else { return }
            // strtof needs a terminated string.
            let text = UnsafeMutablePointer<CChar>.allocate(capacity: raw.count + 1)
            defer { text.deallocate() }
            text.update(from: base, count: raw.count)
            text[raw.count] = 0
            var line = text
            let end = text + raw.count
            while line < end {
                var next = line
                while next < end, next.pointee != 10, next.pointee != 13 { next += 1 }
                let length = next - line
                if length >= 11, strncmp(line, "LUT_3D_SIZE", 11) == 0 {
                    size = Int(strtol(line + 11, nil, 10))
                } else if length > 0, line.pointee == 45 || line.pointee == 46 || (48...57).contains(line.pointee) {
                    // A row: three numbers and nothing else.
                    var p = line, out = SIMD3<Float>()
                    var ok = true
                    for k in 0..<3 {
                        var stop: UnsafeMutablePointer<CChar>?
                        let v = strtof(p, &stop)
                        guard let stop, stop != p, stop <= next else { ok = false; break }
                        out[k] = v
                        p = stop
                    }
                    while ok, p < next, p.pointee == 32 || p.pointee == 9 { p += 1 }
                    if ok, p == next { values.append(out) }
                    if values.count == 1 { values.reserveCapacity(max(size * size * size, 1)) }
                }
                line = next + 1
            }
        }
        return (size, values)
    }

    // MARK: - Color spaces

    public static let proPhotoToXYZD50 = simd_double3x3(rows: [
        SIMD3(0.7976749, 0.1351917, 0.0313534),
        SIMD3(0.2880402, 0.7118741, 0.0000857),
        SIMD3(0.0000000, 0.0000000, 0.8252100),
    ])
    static let d65ToD50: simd_double3x3 = {
        let bradford = simd_double3x3(rows: [
            SIMD3(0.8951, 0.2664, -0.1614), SIMD3(-0.7502, 1.7135, 0.0367), SIMD3(0.0389, -0.0685, 1.0296),
        ])
        let d65 = ColorMath.rec2020ToXYZ * SIMD3(1, 1, 1)
        let d50 = proPhotoToXYZD50 * SIMD3(1, 1, 1)
        return bradford.inverse * simd_double3x3(diagonal: (bradford * d50) / (bradford * d65)) * bradford
    }()
    public static let rec2020ToProPhoto = proPhotoToXYZD50.inverse * d65ToD50 * ColorMath.rec2020ToXYZ
    public static let proPhotoToRec2020 = rec2020ToProPhoto.inverse
    public static let displayP3ToProPhoto = proPhotoToXYZD50.inverse * d65ToD50 * ColorMath.displayP3ToXYZ
    public static let proPhotoToDisplayP3 = displayP3ToProPhoto.inverse
    static let proPhotoGamma = 1.8

    // MARK: - Tone curve

    /// The tone curve baked into a table of `curveSamples` entries over 0...1,
    /// through a natural cubic spline (as Lightroom's point curves are).
    public static let curveSamples = 1024

    public func bakedToneCurve() -> [Float]? {
        guard useToneCurve, let points = toneCurve, points.count >= 2 else { return nil }
        let x = points.map(\.x), y = points.map(\.y), n = points.count
        // Natural cubic spline second derivatives.
        var m = [Double](repeating: 0, count: n)
        if n > 2 {
            var a = [Double](repeating: 0, count: n), b = a, c = a, d = a
            for i in 1..<(n - 1) {
                a[i] = x[i] - x[i - 1]
                b[i] = 2 * (x[i + 1] - x[i - 1])
                c[i] = x[i + 1] - x[i]
                d[i] = 6 * ((y[i + 1] - y[i]) / (x[i + 1] - x[i]) - (y[i] - y[i - 1]) / (x[i] - x[i - 1]))
            }
            for i in 2..<(n - 1) {
                let w = a[i] / b[i - 1]
                b[i] -= w * c[i - 1]
                d[i] -= w * d[i - 1]
            }
            for i in stride(from: n - 2, through: 1, by: -1) {
                m[i] = (d[i] - c[i] * m[i + 1]) / b[i]
            }
        }
        return (0..<Self.curveSamples).map { k in
            let t = Double(k) / Double(Self.curveSamples - 1)
            guard t > x[0] else { return Float(y[0]) }
            guard t < x[n - 1] else { return Float(y[n - 1]) }
            var i = 0
            while x[i + 1] < t { i += 1 }
            let h = x[i + 1] - x[i], u = (x[i + 1] - t) / h, v = (t - x[i]) / h
            let value = u * y[i] + v * y[i + 1] + ((u * u * u - u) * m[i] + (v * v * v - v) * m[i + 1]) * h * h / 6
            return Float(min(max(value, 0), 1))
        }
    }

    // MARK: - CPU reference (the Metal kernel runs the same steps)

    /// DNG RGB to HSV: hue in 0..<6, value = largest channel.
    static func hsv(_ c: SIMD3<Double>) -> SIMD3<Double> {
        let v = c.max(), gap = v - c.min()
        guard gap > 0, v > 0 else { return SIMD3(0, 0, v) }
        var h: Double
        if c.x == v { h = (c.y - c.z) / gap; if h < 0 { h += 6 } }
        else if c.y == v { h = 2 + (c.z - c.x) / gap }
        else { h = 4 + (c.x - c.y) / gap }
        return SIMD3(h, gap / v, v)
    }

    static func rgb(_ hsv: SIMD3<Double>) -> SIMD3<Double> {
        var h = hsv.x.truncatingRemainder(dividingBy: 6)
        if h < 0 { h += 6 }
        let s = hsv.y, v = hsv.z
        let i = Int(h), f = h - Double(i)
        let p = v * (1 - s), q = v * (1 - s * f), t = v * (1 - s * (1 - f))
        switch i {
        case 0: return SIMD3(v, t, p)
        case 1: return SIMD3(q, v, p)
        case 2: return SIMD3(p, v, t)
        case 3: return SIMD3(p, q, v)
        case 4: return SIMD3(t, p, v)
        default: return SIMD3(v, p, q)
        }
    }

    /// Trilinear lookup in the HSV table; hue wraps around.
    static func lookup(_ t: HSVTable, hue: Double, sat: Double, val: Double) -> SIMD3<Double> {
        let hs = hue * Double(t.hueDivisions) / 6
        let ss = min(max(sat, 0), 1) * Double(t.satDivisions - 1)
        let vs = t.valDivisions > 1 ? min(max(val, 0), 1) * Double(t.valDivisions - 1) : 0
        let h0 = Int(hs) % t.hueDivisions, h1 = (h0 + 1) % t.hueDivisions, hf = hs - floor(hs)
        let s0 = min(Int(ss), max(t.satDivisions - 2, 0)), s1 = min(s0 + 1, t.satDivisions - 1), sf = ss - Double(s0)
        let v0 = min(Int(vs), max(t.valDivisions - 2, 0)), v1 = min(v0 + 1, t.valDivisions - 1), vf = vs - Double(v0)
        func e(_ v: Int, _ h: Int, _ s: Int) -> SIMD3<Double> {
            SIMD3<Double>(t.entries[(v * t.hueDivisions + h) * t.satDivisions + s])
        }
        func plane(_ v: Int) -> SIMD3<Double> {
            let a = e(v, h0, s0) * (1 - sf) + e(v, h0, s1) * sf
            let b = e(v, h1, s0) * (1 - sf) + e(v, h1, s1) * sf
            return a * (1 - hf) + b * hf
        }
        return plane(v0) * (1 - vf) + plane(v1) * vf
    }

    /// Scene stage: linear Rec. 2020 in, linear Rec. 2020 out.
    public func applyScene(_ rec2020: SIMD3<Double>, white: Double, amount: Double) -> SIMD3<Double> {
        guard let t = hsv, amount > 0 else { return rec2020 }
        let pp = simd_max(Self.rec2020ToProPhoto * rec2020, SIMD3(repeating: 0))
        var c = Self.hsv(pp)
        let v = c.z / white
        // sRGB encoding: looked up and scaled on the encoded value, up to
        // display white; above it, scaled as it stands.
        let encoded = t.srgbValues && v <= 1 ? Double(TransferFunction.encodeSRGB(Float(v))) : v
        let e = Self.lookup(t, hue: c.x, sat: c.y, val: encoded)
        let scale = pow(max(e.z, 0), amount)
        c.x += e.x * amount * 6 / 360
        c.y = min(c.y * pow(max(e.y, 0), amount), 1)
        if t.srgbValues && v <= 1 {
            c.z = Double(TransferFunction.decodeSRGB(Float(encoded * scale))) * white
        } else {
            c.z *= scale
        }
        return Self.proPhotoToRec2020 * Self.rgb(c)
    }

    /// Trilinear lookup in the RGB table, on 0...1 inputs.
    static func lookup(_ t: RGBTable, _ c: SIMD3<Double>) -> SIMD3<Double> {
        let n = t.size
        func axis(_ v: Double) -> (Int, Double) {
            let s = min(max(v, 0), 1) * Double(n - 1)
            let i = min(Int(s), n - 2)
            return (i, s - Double(i))
        }
        let (ri, rf) = axis(c.x), (gi, gf) = axis(c.y), (bi, bf) = axis(c.z)
        var out = SIMD3<Double>(repeating: 0)
        for db in 0...1 {
            for dg in 0...1 {
                for dr in 0...1 {
                    let w = (dr == 1 ? rf : 1 - rf) * (dg == 1 ? gf : 1 - gf) * (db == 1 ? bf : 1 - bf)
                    out += w * SIMD3<Double>(t.values[((bi + db) * n + gi + dg) * n + ri + dr])
                }
            }
        }
        return out
    }

    /// Display P3's luminance weights: a monochrome look's grey.
    public static let p3Luminance = SIMD3<Double>(0.2289746, 0.6917385, 0.0792869)

    /// Display stage: display-linear P3 (0...1) in and out.
    public func applyDisplay(_ p3: SIMD3<Double>, amount: Double) -> SIMD3<Double> {
        let styled = applyDisplayTables(p3, amount: amount)
        return monochrome ? SIMD3(repeating: simd_dot(styled, Self.p3Luminance)) : styled
    }

    private func applyDisplayTables(_ p3: SIMD3<Double>, amount: Double) -> SIMD3<Double> {
        let curve = bakedToneCurve()
        guard amount > 0, rgb != nil || curve != nil else { return p3 }
        let pp = simd_clamp(Self.displayP3ToProPhoto * p3, SIMD3(repeating: 0), SIMD3(repeating: 1))
        let encoded = SIMD3(pow(pp.x, 1 / Self.proPhotoGamma), pow(pp.y, 1 / Self.proPhotoGamma), pow(pp.z, 1 / Self.proPhotoGamma))
        var styled = encoded
        if let curve {
            func f(_ v: Double) -> Double {
                let s = v * Double(Self.curveSamples - 1), i = min(Int(s), Self.curveSamples - 2), w = s - Double(i)
                return Double(curve[i]) * (1 - w) + Double(curve[i + 1]) * w
            }
            styled = SIMD3(f(styled.x), f(styled.y), f(styled.z))
        }
        if let rgb { styled = Self.lookup(rgb, styled) }
        let mixed = simd_clamp(encoded + (styled - encoded) * amount, SIMD3(repeating: 0), SIMD3(repeating: 1))
        let linear = SIMD3(pow(mixed.x, Self.proPhotoGamma), pow(mixed.y, Self.proPhotoGamma), pow(mixed.z, Self.proPhotoGamma))
        return simd_clamp(Self.proPhotoToDisplayP3 * linear, SIMD3(repeating: 0), SIMD3(repeating: 1))
    }
}
