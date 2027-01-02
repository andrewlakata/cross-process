import Foundation

/// Profiles made for other editors (`.xmp` files of the look kind), turned
/// into this app's looks: the same look folder `Tools/convert_profile.py`
/// writes (preset.json, rgb-table.cube, look-table.json), so a profile
/// added here renders as one converted with the tool.
///
/// A profile's colour is in tables stored inside the file as text: a
/// base-85 alphabet, five characters to four bytes, the first four the
/// size of what follows once inflated (a zlib stream).
public enum ProfileConversion {
    /// What converting found that the look may not carry as made.
    public struct Converted: Sendable {
        public var name: String
        public var notes: [String]
    }

    public enum ConversionError: Error, LocalizedError, Equatable {
        case notAProfile
        case badTable(String)

        public var errorDescription: String? {
            switch self {
            case .notAProfile: "It isn't a profile with colour tables."
            case .badTable(let why): "Its colour table couldn't be read (\(why))."
            }
        }
    }

    /// Whether the file is a profile with tables, read cheaply: the
    /// settings near the top of the file say so.
    public static func isProfile(_ url: URL) -> Bool {
        guard url.pathExtension.lowercased() == "xmp",
              let handle = try? FileHandle(forReadingFrom: url) else { return false }
        defer { try? handle.close() }
        guard let head = try? handle.read(upToCount: 16_384),
              let text = String(data: head, encoding: .utf8) ?? String(data: head, encoding: .isoLatin1) else { return false }
        let type = text.range(of: #"PresetType\s*=\s*"Look""#, options: .regularExpression) != nil
            || text.range(of: #"PresetType>Look<"#, options: .regularExpression) != nil
        let table = text.range(of: #"(RGBTable|LookTable)\s*=\s*""#, options: .regularExpression) != nil
        return type && table
    }

    /// Writes the profile at `xmp` as a look folder inside `folder`, named
    /// for the profile, and returns its name and notes.
    @discardableResult
    public static func convert(_ xmp: URL, into folder: URL) throws -> (folder: URL, converted: Converted) {
        let profile = try ProfileReader.read(Data(contentsOf: xmp))
        guard profile.attributes["PresetType"] == "Look",
              profile.attributes["RGBTable"] != nil || profile.attributes["LookTable"] != nil
        else { throw ConversionError.notAProfile }
        let name = profile.name ?? xmp.deletingPathExtension().lastPathComponent
        let out = folder.appendingPathComponent(LookLibrary.folderName(for: name), isDirectory: true)
        try FileManager.default.createDirectory(at: out, withIntermediateDirectories: true)

        var look: [String: Any] = [:]
        var notes: [String] = []
        func table(_ key: String) throws -> Data? {
            guard let id = profile.attributes[key] else { return nil }
            guard let text = profile.attributes["Table_\(id)"] else { throw ConversionError.badTable("missing") }
            return try decodeTable(text)
        }

        if let raw = try table("LookTable") {
            let hsv = try parseHSVTable(raw)
            let data = try JSONSerialization.data(withJSONObject: hsv.json)
            try data.write(to: out.appendingPathComponent("look-table.json"))
            look["hsvTable"] = ["file": "look-table.json", "hueDivisions": hsv.divisions.0,
                                "satDivisions": hsv.divisions.1, "valDivisions": hsv.divisions.2]
            if hsv.encoding != 0 { notes.append("its hue and saturation table uses an encoding this app may not read") }
        }
        var amountMax = 1.0
        if let raw = try table("RGBTable") {
            let rgb = try parseRGBTable(raw)
            try writeCube(rgb, title: name, to: out.appendingPathComponent("rgb-table.cube"))
            look["rgbTable"] = ["file": "rgb-table.cube", "size": rgb.size]
            amountMax = rgb.amountMax
            // ProPhoto, gamma 1.8: how this app reads every table.
            if Array(rgb.trailer.dropLast().prefix(2)) != [2, 2] {
                notes.append("its table is in a colour space this app reads differently, so colours may be off")
            }
        }
        if let master = profile.curves["ToneCurvePV2012"] {
            look["toneCurve"] = ["scale": "0-255 input, 0-255 output", "master": master]
        }
        if ["Red", "Green", "Blue"].contains(where: { profile.curves["ToneCurvePV2012" + $0] != nil }) {
            notes.append("its red, green and blue curves are left out")
        }
        look["amount"] = ["default": 1.0, "min": 0.0, "max": amountMax]
        if profile.attributes["ConvertToGrayscale"]?.lowercased() == "true" { look["monochrome"] = true }

        var preset: [String: Any] = [
            "format": "preset/0.1-draft",
            "name": name,
            "source": ["type": "Look profile (.xmp)", "file": xmp.lastPathComponent,
                       "uuid": profile.attributes["UUID"] ?? ""],
            "look": look,
            "settings": [:] as [String: Any],
        ]
        if let group = profile.group, !group.isEmpty { preset["group"] = group }
        if !notes.isEmpty { preset["warnings"] = notes }
        let json = try JSONSerialization.data(withJSONObject: preset, options: [.prettyPrinted, .sortedKeys])
        try json.write(to: out.appendingPathComponent("preset.json"))
        return (out, Converted(name: name, notes: notes))
    }

    // MARK: - Tables

    static let alphabet = Array("0123456789abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ.-:+=^!/*?`'|()[]{}@%$#".utf8)
    static let digit: [UInt8: UInt32] = Dictionary(uniqueKeysWithValues: alphabet.enumerated().map { ($1, UInt32($0)) })

    /// The table's bytes: base-85 to bytes, then inflated.
    static func decodeTable(_ text: String) throws -> Data {
        let chars = Array(text.utf8)
        var bytes = [UInt8]()
        bytes.reserveCapacity(chars.count * 4 / 5 + 4)
        var i = 0
        while i < chars.count {
            let end = min(i + 5, chars.count)
            var value: UInt32 = 0, scale: UInt32 = 1
            for c in chars[i..<end] {
                guard let d = digit[c] else { throw ConversionError.badTable("unknown character") }
                value = value &+ d &* scale
                scale = scale &* 85
            }
            let count = end - i == 5 ? 4 : end - i - 1
            withUnsafeBytes(of: value.littleEndian) { bytes.append(contentsOf: $0.prefix(count)) }
            i = end
        }
        guard bytes.count > 6 else { throw ConversionError.badTable("too short") }
        let declared = Int(UInt32(bytes[0]) | UInt32(bytes[1]) << 8 | UInt32(bytes[2]) << 16 | UInt32(bytes[3]) << 24)
        // A zlib stream: a two-byte header, raw deflate, a checksum.
        let stream = Data(bytes[4...])
        guard stream.count > 6, stream[stream.startIndex] & 0x0F == 8 else { throw ConversionError.badTable("not zlib") }
        let deflate = stream.dropFirst(2)
        guard let inflated = try? (deflate as NSData).decompressed(using: .zlib) as Data else {
            throw ConversionError.badTable("inflate failed")
        }
        guard inflated.count == declared else { throw ConversionError.badTable("size \(inflated.count) ≠ \(declared)") }
        return inflated
    }

    static func uint32s(_ data: Data, at offset: Int, count: Int) -> [UInt32] {
        data.withUnsafeBytes { raw in
            (0..<count).map { raw.loadUnaligned(fromByteOffset: offset + 4 * $0, as: UInt32.self).littleEndian }
        }
    }

    struct HSV {
        var divisions: (Int, Int, Int)
        var encoding: UInt32
        var json: [String: Any]
    }

    /// The hue, saturation and value table: five numbers of header, then
    /// a triple of floats (hue shift in degrees, saturation and value
    /// scales) for each division, value outermost, then an encoding.
    static func parseHSVTable(_ raw: Data) throws -> HSV {
        guard raw.count >= 20 else { throw ConversionError.badTable("short look table") }
        let head = uint32s(raw, at: 0, count: 5)
        guard head[0] == 0, head[1] == 1 else { throw ConversionError.badTable("look table \(head[0]), \(head[1])") }
        let (hd, sd, vd) = (Int(head[2]), Int(head[3]), Int(head[4]))
        let n = hd * sd * vd
        guard n > 0, raw.count >= 20 + n * 12 else { throw ConversionError.badTable("short look table") }
        let entries: [[Double]] = raw.withUnsafeBytes { buffer in
            (0..<n).map { k in
                (0..<3).map { j in
                    let bits = buffer.loadUnaligned(fromByteOffset: 20 + 12 * k + 4 * j, as: UInt32.self).littleEndian
                    return (Double(Float(bitPattern: bits)) * 1e6).rounded() / 1e6
                }
            }
        }
        let encoding = raw.count >= 24 + n * 12 ? uint32s(raw, at: 20 + n * 12, count: 1)[0] : 0
        return HSV(divisions: (hd, sd, vd), encoding: encoding, json: [
            "hueDivisions": hd, "satDivisions": sd, "valDivisions": vd,
            "order": "value outermost, then hue, then saturation (DNG LookTable order)",
            "entry": ["hueShiftDegrees", "saturationScale", "valueScale"],
            "encoding": encoding == 0 ? "linear" : "unknown (\(encoding))",
            "entries": entries,
        ])
    }

    struct RGB {
        var size: Int
        /// Each entry's red, green and blue, 0...1, red outermost.
        var values: [SIMD3<Double>]
        var trailer: [UInt32]
        var amountMax: Double
    }

    /// The RGB table: four numbers of header, then for each entry, red
    /// outermost, three 16-bit differences from where an unchanged table
    /// would be (0...65535), then the colour space, the gamma and the
    /// amount's top, among others.
    static func parseRGBTable(_ raw: Data) throws -> RGB {
        guard raw.count >= 16 else { throw ConversionError.badTable("short RGB table") }
        let head = uint32s(raw, at: 0, count: 4)
        guard head[0] == 1, head[2] == 3, head[3] >= 2, head[3] <= 64 else {
            throw ConversionError.badTable("RGB table \(head[0]), \(head[2])")
        }
        let n = Int(head[3])
        let count = n * n * n * 3
        guard raw.count >= 16 + count * 2 else { throw ConversionError.badTable("short RGB table") }
        let nominal = (0..<n).map { (Double($0) * 65535 / Double(n - 1)).rounded(.toNearestOrEven) }
        let values: [SIMD3<Double>] = raw.withUnsafeBytes { buffer in
            var out = [SIMD3<Double>](repeating: .zero, count: n * n * n)
            for a in 0..<n { for b in 0..<n { for c in 0..<n {
                let k = (a * n + b) * n + c
                let index = [a, b, c]
                var v = SIMD3<Double>()
                for j in 0..<3 {
                    let delta = Int(Int16(bitPattern: buffer.loadUnaligned(fromByteOffset: 16 + 2 * (3 * k + j),
                                                                           as: UInt16.self).littleEndian))
                    v[j] = Double((Int(nominal[index[j]]) + delta) & 0xFFFF) / 65535
                }
                out[k] = v
            } } }
            return out
        }
        let tailStart = 16 + count * 2
        let trailer = uint32s(raw, at: tailStart, count: (raw.count - tailStart) / 4)
        let amountMax = trailer.last.map { Double(Float(bitPattern: $0)) } ?? 1
        return RGB(size: n, values: values, trailer: trailer,
                   amountMax: amountMax.isFinite && amountMax >= 1 && amountMax <= 4 ? amountMax : 1)
    }

    /// As a .cube file: red changing fastest, blue slowest. Each value is
    /// a whole number of 65535ths, written to six places by integers (the
    /// exact fraction is never a tie, 65535 being odd), the same digits
    /// as printing it with "%.6f", and far faster for 32,768 rows.
    static func writeCube(_ rgb: RGB, title: String, to url: URL) throws {
        let n = rgb.size
        let head = "TITLE \"\(title.replacingOccurrences(of: "\"", with: "'"))\"\nLUT_3D_SIZE \(n)\n"
            + "DOMAIN_MIN 0 0 0\nDOMAIN_MAX 1 1 1\n"
        var bytes = Array(head.utf8)
        bytes.reserveCapacity(bytes.count + n * n * n * 27)
        func put(_ value: Double) {
            let k = Int((value * 65535).rounded())
            let micro = (k * 1_000_000 + 32767) / 65535
            bytes.append(UInt8(ascii: "0") + UInt8(micro / 1_000_000))
            bytes.append(UInt8(ascii: "."))
            var digits = micro % 1_000_000, place = 100_000
            while place > 0 {
                bytes.append(UInt8(ascii: "0") + UInt8(digits / place))
                digits %= place
                place /= 10
            }
        }
        for b in 0..<n { for g in 0..<n { for r in 0..<n {
            let v = rgb.values[(r * n + g) * n + b]
            put(v.x); bytes.append(32); put(v.y); bytes.append(32); put(v.z); bytes.append(10)
        } } }
        try Data(bytes).write(to: url)
    }
}

/// The parts of a profile's XMP the conversion needs: the settings in the
/// camera-raw-settings namespace on its description (whatever prefix it
/// goes by), its name and group, and its curves.
final class ProfileReader: NSObject, XMLParserDelegate {
    var attributes: [String: String] = [:]
    var curves: [String: [[Int]]] = [:]
    var name: String?
    var group: String?

