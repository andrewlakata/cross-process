import Foundation
import Testing
@testable import ColorPipeline

/// Profiles made for other editors, turned into looks.
@Suite struct ProfileConversionTests {
    // MARK: Writing a profile, as the files store their tables

    static func adler32(_ bytes: [UInt8]) -> UInt32 {
        var a: UInt32 = 1, b: UInt32 = 0
        for byte in bytes { a = (a + UInt32(byte)) % 65521; b = (b + a) % 65521 }
        return b << 16 | a
    }

    static func little(_ v: UInt32) -> [UInt8] { withUnsafeBytes(of: v.littleEndian) { Array($0) } }

    /// Size, then a zlib stream, in the base-85 alphabet.
    static func encodeTable(_ raw: [UInt8]) throws -> String {
        let deflate = try (Data(raw) as NSData).compressed(using: .zlib) as Data
        let adler = adler32(raw)
        var bytes = little(UInt32(raw.count)) + [0x78, 0x9C] + Array(deflate)
            + [UInt8(adler >> 24), UInt8(adler >> 16 & 0xFF), UInt8(adler >> 8 & 0xFF), UInt8(adler & 0xFF)]
        let alphabet = Array("0123456789abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ.-:+=^!/*?`'|()[]{}@%$#")
        var out = ""
        let tail = bytes.count % 4
        bytes += [UInt8](repeating: 0, count: (4 - tail) % 4)
        for i in stride(from: 0, to: bytes.count, by: 4) {
            var v = UInt32(bytes[i]) | UInt32(bytes[i + 1]) << 8 | UInt32(bytes[i + 2]) << 16 | UInt32(bytes[i + 3]) << 24
            let digits = (i + 4 > bytes.count - (4 - tail) % 4 && tail != 0) ? tail + 1 : 5
            for _ in 0..<digits { out.append(alphabet[Int(v % 85)]); v /= 85 }
        }
        return out
    }

    /// An RGB table of `n`, unchanged except red raised by `lift` of 65535
    /// at the brightest red corner.
    static func rgbTable(n: Int, lift: Int16, amountMax: Float = 2) -> [UInt8] {
        var raw = little(1) + little(1) + little(3) + little(UInt32(n))
        for a in 0..<n { for b in 0..<n { for c in 0..<n {
            let delta: Int16 = (a == n - 1 && b == 0 && c == 0) ? -lift : 0
            for j in 0..<3 { raw += withUnsafeBytes(of: (j == 0 ? delta : 0).littleEndian) { Array($0) } }
        } } }
        // ProPhoto, gamma 1.8, four fields, then the amount's top.
        return raw + [2, 2, 0, 0, 0].flatMap { little($0) } + little(amountMax.bitPattern)
    }

    static func hsvTable() -> [UInt8] {
        var raw = little(0) + little(1) + little(2) + little(1) + little(1)
        for entry in [(10 as Float, 1.2 as Float, 1 as Float), (-5, 0.9, 1)] {
            raw += little(entry.0.bitPattern) + little(entry.1.bitPattern) + little(entry.2.bitPattern)
        }
        return raw + little(0)
    }

    static func profileXMP(name: String, gray: Bool = false, channelCurve: Bool = false) throws -> String {
        let rgb = try encodeTable(rgbTable(n: 3, lift: 6554))
        let hsv = try encodeTable(hsvTable())
        let red = channelCurve ? """
            <crs:ToneCurvePV2012Red><rdf:Seq><rdf:li>0, 10</rdf:li><rdf:li>255, 255</rdf:li></rdf:Seq></crs:ToneCurvePV2012Red>
            """ : ""
        return """
            <x:xmpmeta xmlns:x="adobe:ns:meta/">
             <rdf:RDF xmlns:rdf="http://www.w3.org/1999/02/22-rdf-syntax-ns#">
              <rdf:Description rdf:about="" xmlns:crs="http://ns.adobe.com/camera-raw-settings/1.0/"
               crs:PresetType="Look" crs:UUID="ABC" crs:ConvertToGrayscale="\(gray ? "True" : "False")"
               crs:LookTable="L1" crs:RGBTable="R1" crs:Table_L1="\(hsv)" crs:Table_R1="\(rgb)">
               <crs:Name><rdf:Alt><rdf:li xml:lang="x-default">\(name)</rdf:li></rdf:Alt></crs:Name>
               <crs:Group><rdf:Alt><rdf:li xml:lang="x-default">Film</rdf:li></rdf:Alt></crs:Group>
               <crs:ToneCurvePV2012><rdf:Seq><rdf:li>0, 12</rdf:li><rdf:li>128, 130</rdf:li>
                 <rdf:li>255, 250</rdf:li></rdf:Seq></crs:ToneCurvePV2012>
               \(red)
              </rdf:Description>
             </rdf:RDF>
            </x:xmpmeta>
            """
    }

