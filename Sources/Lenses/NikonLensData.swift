import Foundation

/// The lens corrections a Nikon camera records in each NEF: the NEFInfo
/// block (tag 0xc7d5 in a raw's sub-IFD), written by Z cameras and recent
/// DSLRs (the D780 among them). Nikon doesn't publish its layout; it was
/// worked out by the ExifTool and pixls.us communities.
///
/// Distortion (record 0x0005) is checked here against the cameras' own
/// corrected JPEGs: on Z lenses from 26 mm to 98 mm it lands within 1 to 2
/// pixels of the camera, against 18 to 85 pixels uncorrected. As a mapping
/// from an output point to the raw: raw radius = radius × (1 + c3 r² +
/// c2 r³ + c1 r⁴), r on half the image diagonal, times a scale to fill the
/// frame. The vignetting record (0x0006) is read but not used: what its
/// numbers mean isn't settled.
public struct NikonLensData: Equatable, Sendable {
    /// x⁴, x³ and x² coefficients, as stored.
    public var distortion: (c1: Double, c2: Double, c3: Double)
    /// Record 0x0006's values at 0x14, 0x24, 0x34 and 0x44, as stored.
    public var vignetting: [Double]

    public static func == (a: Self, b: Self) -> Bool {
        a.distortion == b.distortion && a.vignetting == b.vignetting
    }

    /// The source radius over the output radius at `r` (half-diagonals), before any scale.
    public func ratio(_ r: Double) -> Double {
        1 + distortion.c3 * r * r + distortion.c2 * r * r * r + distortion.c1 * r * r * r * r
    }

    /// From a NEF on disk; nil when it has no such block (older cameras,
    /// other makes) or it doesn't read as expected. Reads a few kilobytes.
    public static func read(_ url: URL) -> NikonLensData? {
        guard let handle = try? FileHandle(forReadingFrom: url) else { return nil }
        defer { try? handle.close() }
        // The IFDs sit near the start; the block itself is under a kilobyte.
        guard let head = try? handle.read(upToCount: 1 << 20) else { return nil }
        return parse(head)
    }

    /// From the first bytes of a TIFF-based raw.
    public static func parse(_ data: Data) -> NikonLensData? {
        let tiff = TIFFReader(Array(data))
        guard let block = tiff?.findTag(0xc7d5) else { return nil }
        return parseBlock(block)
    }

    /// The NEFInfo block: "Nikon\0", a 2-byte version, 2 zero bytes, then a
    /// little TIFF structure whose entries are the records.
    static func parseBlock(_ b: [UInt8]) -> NikonLensData? {
        guard b.count > 18, Array(b[0..<6]) == Array("Nikon\0".utf8),
              let inner = TIFFReader(Array(b[10...])) else { return nil }
        let records = inner.entries(at: inner.firstIFD)
        guard let dist = records[0x0005].flatMap(inner.bytes), dist.count >= 0x2c,
              String(decoding: dist[0..<4], as: UTF8.self) == "0100" else { return nil }
        func rational(_ r: [UInt8], _ o: Int) -> Double? {
            guard o + 8 <= r.count else { return nil }
            let n = Int32(bitPattern: UInt32(r[o]) | UInt32(r[o+1]) << 8 | UInt32(r[o+2]) << 16 | UInt32(r[o+3]) << 24)
            let d = UInt32(r[o+4]) | UInt32(r[o+5]) << 8 | UInt32(r[o+6]) << 16 | UInt32(r[o+7]) << 24
            return d == 0 ? nil : Double(n) / Double(d)
        }
        guard let c1 = rational(dist, 0x14), let c2 = rational(dist, 0x1c), let c3 = rational(dist, 0x24),
              [c1, c2, c3].allSatisfy({ abs($0) < 1 }) else { return nil }
        var vig: [Double] = []
        if let v = records[0x0006].flatMap(inner.bytes) {
            vig = [0x14, 0x24, 0x34, 0x44].compactMap { rational(v, $0) }
        }
        return NikonLensData(distortion: (c1, c2, c3), vignetting: vig)
    }
}

/// Just enough TIFF to find a tag: IFD0, its sub-IFDs and EXIF IFD, in either byte order.
struct TIFFReader {
    let d: [UInt8]
    let little: Bool
    private(set) var firstIFD = 0

    struct Entry { let type: Int; let count: Int; let value: Int; let at: Int }

    init?(_ d: [UInt8]) {
        guard d.count >= 8 else { return nil }
        self.d = d
        if d[0] == 0x49, d[1] == 0x49 { little = true } else if d[0] == 0x4d, d[1] == 0x4d { little = false } else { return nil }
        guard let first = u32(4), first > 0 else { return nil }
        firstIFD = first
    }

    func u16(_ o: Int) -> Int? {
        guard o >= 0, o + 2 <= d.count else { return nil }
        return little ? Int(d[o]) | Int(d[o+1]) << 8 : Int(d[o]) << 8 | Int(d[o+1])
    }

    func u32(_ o: Int) -> Int? {
        guard o >= 0, o + 4 <= d.count else { return nil }
        let b = (Int(d[o]), Int(d[o+1]), Int(d[o+2]), Int(d[o+3]))
        return little ? b.0 | b.1 << 8 | b.2 << 16 | b.3 << 24 : b.0 << 24 | b.1 << 16 | b.2 << 8 | b.3
    }

    func entries(at offset: Int) -> [Int: Entry] {
        guard let n = u16(offset), n < 1000 else { return [:] }
        var out: [Int: Entry] = [:]
        for i in 0..<n {
            let at = offset + 2 + 12 * i
            guard let tag = u16(at), let type = u16(at + 2), let count = u32(at + 4), let value = u32(at + 8) else { break }
            out[tag] = Entry(type: type, count: count, value: value, at: at + 8)
        }
        return out
    }

    static let sizes = [1: 1, 2: 1, 3: 2, 4: 4, 5: 8, 6: 1, 7: 1, 8: 2, 9: 4, 10: 8, 11: 4, 12: 8, 13: 4]

    func bytes(_ e: Entry) -> [UInt8]? {
        let n = (Self.sizes[e.type] ?? 1) * e.count
        let start = n <= 4 ? e.at : e.value
        guard n >= 0, start >= 0, start + n <= d.count else { return nil }
        return Array(d[start..<start + n])
    }

    /// The first IFD, sub-IFD or EXIF IFD holding `tag`, breadth first.
    func findTag(_ tag: Int) -> [UInt8]? {
        var queue = [firstIFD], seen = Set<Int>()
        while !queue.isEmpty {
            let offset = queue.removeFirst()
            guard offset > 0, seen.insert(offset).inserted, seen.count < 64 else { continue }
            let e = entries(at: offset)
            if let found = e[tag] { return bytes(found) }
            if let subs = e[0x14a], let b = bytes(subs) {
                for i in 0..<subs.count {
                    let v = little ? Int(b[4*i]) | Int(b[4*i+1]) << 8 | Int(b[4*i+2]) << 16 | Int(b[4*i+3]) << 24
                        : Int(b[4*i]) << 24 | Int(b[4*i+1]) << 16 | Int(b[4*i+2]) << 8 | Int(b[4*i+3])
                    queue.append(v)
                }
            }
            if let exif = e[0x8769] { queue.append(exif.value) }
            if let n = u16(offset), let next = u32(offset + 2 + 12 * n), next > 0 { queue.append(next) }
        }
        return nil
    }
}
