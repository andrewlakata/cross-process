import Foundation
import simd

/// A DNG camera profile (a .dcp file), such as the camera matching profiles
/// Lightroom installs for each camera ("Camera Standard", "Camera Vivid", …).
/// Read from where they are installed, never copied or shipped.
///
/// Rendered as the DNG specification and Adobe's reference code describe:
/// white-balanced camera RGB → forward matrix (XYZ D50) → linear ProPhoto →
/// hue/saturation map → exposure → look table → tone curve on all three
/// channels at once (the largest and smallest channels through the curve,
/// the middle one kept in proportion, so hue holds). A profile chosen for a
/// photo replaces the app's own base tone and colour rendering.
public struct CameraProfile: Equatable, Sendable {
    public var name: String
    /// The camera it was made for, as the DNG UniqueCameraModel.
    public var cameraModel: String
    /// Correlated colour temperatures of the two calibration lights.
    public var calibrationKelvin: SIMD2<Double>
    /// Camera (white-balanced) to XYZ D50, for each calibration light.
    public var forwardMatrices: [simd_double3x3]
    /// Hue/saturation maps on linear ProPhoto, for each calibration light.
    public var hueSatMaps: [Look.HSVTable]
    /// The look table, after exposure.
    public var lookTable: Look.HSVTable?
    /// Linear in, linear out, 0...1; nil is straight.
    public var toneCurve: [SIMD2<Double>]?
    /// Added to the camera's baseline exposure, in stops.
    public var baselineExposureOffset: Double

    public init(name: String, cameraModel: String = "", calibrationKelvin: SIMD2<Double> = SIMD2(2856, 6504),
                forwardMatrices: [simd_double3x3] = [], hueSatMaps: [Look.HSVTable] = [],
                lookTable: Look.HSVTable? = nil, toneCurve: [SIMD2<Double>]? = nil,
                baselineExposureOffset: Double = 0) {
        self.name = name
        self.cameraModel = cameraModel
        self.calibrationKelvin = calibrationKelvin
        self.forwardMatrices = forwardMatrices
        self.hueSatMaps = hueSatMaps
        self.lookTable = lookTable
        self.toneCurve = toneCurve
        self.baselineExposureOffset = baselineExposureOffset
    }

    /// Black and white profiles (Camera Monochrome and its filters).
    public var isMonochrome: Bool { name.localizedCaseInsensitiveContains("monochrome") }

    // MARK: Reading

    public enum ReadError: Error, CustomStringConvertible {
        case notAProfile(String)
        case malformed(String)
        public var description: String {
            switch self {
            case .notAProfile(let s): "not a DNG camera profile: \(s)"
            case .malformed(let s): "malformed camera profile: \(s)"
            }
        }
    }

    public static func load(_ url: URL) throws -> CameraProfile {
        try CameraProfile(data: Data(contentsOf: URL(fileURLWithPath: url.path)))
    }