    private func folder() throws -> URL {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("cp-profiles-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    private func write(_ text: String, _ name: String, in dir: URL) throws -> URL {
        let url = dir.appendingPathComponent(name)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(text.utf8).write(to: url)
        return url
    }

    // MARK: Tests

    @Test func tablesDecodeAsStored() throws {
        let raw = Self.hsvTable()
        #expect(try ProfileConversion.decodeTable(Self.encodeTable(raw)) == Data(raw))
        let rgb = try ProfileConversion.parseRGBTable(ProfileConversion.decodeTable(Self.encodeTable(
            Self.rgbTable(n: 3, lift: 6554))))
        #expect(rgb.size == 3 && rgb.amountMax == 2)
        // Unchanged where nothing moved; the brightest red lowered a tenth.
        #expect(rgb.values[(1 * 3 + 1) * 3 + 1] == SIMD3(32768.0 / 65535, 32768.0 / 65535, 32768.0 / 65535))
        #expect(abs(rgb.values[(2 * 3 + 0) * 3 + 0].x - (65535.0 - 6554) / 65535) < 1e-9)
    }

    @Test func aBrokenTableSaysSo() {
        #expect(throws: ProfileConversion.ConversionError.self) { try ProfileConversion.decodeTable("~~~~~") }
        #expect(throws: ProfileConversion.ConversionError.self) { try ProfileConversion.decodeTable("00000") }
    }

    @Test func aProfileBecomesALookThatLoads() throws {
        let dir = try folder()
        defer { try? FileManager.default.removeItem(at: dir) }
        let xmp = try write(try Self.profileXMP(name: "Stock 400 +1EV"), "stock.xmp", in: dir)
        #expect(ProfileConversion.isProfile(xmp))
        let (made, converted) = try ProfileConversion.convert(xmp, into: dir.appendingPathComponent("out"))
        #expect(converted.name == "Stock 400 +1EV" && converted.notes.isEmpty)
        let look = try Look.load(folder: made)
        #expect(look.name == "Stock 400 +1EV")
        #expect(look.rgb?.size == 3)
        #expect(look.hsv?.hueDivisions == 2)
        #expect(look.toneCurve?.count == 3 && look.useToneCurve)
        #expect(look.amountRange == 0...2)
        #expect(!look.monochrome)
        // As the offline tool writes it.
        let cube = try String(contentsOf: made.appendingPathComponent("rgb-table.cube"), encoding: .utf8)
        #expect(cube.hasPrefix("TITLE \"Stock 400 +1EV\"\nLUT_3D_SIZE 3\nDOMAIN_MIN 0 0 0\nDOMAIN_MAX 1 1 1\n0.000000 0.000000 0.000000\n"))
    }

    @Test func aBlackAndWhiteProfileIsAMonochromeLook() throws {
        let dir = try folder()
        defer { try? FileManager.default.removeItem(at: dir) }
        let xmp = try write(try Self.profileXMP(name: "Mono", gray: true, channelCurve: true), "mono.xmp", in: dir)
        let (made, converted) = try ProfileConversion.convert(xmp, into: dir)
        #expect(try Look.load(folder: made).monochrome)
        #expect(converted.notes == ["its red, green and blue curves are left out"])
    }

    @Test func aPresetIsNotAProfile() throws {
        let dir = try folder()
        defer { try? FileManager.default.removeItem(at: dir) }
        let preset = try write("""
            <x:xmpmeta xmlns:x="adobe:ns:meta/"><rdf:RDF xmlns:rdf="http://www.w3.org/1999/02/22-rdf-syntax-ns#">
            <rdf:Description xmlns:crs="http://ns.adobe.com/camera-raw-settings/1.0/" crs:PresetType="Normal"
              crs:Exposure2012="+0.5"/></rdf:RDF></x:xmpmeta>
            """, "preset.xmp", in: dir)
        #expect(!ProfileConversion.isProfile(preset))
        #expect(throws: ProfileConversion.ConversionError.notAProfile) { try ProfileConversion.convert(preset, into: dir) }
    }

    @Test func addingAProfileSavesItAndReplacesOneOfTheSameName() throws {
        let dir = try folder(), from = try folder()
        defer { try? FileManager.default.removeItem(at: dir); try? FileManager.default.removeItem(at: from) }
        let library = LookLibrary(folder: dir)
        _ = try write(try Self.profileXMP(name: "Slide 100"), "Pack/Slide 100.xmp", in: from)
        _ = try write(try Self.profileXMP(name: "Mono 400", gray: true), "Pack/BW/Mono 400.xmp", in: from)
        _ = try write("not a profile", "Pack/readme.xmp", in: from)
        let found = LookLibrary.profiles(in: from.appendingPathComponent("Pack"))
        #expect(found.map(\.lastPathComponent) == ["Mono 400.xmp", "Slide 100.xmp"])
        for file in found { try library.addProfile(file) }
        try library.addProfile(found[1])
        #expect(library.looks().map(\.name) == ["Mono 400", "Slide 100"])
        // No scratch folders left behind in the library.
        #expect(try FileManager.default.contentsOfDirectory(atPath: dir.path).sorted() == ["Mono 400", "Slide 100"])
    }
}
