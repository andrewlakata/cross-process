import Foundation
import ImageIO
import simd
import Testing
@testable import ColorPipeline
import RawDecode

@Suite struct ExportTests {
    /// A smooth gradient, 16 bits a channel.
    private func gradient(width: Int = 600, height: Int = 400) -> RenderedImage {
        var pixels = [UInt16](repeating: 0, count: width * height * 3)
        for y in 0..<height {
            for x in 0..<width {
                let i = (y * width + x) * 3
                pixels[i] = UInt16(x * 65535 / (width - 1))
                pixels[i + 1] = UInt16(y * 65535 / (height - 1))
                pixels[i + 2] = 20000
            }
        }
        return RenderedImage(width: width, height: height, pixels: pixels, orientation: .up)
    }

    private func scratch(_ name: String) -> URL {
        FileManager.default.temporaryDirectory.appendingPathComponent("export-\(UUID().uuidString)-\(name)")
    }

    private func properties(_ url: URL) throws -> [String: Any] {
        let source = try #require(CGImageSourceCreateWithURL(url as CFURL, nil))
        return try #require(CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [String: Any])
    }

    @Test(arguments: [
        (ExportOptions.Size.full, 6000, 4000, 6000, 4000),
        (.megapixels12, 6000, 4000, 4243, 2828),
        (.megapixels6, 6000, 4000, 3000, 2000),
        (.megapixels6, 2000, 1500, 2000, 1500),        // already smaller: as it is
        (.longEdge, 4000, 6000, 1333, 2000),           // portrait: the long edge is the height
    ])
    func outputSizes(size: ExportOptions.Size, w: Int, h: Int, ow: Int, oh: Int) {
        let out = ExportOptions(size: size, longEdge: 2000).outputSize(width: w, height: h)
        #expect(out.width == ow && out.height == oh)
    }

    @Test func jpegAtFullSizeInDisplayP3() throws {
        let url = scratch("full.jpg")
        defer { try? FileManager.default.removeItem(at: url) }
        try ImageExport.write(gradient(), options: ExportOptions(format: .jpeg), to: url)
        let p = try properties(url)
        #expect(p[kCGImagePropertyPixelWidth as String] as? Int == 600)
        #expect(p[kCGImagePropertyPixelHeight as String] as? Int == 400)
        #expect((p[kCGImagePropertyProfileName as String] as? String)?.contains("P3") == true)
        #expect(p[kCGImagePropertyOrientation as String] as? Int ?? 1 == 1)
    }