    public init(data: Data) throws {
        let bytes = [UInt8](data)
        guard bytes.count >= 8 else { throw ReadError.notAProfile("too short") }
        let little: Bool
        switch (bytes[0], bytes[1], bytes[2], bytes[3]) {
        case (0x49, 0x49, 0x52, 0x43), (0x49, 0x49, 0x2A, 0x00): little = true   // IIRC, II*
        case (0x4D, 0x4D, 0x43, 0x52), (0x4D, 0x4D, 0x00, 0x2A): little = false  // MMCR, MM*
        default: throw ReadError.notAProfile("unknown header")
        }
        func u16(_ o: Int) throws -> UInt32 {
            guard o >= 0, o + 2 <= bytes.count else { throw ReadError.malformed("short read") }
            let a = UInt32(bytes[o]), b = UInt32(bytes[o + 1])
            return little ? a | b << 8 : a << 8 | b
        }
        func u32(_ o: Int) throws -> UInt32 {
            guard o >= 0, o + 4 <= bytes.count else { throw ReadError.malformed("short read") }
            let v = (0..<4).map { UInt32(bytes[o + $0]) }
            return little ? v[0] | v[1] << 8 | v[2] << 16 | v[3] << 24 : v[0] << 24 | v[1] << 16 | v[2] << 8 | v[3]
        }
        struct Entry { var type: UInt32; var count: Int; var offset: Int }
        var tags: [UInt32: Entry] = [:]
        let ifd = Int(try u32(4))
        let n = Int(try u16(ifd))
        let sizes: [UInt32: Int] = [1: 1, 2: 1, 3: 2, 4: 4, 5: 8, 7: 1, 8: 2, 9: 4, 10: 8, 11: 4, 12: 8]
        for i in 0..<n {
            let e = ifd + 2 + 12 * i
            let tag = try u16(e), type = try u16(e + 2), count = Int(try u32(e + 4))
            let size = (sizes[type] ?? 1) * count
            tags[tag] = Entry(type: type, count: count, offset: size > 4 ? Int(try u32(e + 8)) : e + 8)
        }
        func numbers(_ tag: UInt32) throws -> [Double]? {
            guard let e = tags[tag] else { return nil }
            return try (0..<e.count).map { i -> Double in
                switch e.type {
                case 3: return Double(try u16(e.offset + 2 * i))
                case 4: return Double(try u32(e.offset + 4 * i))
                case 9: return Double(Int32(bitPattern: try u32(e.offset + 4 * i)))
                case 5, 10:
                    let a = try u32(e.offset + 8 * i), b = try u32(e.offset + 8 * i + 4)
                    let num = e.type == 10 ? Double(Int32(bitPattern: a)) : Double(a)
                    let den = e.type == 10 ? Double(Int32(bitPattern: b)) : Double(b)
                    return den == 0 ? 0 : num / den
                case 11: return Double(Float(bitPattern: try u32(e.offset + 4 * i)))
                case 12:
                    let a = UInt64(try u32(e.offset + 8 * i)), b = UInt64(try u32(e.offset + 8 * i + 4))
                    return Double(bitPattern: little ? a | b << 32 : a << 32 | b)
                default: throw ReadError.malformed("tag \(tag) has type \(e.type)")
                }
            }
        }
        func text(_ tag: UInt32) -> String? {
            guard let e = tags[tag], e.offset + e.count <= bytes.count else { return nil }
            let raw = bytes[e.offset..<(e.offset + e.count)].prefix { $0 != 0 }
            return String(decoding: raw, as: UTF8.self)
        }
        func matrix(_ tag: UInt32) throws -> simd_double3x3? {
            guard let v = try numbers(tag), v.count == 9 else { return nil }
            return simd_double3x3(rows: [SIMD3(v[0], v[1], v[2]), SIMD3(v[3], v[4], v[5]), SIMD3(v[6], v[7], v[8])])
        }
        func table(dims dimsTag: UInt32, data dataTag: UInt32, encoding encodingTag: UInt32) throws -> Look.HSVTable? {
            guard let d = try numbers(dimsTag), d.count == 3, let v = try numbers(dataTag) else { return nil }
            let h = Int(d[0]), s = Int(d[1]), val = max(Int(d[2]), 1)
            guard h >= 1, s >= 2, v.count == h * s * val * 3 else {
                throw ReadError.malformed("table \(dataTag) has \(v.count) values for \(h)×\(s)×\(val)")
            }
            let entries = stride(from: 0, to: v.count, by: 3).map { SIMD3(Float(v[$0]), Float(v[$0 + 1]), Float(v[$0 + 2])) }
            var t = Look.HSVTable(hueDivisions: h, satDivisions: s, valDivisions: val, entries: entries)
            t.srgbValues = try numbers(encodingTag)?.first == 1
            return t
        }

        guard tags[50936] != nil || tags[50964] != nil || tags[50982] != nil else {
            throw ReadError.notAProfile("no profile tags")
        }
        name = text(50936) ?? "Camera Profile"
        cameraModel = text(50708) ?? ""
        let lights = [try numbers(50778)?.first, try numbers(50779)?.first].map { Self.kelvin(illuminant: Int($0 ?? 0)) }
        calibrationKelvin = SIMD2(lights[0] ?? 2856, lights[1] ?? lights[0] ?? 6504)
        forwardMatrices = [try matrix(50964), try matrix(50965)].compactMap { $0 }
        let dims: UInt32 = 50937, encoding: UInt32 = 51107
        hueSatMaps = [try table(dims: dims, data: 50938, encoding: encoding),
                      try table(dims: dims, data: 50939, encoding: encoding)].compactMap { $0 }
        lookTable = try table(dims: 50981, data: 50982, encoding: 51108)
        if let c = try numbers(50940), c.count >= 4, c.count % 2 == 0 {
            toneCurve = stride(from: 0, to: c.count, by: 2).map { SIMD2(c[$0], c[$0 + 1]) }
        }
        baselineExposureOffset = try numbers(51109)?.first ?? 0
    }

    /// EXIF LightSource codes, as colour temperatures.
    static func kelvin(illuminant: Int) -> Double? {
        switch illuminant {
        case 17, 3: 2856          // standard light A, tungsten
        case 24: 3200             // ISO studio tungsten
        case 15: 3450             // white fluorescent
        case 14, 2: 4150          // cool white fluorescent, fluorescent
        case 18: 4874             // standard light B
        case 13: 5000             // day white fluorescent
        case 23: 5003             // D50
        case 1, 4, 9, 20: 5503    // daylight, flash, fine weather, D55
        case 12: 6430             // daylight fluorescent
        case 10, 21: 6504         // cloudy, D65
        case 19: 6774             // standard light C
        case 11, 22: 7504         // shade, D75
        default: nil
        }
    }

