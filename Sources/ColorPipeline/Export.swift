import CoreGraphics
import CoreImage
import Foundation
import ImageIO
import UniformTypeIdentifiers

/// How a photo is written out: the file type, colour space, quality, and size.
public struct ExportOptions: Codable, Sendable, Equatable {
    public enum Format: String, Codable, Sendable, CaseIterable {
        /// 8 bits a channel, compressed at `quality`.
        case jpeg
        /// 10 bits a channel, compressed at `quality`: about half a JPEG's size.
        case heic
        /// 16 bits a channel, LZW compressed: for further work elsewhere.
        case tiff

        public var fileExtension: String {
            switch self {
            case .jpeg: "jpg"
            case .heic: "heic"
            case .tiff: "tif"
            }
        }
        public var type: UTType {
            switch self {
            case .jpeg: .jpeg
            case .heic: .heic
            case .tiff: .tiff
            }
        }
        /// Whether `quality` applies.
        public var isLossy: Bool { self != .tiff }
    }

    /// The colours the file is in, and the profile embedded.
    public enum ColorSpace: String, Codable, Sendable, CaseIterable {
        /// The render's own: wider than sRGB, shown right by Apple devices
        /// and current browsers.
        case displayP3
        /// For the web and anywhere colour management can't be counted on:
        /// colours outside it are brought in smoothly.
        case sRGB

        public var cgName: CFString { self == .sRGB ? CGColorSpace.sRGB : CGColorSpace.displayP3 }
        public var name: String { self == .sRGB ? "sRGB" : "Display P3" }
    }

    public enum Size: String, Codable, Sendable, CaseIterable {
        case full
        case megapixels6
        case megapixels12
        /// The long edge at most `longEdge` pixels.
        case longEdge
    }

    /// How much of what the camera recorded goes into the file.
    public enum CameraData: String, Codable, Sendable, CaseIterable {
        /// Camera, lens, exposure, capture time and the rest, serial numbers included.
        case all
        /// The same without the body's and lens's serial numbers and the owner's name.
        case withoutSerials
        /// None of it (a copyright set in the camera stays).
        case none
    }

    public var format = Format.jpeg
    public var colorSpace = ColorSpace.displayP3
    /// 0...1, for JPEG and HEIC.
    public var quality = 0.9
    public var size = Size.full
    public var longEdge = 3000
    public var cameraData = CameraData.all
    /// The photo's stars, as `xmp:Rating`.
    public var includeRating = true
    /// Pick (`crossprocess:Pick`) or reject (`xmp:Rating` -1, the XMP convention).
    public var includeFlag = true
    /// Where the photo was taken (the GPS data), off unless chosen.
    public var includeLocation = false
    /// How the files are named.
    public var naming = ExportNaming()

    public init(format: Format = .jpeg, colorSpace: ColorSpace = .displayP3, quality: Double = 0.9, size: Size = .full, longEdge: Int = 3000,
                cameraData: CameraData = .all, includeRating: Bool = true, includeFlag: Bool = true,
                includeLocation: Bool = false, naming: ExportNaming = ExportNaming()) {
        self.format = format
        self.colorSpace = colorSpace
        self.quality = quality
        self.size = size
        self.longEdge = longEdge
        self.cameraData = cameraData
        self.includeRating = includeRating
        self.includeFlag = includeFlag
        self.includeLocation = includeLocation
        self.naming = naming
    }

    /// The output's size for a photo this big. Only ever smaller: a size
    /// larger than the photo leaves it at full size.
    public func outputSize(width: Int, height: Int) -> (width: Int, height: Int) {
        let scale: Double = switch size {
        case .full: 1
        case .megapixels6: (6_000_000 / Double(width * height)).squareRoot()
        case .megapixels12: (12_000_000 / Double(width * height)).squareRoot()
        case .longEdge: Double(max(1, longEdge)) / Double(max(width, height))
        }
        guard scale < 1 else { return (width, height) }
        return (max(1, Int((Double(width) * scale).rounded())), max(1, Int((Double(height) * scale).rounded())))
    }
}