    @Test func lowerQualityMakesASmallerJPEG() throws {
        let high = scratch("high.jpg"), low = scratch("low.jpg")
        defer { [high, low].forEach { try? FileManager.default.removeItem(at: $0) } }
        try ImageExport.write(gradient(), options: ExportOptions(format: .jpeg, quality: 1), to: high)
        try ImageExport.write(gradient(), options: ExportOptions(format: .jpeg, quality: 0.3), to: low)
        let size = { (url: URL) in (try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0 }
        #expect(size(low) < size(high) / 2)
    }

    @Test func tiffScaledTo16BitsWithoutAlpha() throws {
        let url = scratch("small.tif")
        defer { try? FileManager.default.removeItem(at: url) }
        try ImageExport.write(gradient(), options: ExportOptions(format: .tiff, size: .longEdge, longEdge: 300), to: url)
        let p = try properties(url)
        #expect(p[kCGImagePropertyPixelWidth as String] as? Int == 300)
        #expect(p[kCGImagePropertyPixelHeight as String] as? Int == 200)
        #expect(p[kCGImagePropertyDepth as String] as? Int == 16)
        #expect(p[kCGImagePropertyHasAlpha as String] as? Bool != true)
    }

    @Test func rawMetadataIsCarriedOver() throws {
        let url = scratch("meta.jpg")
        defer { try? FileManager.default.removeItem(at: url) }
        let metadata: [String: Any] = [
            kCGImagePropertyExifDictionary as String: [kCGImagePropertyExifLensModel as String: "Test Lens 50mm"],
            kCGImagePropertyTIFFDictionary as String: [kCGImagePropertyTIFFModel as String: "Test Camera",
                                                       kCGImagePropertyTIFFOrientation as String: 6],
        ]
        try ImageExport.write(gradient(), options: ExportOptions(), metadata: metadata, to: url)
        let p = try properties(url)
        let exif = p[kCGImagePropertyExifDictionary as String] as? [String: Any]
        let tiff = p[kCGImagePropertyTIFFDictionary as String] as? [String: Any]
        #expect(exif?[kCGImagePropertyExifLensModel as String] as? String == "Test Lens 50mm")
        #expect(tiff?[kCGImagePropertyTIFFModel as String] as? String == "Test Camera")
        #expect(tiff?[kCGImagePropertyTIFFOrientation as String] as? Int == 1, "the pixels are upright")
    }

    /// A raw's metadata with everything the choices touch.
    private var fullMetadata: [String: Any] {
        [
            kCGImagePropertyExifDictionary as String: [
                kCGImagePropertyExifLensModel as String: "Test Lens 50mm",
                kCGImagePropertyExifFNumber as String: 2.8,
                kCGImagePropertyExifBodySerialNumber as String: "BODY123",
                kCGImagePropertyExifLensSerialNumber as String: "LENS456",
                kCGImagePropertyExifCameraOwnerName as String: "A. Person",
            ],
            kCGImagePropertyExifAuxDictionary as String: [
                kCGImagePropertyExifAuxSerialNumber as String: "BODY123",
                kCGImagePropertyExifAuxLensSerialNumber as String: "LENS456",
            ],
            kCGImagePropertyTIFFDictionary as String: [kCGImagePropertyTIFFModel as String: "Test Camera",
                                                       kCGImagePropertyTIFFMake as String: "Test Make",
                                                       kCGImagePropertyTIFFCopyright as String: "© A. Person"],
            kCGImagePropertyGPSDictionary as String: [kCGImagePropertyGPSLatitude as String: 45.5,
                                                      kCGImagePropertyGPSLatitudeRef as String: "N",
                                                      kCGImagePropertyGPSLongitude as String: 73.5,
                                                      kCGImagePropertyGPSLongitudeRef as String: "W"],
            kCGImagePropertyIPTCDictionary as String: [kCGImagePropertyIPTCStarRating as String: 4],
        ]
    }

    private func written(_ options: ExportOptions, rating: ExportRating? = nil,
                         format: ExportOptions.Format = .jpeg) throws -> (props: [String: Any], xmp: CGImageMetadata?) {
        var options = options
        options.format = format
        let url = scratch("meta." + format.fileExtension)
        defer { try? FileManager.default.removeItem(at: url) }
        try ImageExport.write(gradient(), options: options, metadata: fullMetadata, rating: rating, to: url)
        let source = try #require(CGImageSourceCreateWithURL(url as CFURL, nil))
        return (try properties(url), CGImageSourceCopyMetadataAtIndex(source, 0, nil))
    }

    private func string(_ p: [String: Any], _ group: CFString, _ key: CFString) -> String? {
        (p[group as String] as? [String: Any])?[key as String] as? String
    }

    private func xmpValue(_ xmp: CGImageMetadata?, _ path: String) -> String? {
        guard let xmp else { return nil }
        return CGImageMetadataCopyStringValueWithPath(xmp, nil, path as CFString) as String?
    }

    @Test func allCameraDataKeepsSerialNumbers() throws {
        let p = try written(ExportOptions(cameraData: .all)).props
        #expect(string(p, kCGImagePropertyExifDictionary, kCGImagePropertyExifBodySerialNumber) == "BODY123")
        #expect(string(p, kCGImagePropertyExifDictionary, kCGImagePropertyExifLensModel) == "Test Lens 50mm")
    }

    @Test(arguments: [ExportOptions.Format.jpeg, .heic, .tiff])
    func cameraDataWithoutSerials(format: ExportOptions.Format) throws {
        let p = try written(ExportOptions(cameraData: .withoutSerials), format: format).props
        let exif = p[kCGImagePropertyExifDictionary as String] as? [String: Any] ?? [:]
        let aux = p[kCGImagePropertyExifAuxDictionary as String] as? [String: Any] ?? [:]
        #expect(exif[kCGImagePropertyExifLensModel as String] as? String == "Test Lens 50mm")
        #expect(exif[kCGImagePropertyExifFNumber as String] as? Double == 2.8)
        #expect(string(p, kCGImagePropertyTIFFDictionary, kCGImagePropertyTIFFModel) == "Test Camera")
        for key in [kCGImagePropertyExifBodySerialNumber, kCGImagePropertyExifLensSerialNumber,
                    kCGImagePropertyExifCameraOwnerName] {
            #expect(exif[key as String] == nil, "\(key)")
        }
        #expect(aux[kCGImagePropertyExifAuxSerialNumber as String] == nil)
        #expect(aux[kCGImagePropertyExifAuxLensSerialNumber as String] == nil)
    }

    @Test func noCameraDataKeepsOnlyTheCopyright() throws {
        let p = try written(ExportOptions(cameraData: .none)).props
        let exif = p[kCGImagePropertyExifDictionary as String] as? [String: Any] ?? [:]
        #expect(exif[kCGImagePropertyExifLensModel as String] == nil)
        #expect(exif[kCGImagePropertyExifFNumber as String] == nil)
        #expect(exif[kCGImagePropertyExifBodySerialNumber as String] == nil)
        #expect(string(p, kCGImagePropertyTIFFDictionary, kCGImagePropertyTIFFModel) == nil)
        #expect(string(p, kCGImagePropertyTIFFDictionary, kCGImagePropertyTIFFMake) == nil)
        #expect(string(p, kCGImagePropertyTIFFDictionary, kCGImagePropertyTIFFCopyright) == "© A. Person")
        // The pixel size is still recorded.
        #expect(exif[kCGImagePropertyExifPixelXDimension as String] as? Int == 600)
    }

    @Test func locationOnlyWhenChosen() throws {
        let off = try written(ExportOptions()).props
        #expect(off[kCGImagePropertyGPSDictionary as String] == nil)
        let on = try written(ExportOptions(includeLocation: true)).props
        let gps = on[kCGImagePropertyGPSDictionary as String] as? [String: Any]
        #expect(gps?[kCGImagePropertyGPSLatitude as String] as? Double == 45.5)
    }

    @Test(arguments: [ExportOptions.Format.jpeg, .heic, .tiff])
    func ratingAndPickAsXMP(format: ExportOptions.Format) throws {
        let out = try written(ExportOptions(), rating: ExportRating(stars: 3, pick: true), format: format)
        #expect(xmpValue(out.xmp, "xmp:Rating") == "3")
        #expect(xmpValue(out.xmp, "crossprocess:Pick") == "True")
        // The raw's in-camera 4 stars don't come along: ImageIO reads the
        // written xmp:Rating back as the IPTC star rating too.
        let iptc = out.props[kCGImagePropertyIPTCDictionary as String] as? [String: Any]
        #expect(iptc?[kCGImagePropertyIPTCStarRating as String] as? Int ?? 3 == 3)
        // The pixels and camera data are still there after the XMP merge.
        #expect(out.props[kCGImagePropertyPixelWidth as String] as? Int == 600)
        #expect(string(out.props, kCGImagePropertyExifDictionary, kCGImagePropertyExifLensModel) == "Test Lens 50mm")
    }

    @Test func rejectIsRatingMinusOne() throws {
        let out = try written(ExportOptions(), rating: ExportRating(stars: 2, reject: true))
        #expect(xmpValue(out.xmp, "xmp:Rating") == "-1")
        // Flags off: the stars, not the reject.
        let noFlag = try written(ExportOptions(includeFlag: false), rating: ExportRating(stars: 2, reject: true))
        #expect(xmpValue(noFlag.xmp, "xmp:Rating") == nil, "a rejected photo's stars aren't shown")
    }

    @Test func ratingAndFlagLeftOut() throws {
        let out = try written(ExportOptions(includeRating: false, includeFlag: false),
                              rating: ExportRating(stars: 5, pick: true))
        #expect(xmpValue(out.xmp, "xmp:Rating") == nil)
        let iptc = out.props[kCGImagePropertyIPTCDictionary as String] as? [String: Any]
        #expect(iptc?[kCGImagePropertyIPTCStarRating as String] == nil, "nor the raw's in-camera rating")
        #expect(xmpValue(out.xmp, "crossprocess:Pick") == nil)
        let starsOnly = try written(ExportOptions(includeFlag: false), rating: ExportRating(stars: 5, pick: true))
        #expect(xmpValue(starsOnly.xmp, "xmp:Rating") == "5")
        #expect(xmpValue(starsOnly.xmp, "crossprocess:Pick") == nil)
    }

    @Test func heicIs10BitDisplayP3() throws {
        let url = scratch("photo.heic")
        defer { try? FileManager.default.removeItem(at: url) }
        try ImageExport.write(gradient(), options: ExportOptions(format: .heic), to: url)
        let p = try properties(url)
        #expect(p[kCGImagePropertyPixelWidth as String] as? Int == 600)
        #expect(p[kCGImagePropertyDepth as String] as? Int == 10)
        #expect((p[kCGImagePropertyProfileName as String] as? String)?.contains("P3") == true)
    }

    /// A file's middle pixel as 16-bit values in `space`.
    private func middle(_ url: URL, in name: CFString) throws -> SIMD3<Int> {
        let source = try #require(CGImageSourceCreateWithURL(url as CFURL, nil))
        let image = try #require(CGImageSourceCreateImageAtIndex(source, 0, nil))
        let space = try #require(CGColorSpace(name: name))
        let context = try #require(CGContext(data: nil, width: image.width, height: image.height, bitsPerComponent: 16,
                                             bytesPerRow: image.width * 8, space: space,
                                             bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue
                                                 | CGBitmapInfo.byteOrder16Little.rawValue))
        context.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
        let p = try #require(context.data).bindMemory(to: UInt16.self, capacity: image.width * image.height * 4)
        let i = ((image.height / 2) * image.width + image.width / 2) * 4
        return SIMD3(Int(p[i]), Int(p[i + 1]), Int(p[i + 2]))
    }

    private func flat(_ r: UInt16, _ g: UInt16, _ b: UInt16) -> RenderedImage {
        RenderedImage(width: 8, height: 8, pixels: Array(repeating: [r, g, b], count: 64).flatMap { $0 }, orientation: .up)
    }

    @Test(arguments: [ExportOptions.Format.jpeg, .heic, .tiff])
    func sRGBHasItsProfile(format: ExportOptions.Format) throws {
        let url = scratch("srgb." + format.fileExtension)
        defer { try? FileManager.default.removeItem(at: url) }
        try ImageExport.write(gradient(), options: ExportOptions(format: format, colorSpace: .sRGB), to: url)
        let name = try properties(url)[kCGImagePropertyProfileName as String] as? String
        #expect(name?.contains("sRGB") == true, "\(name ?? "none")")
    }

    @Test func sRGBKeepsColoursItCanHold() throws {
        // A muted colour, well inside sRGB: the same colour comes out,
        // read back in Display P3.
        let url = scratch("muted.tif")
        defer { try? FileManager.default.removeItem(at: url) }
        try ImageExport.write(flat(40000, 30000, 22000), options: ExportOptions(format: .tiff, colorSpace: .sRGB), to: url)
        let back = try middle(url, in: CGColorSpace.displayP3)
        #expect(abs(back.x - 40000) < 150 && abs(back.y - 30000) < 150 && abs(back.z - 22000) < 150, "\(back)")
    }

    @Test func sRGBBringsInP3GreenWithoutClippingItsShades() throws {
        // Display P3's own green, outside sRGB: it lands inside, still green,
        // and a lighter and darker shade of it stay apart.
        let urls = [scratch("green1.tif"), scratch("green2.tif")]
        defer { urls.forEach { try? FileManager.default.removeItem(at: $0) } }
        try ImageExport.write(flat(0, 65535, 0), options: ExportOptions(format: .tiff, colorSpace: .sRGB), to: urls[0])
        try ImageExport.write(flat(20000, 65535, 20000), options: ExportOptions(format: .tiff, colorSpace: .sRGB), to: urls[1])
        let pure = try middle(urls[0], in: CGColorSpace.sRGB), paler = try middle(urls[1], in: CGColorSpace.sRGB)
        #expect(pure.y > 60000 && pure.y > pure.x * 3 && pure.y > pure.z * 3, "still green: \(pure)")
        #expect((paler.x - pure.x) + (paler.z - pure.z) > 3000, "the paler green stays paler: \(pure) vs \(paler)")
    }

    @Test func gamutCompressionLeavesInsideColoursAndKeepsAllInRange() {
        // A colour inside sRGB with room to spare is untouched.
        let inside = SIMD3<Float>(0.4, 0.3, 0.25)
        let p3 = SIMD3<Float>(SRGBOutput.displayP3ToSRGB.inverse * SIMD3<Double>(inside))
        let out = SRGBOutput.encodedSRGB(linearP3: p3)
        let expected = SIMD3(TransferFunction.encodeSRGB(0.4), TransferFunction.encodeSRGB(0.3),
                             TransferFunction.encodeSRGB(0.25))
        #expect(simd_length(out - expected) < 1e-4, "\(out)")
        // Every P3 corner ends up inside 0...1, and pure P3 red stays red.
        for c in [SIMD3<Float>(1, 0, 0), SIMD3(0, 1, 0), SIMD3(0, 0, 1), SIMD3(1, 1, 0), SIMD3(0, 1, 1), SIMD3(1, 0, 1)] {
            let s = SRGBOutput.encodedSRGB(linearP3: c)
            #expect(s.min() >= 0 && s.max() <= 1, "\(c) → \(s)")
        }
        let red = SRGBOutput.encodedSRGB(linearP3: SIMD3(1, 0, 0))
        #expect(red.x > 0.99 && red.y < 0.02 && red.z < 0.04, "\(red)")
        // sRGB's own primaries lose only a little, evenly (no hue shift).
        let blue = SRGBOutput.encodedSRGB(linearP3: SIMD3<Float>(SRGBOutput.displayP3ToSRGB.inverse * SIMD3(0, 0, 1)))
        #expect(blue.z > 0.99 && blue.x < 0.08 && abs(blue.x - blue.y) < 0.02, "\(blue)")
    }

    @Test func scalingKeepsTheColors() throws {
        let url = scratch("colors.tif")
        defer { try? FileManager.default.removeItem(at: url) }
        try ImageExport.write(gradient(), options: ExportOptions(format: .tiff, size: .longEdge, longEdge: 300), to: url)
        let source = try #require(CGImageSourceCreateWithURL(url as CFURL, nil))
        let image = try #require(CGImageSourceCreateImageAtIndex(source, 0, nil))
        // Read back in Display P3, 16 bits: the middle of the gradient.
        let space = try #require(CGColorSpace(name: CGColorSpace.displayP3))
        let context = try #require(CGContext(data: nil, width: 300, height: 200, bitsPerComponent: 16,
                                             bytesPerRow: 300 * 8, space: space,
                                             bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue
                                                 | CGBitmapInfo.byteOrder16Little.rawValue))
        context.draw(image, in: CGRect(x: 0, y: 0, width: 300, height: 200))
        let p = try #require(context.data).bindMemory(to: UInt16.self, capacity: 300 * 200 * 4)
        let i = (100 * 300 + 150) * 4
        #expect(abs(Int(p[i]) - 32768) < 700, "red at the middle: \(p[i])")
        #expect(abs(Int(p[i + 2]) - 20000) < 500, "blue stays: \(p[i + 2])")
    }
}