    private var prefixes: [String: String] = [:]
    private var element: String?
    private var depth = 0
    private var items: [String] = []
    private var text = ""

    static func read(_ data: Data) throws -> ProfileReader {
        let reader = ProfileReader()
        let parser = XMLParser(data: data)
        parser.shouldReportNamespacePrefixes = true
        parser.delegate = reader
        guard parser.parse() || !reader.attributes.isEmpty else { throw ProfileConversion.ConversionError.notAProfile }
        return reader
    }

    func parser(_ parser: XMLParser, didStartMappingPrefix prefix: String, toURI namespaceURI: String) {
        prefixes[prefix] = namespaceURI
    }

    private func setting(_ qualified: String) -> String? {
        let parts = qualified.split(separator: ":", maxSplits: 1)
        guard parts.count == 2, let uri = prefixes[String(parts[0])], uri.hasSuffix("/camera-raw-settings/1.0/")
        else { return nil }
        return String(parts[1])
    }

    func parser(_ parser: XMLParser, didStartElement elementName: String, namespaceURI: String?,
                qualifiedName qName: String?, attributes found: [String: String] = [:]) {
        if element != nil {
            depth += 1
            text = ""
            return
        }
        for (key, value) in found { if let s = setting(key) { attributes[s] = value } }
        if let s = setting(elementName) {
            element = s
            depth = 0
            items = []
            text = ""
        }
    }

    func parser(_ parser: XMLParser, foundCharacters string: String) {
        if element != nil { text += string }
    }

    func parser(_ parser: XMLParser, didEndElement elementName: String, namespaceURI: String?, qualifiedName qName: String?) {
        guard let current = element else { return }
        if depth > 0 {
            if elementName.hasSuffix(":li") { items.append(text.trimmingCharacters(in: .whitespacesAndNewlines)) }
            text = ""
            depth -= 1
            return
        }
        switch current {
        case "Name": name = items.first.flatMap { $0.isEmpty ? nil : $0 }
        case "Group": group = items.first
        case let key where key.hasPrefix("ToneCurvePV2012"):
            let points = items.compactMap { item -> [Int]? in
                let xy = item.split(separator: ",").compactMap { Int($0.trimmingCharacters(in: .whitespaces)) }
                return xy.count == 2 ? xy : nil
            }
            if points.count >= 2, points != [[0, 0], [255, 255]] { curves[key] = points }
        default: break
        }
        element = nil
    }
}