    // MARK: Rendering

    /// Weight of the first calibration light for a scene light, linear in
    /// inverse temperature as the DNG specification has it.
    public func firstLightWeight(kelvin: Double) -> Double {
        let (a, b) = (calibrationKelvin.x, calibrationKelvin.y)
        guard abs(a - b) > 1 else { return 1 }
        let w = (1 / kelvin - 1 / b) / (1 / a - 1 / b)
        return min(max(w, 0), 1)
    }

    /// White-balanced camera RGB to linear ProPhoto, for a scene light; nil
    /// without forward matrices.
    public func cameraToProPhoto(kelvin: Double) -> simd_double3x3? {
        guard let first = forwardMatrices.first else { return nil }
        let w = firstLightWeight(kelvin: kelvin)
        let fm = forwardMatrices.count > 1 ? first * w + forwardMatrices[1] * (1 - w) : first
        return Look.proPhotoToXYZD50.inverse * fm
    }

    /// The tone curve sampled for the GPU: `count` outputs on a square-root
    /// input axis (input = (i / (count − 1))²), which keeps the shadows fine.
    public func toneSamples(count: Int = 1024) -> [Float] {
        (0..<count).map { i in
            let t = Double(i) / Double(count - 1)
            return Float(tone(t * t))
        }
    }

    /// The tone curve at a linear value, 0...1.
    public func tone(_ x: Double) -> Double {
        guard let c = toneCurve, c.count >= 2 else { return x }
        let v = min(max(x, 0), 1)
        var lo = 0, hi = c.count - 1
        if v <= c[lo].x { return c[lo].y }
        if v >= c[hi].x { return c[hi].y }
        while hi - lo > 1 {
            let mid = (lo + hi) / 2
            if c[mid].x <= v { lo = mid } else { hi = mid }
        }
        let span = c[hi].x - c[lo].x
        let f = span > 0 ? (v - c[lo].x) / span : 0
        return c[lo].y + (c[hi].y - c[lo].y) * f
    }

    /// Adobe's RGB tone: the curve on the largest and smallest channels, the
    /// middle one in the same proportion between them, so hue holds.
    static func rgbTone(_ c: SIMD3<Double>, _ curve: (Double) -> Double) -> SIMD3<Double> {
        let hi = c.max(), lo = c.min()
        let hi2 = curve(hi), lo2 = curve(lo)
        guard hi - lo > 1e-12 else { return SIMD3(repeating: hi2) }
        return SIMD3(repeating: lo2) + (c - SIMD3(repeating: lo)) / (hi - lo) * (hi2 - lo2)
    }

    /// A hue/saturation/value table applied to linear ProPhoto (DNG rules).
    static func applyTable(_ t: Look.HSVTable, _ rgb: SIMD3<Double>) -> SIMD3<Double> {
        let c = Look.hsv(simd_max(rgb, .zero))
        let encoded = t.srgbValues && c.z <= 1
        let key = encoded ? Double(TransferFunction.encodeSRGB(Float(c.z))) : c.z
        let e = Look.lookup(t, hue: c.x, sat: c.y, val: key)
        let hue = c.x + e.x * 6 / 360
        let sat = min(c.y * max(e.y, 0), 1)
        let value = encoded ? Double(TransferFunction.decodeSRGB(Float(key * max(e.z, 0)))) : c.z * max(e.z, 0)
        return Look.rgb(SIMD3(hue, sat, value))
    }

    /// The CPU reference: linear ProPhoto (camera RGB through the forward
    /// matrix) at the photo's exposure, to linear Display P3.
    public func render(proPhoto: SIMD3<Double>, kelvin: Double, exposureGain: Double) -> SIMD3<Double> {
        var x = simd_max(proPhoto, .zero)
        if let first = hueSatMaps.first {
            let w = firstLightWeight(kelvin: kelvin)
            if hueSatMaps.count > 1, w < 1 {
                // The two maps' entries blended, as DNG does.
                var blend = first
                blend.entries = zip(first.entries, hueSatMaps[1].entries).map { $0 * Float(w) + $1 * Float(1 - w) }
                x = Self.applyTable(blend, x)
            } else {
                x = Self.applyTable(first, x)
            }
        }
        x = simd_min(simd_max(x * exposureGain, .zero), SIMD3(repeating: 1))
        if let lookTable { x = simd_min(simd_max(Self.applyTable(lookTable, x), .zero), SIMD3(repeating: 1)) }
        x = Self.rgbTone(x, tone)
        return simd_clamp(Look.proPhotoToDisplayP3 * x, .zero, SIMD3(repeating: 1))
    }
}