/// Raw files stay out of the repo; point CROSS_PROCESS_SAMPLE_RAW at one.
private let sampleRaw = ProcessInfo.processInfo.environment["CROSS_PROCESS_SAMPLE_RAW"].map { URL(fileURLWithPath: $0) }

@Suite struct RawExportTests {
    /// A raw exported as the app does: full render, upright, 6 MP JPEG with
    /// the raw's EXIF.
    @Test(.enabled(if: sampleRaw != nil, "set CROSS_PROCESS_SAMPLE_RAW to a raw file"))
    func exportsASampleAt6Megapixels() throws {
        let url = try #require(sampleRaw)
        let pipeline = try ColorPipeline()
        let session = try DevelopSession(pipeline: pipeline, raw: try RawDecoder.sensorData(try RawDecoder.load(url)))
        let image = try session.export(settings: DevelopSettings()).upright()
        let out = FileManager.default.temporaryDirectory.appendingPathComponent("raw-export-\(UUID().uuidString).jpg")
        defer { try? FileManager.default.removeItem(at: out) }
        try ImageExport.write(image, options: ExportOptions(format: .jpeg, size: .megapixels6),
                              metadata: ImageExport.metadata(ofRaw: url), to: out)

        let source = try #require(CGImageSourceCreateWithURL(out as CFURL, nil))
        let p = try #require(CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [String: Any])
        let w = try #require(p[kCGImagePropertyPixelWidth as String] as? Int)
        let h = try #require(p[kCGImagePropertyPixelHeight as String] as? Int)
        #expect(abs(w * h - 6_000_000) < 20_000, "\(w) × \(h)")
        #expect(Double(max(w, h)) / Double(min(w, h)) - Double(max(image.width, image.height)) / Double(min(image.width, image.height)) < 0.01)
        let tiff = p[kCGImagePropertyTIFFDictionary as String] as? [String: Any]
        #expect((tiff?[kCGImagePropertyTIFFModel as String] as? String)?.isEmpty == false, "camera model carried over")
    }
}
