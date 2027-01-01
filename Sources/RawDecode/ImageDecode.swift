import CoreGraphics
import Foundation
import ImageIO

/// A finished image (a JPEG), decoded for the pipeline: upright, linear
/// Rec. 2020 (the pipeline's working space), half floats, RGBA.
public struct DisplayImage: Sendable {
    public var width: Int
    public var height: Int
    /// width × height × 4 half floats, row-major; alpha is 1.
    public var pixels: [Float16]
    public var metadata: RawMetadata
}

/// JPEGs (and the other formats ImageIO reads), as opposed to raws.
public enum ImageDecoder {
    public static let extensions: Set<String> = ["jpg", "jpeg"]

    public static func isImage(_ url: URL) -> Bool { extensions.contains(url.pathExtension.lowercased()) }

    /// The whole image, turned upright by its EXIF orientation (so it needs
    /// no orientation of its own), in linear Rec. 2020. Its own color space
    /// (sRGB, Display P3, Adobe RGB…) is converted; none means sRGB.
    /// The longest side a decoded image keeps: the largest texture Metal
    /// allows. A bigger one (a stitched panorama) is scaled down to it;
    /// asked for more, Metal stops the app.
    public static let maxEdge = 16384

    public static func decode(_ url: URL) throws -> DisplayImage {
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil),
              let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let w = properties[kCGImagePropertyPixelWidth] as? Int,
              let h = properties[kCGImagePropertyPixelHeight] as? Int
        else { throw RawDecodeError.unreadable(url, CocoaError(.fileReadCorruptFile)) }
        // A "thumbnail" at full size is ImageIO's way to get the image upright.
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: min(max(w, h), maxEdge),
            kCGImageSourceShouldCacheImmediately: true,
        ]
        guard let image = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) else {
            throw RawDecodeError.unreadable(url, CocoaError(.fileReadCorruptFile))
        }
        guard var decoded = Self.image(from: image) else {
            throw RawDecodeError.unreadable(url, CocoaError(.featureUnsupported))
        }
        var metadata = Self.metadata(properties)
        metadata.imageWidth = decoded.width
        metadata.imageHeight = decoded.height
        metadata.exifOrientation = 1
        decoded.metadata = metadata
        return decoded
    }

    /// An image already decoded (a thumbnail, say), in linear Rec. 2020.
    public static func image(from image: CGImage) -> DisplayImage? {
        let width = image.width, height = image.height
        var pixels = [Float16](repeating: 0, count: width * height * 4)
        let drawn = pixels.withUnsafeMutableBytes { buffer -> Bool in
            guard let space = CGColorSpace(name: CGColorSpace.extendedLinearITUR_2020),
                  let context = CGContext(
                    data: buffer.baseAddress, width: width, height: height, bitsPerComponent: 16,
                    bytesPerRow: width * 8, space: space,
                    bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue
                        | CGBitmapInfo.floatComponents.rawValue | CGBitmapInfo.byteOrder16Little.rawValue)
            else { return false }
            context.interpolationQuality = .none
            context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
            return true
        }
        guard drawn else { return nil }
        for i in stride(from: 3, to: pixels.count, by: 4) { pixels[i] = 1 }
        return DisplayImage(width: width, height: height, pixels: pixels, metadata: RawMetadata())
    }

    /// The photo's details from its EXIF, without decoding the image; white
    /// balance is the image's own, so no camera multipliers or matrix.
    public static func header(of url: URL) throws -> RawHeader {
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil),
              let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any]
        else { throw RawDecodeError.unreadable(url, CocoaError(.fileReadCorruptFile)) }
        var metadata = Self.metadata(properties)
        // Upright, as decode delivers it.
        let w = properties[kCGImagePropertyPixelWidth] as? Int ?? 0
        let h = properties[kCGImagePropertyPixelHeight] as? Int ?? 0
        let turned = [5, 6, 7, 8].contains(properties[kCGImagePropertyOrientation] as? Int ?? 1)
        metadata.imageWidth = turned ? h : w
        metadata.imageHeight = turned ? w : h
        return RawHeader(cameraWhiteBalance: [1, 1, 1], xyzToCamera: nil, metadata: metadata)
    }

    static func metadata(_ p: [CFString: Any]) -> RawMetadata {
        let tiff = p[kCGImagePropertyTIFFDictionary] as? [CFString: Any] ?? [:]
        let exif = p[kCGImagePropertyExifDictionary] as? [CFString: Any] ?? [:]
        let aux = p[kCGImagePropertyExifAuxDictionary] as? [CFString: Any] ?? [:]
        func number(_ v: Any?) -> Float { (v as? NSNumber)?.floatValue ?? 0 }
        let iso = (exif[kCGImagePropertyExifISOSpeedRatings] as? [NSNumber])?.first?.floatValue ?? 0
        var date: Date?
        if let text = exif[kCGImagePropertyExifDateTimeOriginal] as? String ?? tiff[kCGImagePropertyTIFFDateTime] as? String {
            let f = DateFormatter()
            f.locale = Locale(identifier: "en_US_POSIX")
            f.dateFormat = "yyyy:MM:dd HH:mm:ss"
            date = f.date(from: text)
        }
        let lens = exif[kCGImagePropertyExifLensModel] as? String ?? aux[kCGImagePropertyExifAuxLensModel] as? String ?? ""
        return RawMetadata(
            make: (tiff[kCGImagePropertyTIFFMake] as? String ?? "").trimmingCharacters(in: .whitespaces),
            model: (tiff[kCGImagePropertyTIFFModel] as? String ?? "").trimmingCharacters(in: .whitespaces),
            lens: lens, iso: iso, shutterSeconds: number(exif[kCGImagePropertyExifExposureTime]),
            aperture: number(exif[kCGImagePropertyExifFNumber]),
            focalLengthMillimeters: number(exif[kCGImagePropertyExifFocalLength]), captureDate: date,
            rawWidth: p[kCGImagePropertyPixelWidth] as? Int ?? 0, rawHeight: p[kCGImagePropertyPixelHeight] as? Int ?? 0)
    }
}

extension RawSensorData {
    /// A stand-in for a finished image: its size and details, no photosites.
    /// A develop session made from a JPEG keeps one as its `info`.
    public init(describing image: DisplayImage) {
        width = image.width
        height = image.height
        photosites = []
        cfa = [.red, .green, .green, .blue]
        blackLevels = [0, 0, 0, 0]
        whiteLevel = 1
        cameraWhiteBalance = [1, 1, 1]
        xyzToCamera = nil
        orientation = .up
        metadata = image.metadata
    }
}