/// A photo's rating and flag, for its export.
public struct ExportRating: Sendable, Equatable {
    public var stars: Int
    public var pick: Bool
    public var reject: Bool

    public init(stars: Int, pick: Bool = false, reject: Bool = false) {
        self.stars = stars
        self.pick = pick
        self.reject = reject
    }
}

public enum ImageExport {
    /// The app's XMP namespace, as the sidecars use it.
    public static let appNamespace = "http://ns.cross-process.org/xmp/1.0/"

    /// Fields naming the camera body, the lens or their owner.
    static let serialKeys: [String: Set<String>] = [
        kCGImagePropertyExifDictionary as String: [kCGImagePropertyExifBodySerialNumber as String,
                                                  kCGImagePropertyExifLensSerialNumber as String,
                                                  kCGImagePropertyExifCameraOwnerName as String],
        kCGImagePropertyExifAuxDictionary as String: [kCGImagePropertyExifAuxSerialNumber as String,
                                                     kCGImagePropertyExifAuxLensSerialNumber as String,
                                                     kCGImagePropertyExifAuxOwnerName as String],
    ]

    /// The raw's metadata as the options allow: camera data in full, without
    /// serial numbers or not at all; location only when chosen. The raw's
    /// own rating never comes along (the app's, if chosen, is written apart).
    public static func filtered(_ metadata: [String: Any], for options: ExportOptions) -> [String: Any] {
        var out = metadata
        if !options.includeLocation { out[kCGImagePropertyGPSDictionary as String] = nil }
        if var iptc = out[kCGImagePropertyIPTCDictionary as String] as? [String: Any] {
            iptc[kCGImagePropertyIPTCStarRating as String] = nil
            out[kCGImagePropertyIPTCDictionary as String] = iptc.isEmpty ? nil : iptc
        }
        switch options.cameraData {
        case .all:
            break
        case .withoutSerials:
            for (group, keys) in serialKeys {
                guard var dict = out[group] as? [String: Any] else { continue }
                for key in keys { dict[key] = nil }
                out[group] = dict
            }
        case .none:
            out[kCGImagePropertyExifDictionary as String] = nil
            out[kCGImagePropertyExifAuxDictionary as String] = nil
            let tiff = out[kCGImagePropertyTIFFDictionary as String] as? [String: Any] ?? [:]
            let copyright = tiff[kCGImagePropertyTIFFCopyright as String]
            out[kCGImagePropertyTIFFDictionary as String] = copyright.map { [kCGImagePropertyTIFFCopyright as String: $0] }
        }
        return out
    }

    /// The rating and flag as XMP, as the options allow; nil when there's
    /// nothing to write.
    static func ratingMetadata(_ rating: ExportRating?, options: ExportOptions) -> CGImageMetadata? {
        guard let rating else { return nil }
        var value: Int?
        if options.includeRating, rating.stars > 0, !rating.reject { value = rating.stars }
        if options.includeFlag, rating.reject { value = -1 }
        let pick = options.includeFlag && rating.pick
        guard value != nil || pick else { return nil }
        let metadata = CGImageMetadataCreateMutable()
        if let value {
            CGImageMetadataSetValueWithPath(metadata, nil, "xmp:Rating" as CFString, value as CFNumber)
        }
        if pick {
            CGImageMetadataRegisterNamespaceForPrefix(metadata, appNamespace as CFString, "crossprocess" as CFString, nil)
            CGImageMetadataSetValueWithPath(metadata, nil, "crossprocess:Pick" as CFString, "True" as CFString)
        }
        return metadata
    }
    public enum ExportError: Error, CustomStringConvertible {
        case couldNotEncode
        public var description: String { "the image could not be written" }
    }

    /// Writes an upright render to `url`: scaled to the options' size,
    /// in Display P3 or sRGB (the profile embedded), with `metadata` (the raw's
    /// EXIF, say) carried over. Atomic: a failed write leaves no file.
    /// `metadata` is filtered by the options (`filtered(_:for:)`), and the
    /// rating and flag written as XMP where they allow.
    public static func write(_ image: RenderedImage, options: ExportOptions, metadata raw: [String: Any] = [:],
                             rating: ExportRating? = nil, to url: URL) throws {
        let metadata = filtered(raw, for: options)
        guard let full = cgImage(image) else { throw ExportError.couldNotEncode }
        let size = options.outputSize(width: image.width, height: image.height)
        var output = size == (image.width, image.height) ? full : try scaled(full, to: size)
        if options.colorSpace == .sRGB {
            // Scaled first (in Display P3, linear light), then converted.
            guard let p3 = pixels(output), let srgb = cgImage(SRGBOutput.convert(p3), space: CGColorSpace.sRGB)
            else { throw ExportError.couldNotEncode }
            output = srgb
        }

        var properties = metadata
        properties[kCGImagePropertyOrientation as String] = 1   // the pixels are upright already
        var tiff = metadata[kCGImagePropertyTIFFDictionary as String] as? [String: Any] ?? [:]
        tiff[kCGImagePropertyTIFFOrientation as String] = 1
        if options.format == .tiff { tiff[kCGImagePropertyTIFFCompression as String] = 5 }   // LZW
        properties[kCGImagePropertyTIFFDictionary as String] = tiff
        var exif = metadata[kCGImagePropertyExifDictionary as String] as? [String: Any] ?? [:]
        exif[kCGImagePropertyExifPixelXDimension as String] = output.width
        exif[kCGImagePropertyExifPixelYDimension as String] = output.height
        properties[kCGImagePropertyExifDictionary as String] = exif
        if options.format.isLossy {
            properties[kCGImageDestinationLossyCompressionQuality as String] = min(1, max(0, options.quality))
        }

        let partial = url.deletingLastPathComponent()
            .appendingPathComponent(".\(url.lastPathComponent).\(UUID().uuidString).partial")
        guard let destination = CGImageDestinationCreateWithURL(
            partial as CFURL, options.format.type.identifier as CFString, 1, nil)
        else { throw ExportError.couldNotEncode }
        CGImageDestinationAddImage(destination, output, properties as CFDictionary)
        guard CGImageDestinationFinalize(destination) else {
            try? FileManager.default.removeItem(at: partial)
            throw ExportError.couldNotEncode
        }
        // The rating and flag go in as XMP, merged into the written file
        // without encoding the pixels again.
        if let xmp = ratingMetadata(rating, options: options) {
            do {
                try merge(xmp, into: partial, type: options.format.type)
            } catch {
                try? FileManager.default.removeItem(at: partial)
                throw error
            }
        }
        do {
            if FileManager.default.fileExists(atPath: url.path) {
                _ = try FileManager.default.replaceItemAt(url, withItemAt: partial)
            } else {
                try FileManager.default.moveItem(at: partial, to: url)
            }
        } catch {
            try? FileManager.default.removeItem(at: partial)
            throw error
        }
    }

    /// The raw's own metadata to carry into an export: EXIF, TIFF (camera,
    /// lens, capture time), GPS and the like, as ImageIO reads them.
    public static func metadata(ofRaw url: URL) -> [String: Any] {
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil),
              let all = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [String: Any] else { return [:] }
        let keep = [kCGImagePropertyExifDictionary, kCGImagePropertyTIFFDictionary, kCGImagePropertyGPSDictionary,
                    kCGImagePropertyExifAuxDictionary, kCGImagePropertyIPTCDictionary].map { $0 as String }
        return all.filter { keep.contains($0.key) }
    }

    static func merge(_ xmp: CGImageMetadata, into file: URL, type: UTType) throws {
        let merged = file.appendingPathExtension("xmp-merge")
        defer { try? FileManager.default.removeItem(at: merged) }
        guard let source = CGImageSourceCreateWithURL(file as CFURL, nil),
              let destination = CGImageDestinationCreateWithURL(merged as CFURL, type.identifier as CFString, 1, nil)
        else { throw ExportError.couldNotEncode }
        let options: [CFString: Any] = [kCGImageDestinationMetadata: xmp, kCGImageDestinationMergeMetadata: true]
        guard CGImageDestinationCopyImageSource(destination, source, options as CFDictionary, nil) else {
            throw ExportError.couldNotEncode
        }
        _ = try FileManager.default.replaceItemAt(file, withItemAt: merged)
    }

    static func cgImage(_ image: RenderedImage, space name: CFString = CGColorSpace.displayP3) -> CGImage? {
        guard let space = CGColorSpace(name: name),
              let provider = CGDataProvider(data: image.pixels.withUnsafeBufferPointer { Data(buffer: $0) } as CFData)
        else { return nil }
        return CGImage(width: image.width, height: image.height, bitsPerComponent: 16, bitsPerPixel: 48,
                       bytesPerRow: image.width * 6, space: space,
                       bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.none.rawValue
                                                | CGBitmapInfo.byteOrder16Little.rawValue),
                       provider: provider, decode: nil, shouldInterpolate: true, intent: .defaultIntent)
    }

    /// A 16-bit RGB image's pixels as they are (no colour conversion).
    static func pixels(_ image: CGImage) -> RenderedImage? {
        guard image.bitsPerComponent == 16, image.bitsPerPixel == 48,
              let data = image.dataProvider?.data as Data? else { return nil }
        let w = image.width, h = image.height, row = image.bytesPerRow
        var pixels = [UInt16](repeating: 0, count: w * h * 3)
        data.withUnsafeBytes { raw in
            for y in 0..<h {
                for x in 0..<(w * 3) {
                    pixels[y * w * 3 + x] = raw.loadUnaligned(fromByteOffset: y * row + x * 2, as: UInt16.self)
                }
            }
        }
        return RenderedImage(width: w, height: h, pixels: pixels, orientation: .up)
    }

    /// Lanczos, in linear light, to exactly this size; back as 16-bit RGB
    /// with no alpha, as the full-size render is.
    static func scaled(_ image: CGImage, to size: (width: Int, height: Int)) throws -> CGImage {
        guard let p3 = CGColorSpace(name: CGColorSpace.displayP3),
              let linear = CGColorSpace(name: CGColorSpace.extendedLinearDisplayP3) else { throw ExportError.couldNotEncode }
        let context = CIContext(options: [.workingColorSpace: linear, .workingFormat: CIFormat.RGBAh])
        let sx = Double(size.width) / Double(image.width), sy = Double(size.height) / Double(image.height)
        let filter = CIFilter(name: "CILanczosScaleTransform")!
        filter.setValue(CIImage(cgImage: image), forKey: kCIInputImageKey)
        filter.setValue(sy, forKey: kCIInputScaleKey)
        filter.setValue(sx / sy, forKey: kCIInputAspectRatioKey)
        guard let output = filter.outputImage else { throw ExportError.couldNotEncode }
        let (w, h) = size
        var rgba = [UInt16](repeating: 0, count: w * h * 4)
        rgba.withUnsafeMutableBytes { buffer in
            context.render(output, toBitmap: buffer.baseAddress!, rowBytes: w * 8,
                           bounds: CGRect(x: 0, y: 0, width: w, height: h), format: .RGBA16, colorSpace: p3)
        }
        var rgb = [UInt16](repeating: 0, count: w * h * 3)
        for i in 0..<(w * h) {
            rgb[i * 3] = rgba[i * 4]
            rgb[i * 3 + 1] = rgba[i * 4 + 1]
            rgb[i * 3 + 2] = rgba[i * 4 + 2]
        }
        guard let result = cgImage(RenderedImage(width: w, height: h, pixels: rgb, orientation: .up)) else {
            throw ExportError.couldNotEncode
        }
        return result
    }
}
