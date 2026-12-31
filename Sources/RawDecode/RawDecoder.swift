import CLibRaw
import Foundation

/// Output color spaces for LibRaw's baseline decode. All are linear.
public enum RawColorSpace: String, Sendable, CaseIterable {
    case rec2020
    case displayP3
    case sRGB

    var cpValue: cp_color_space {
        switch self {
        case .rec2020: CP_SPACE_REC2020
        case .displayP3: CP_SPACE_DISPLAY_P3
        case .sRGB: CP_SPACE_SRGB
        }
    }
}

public struct RawMetadata: Sendable, Equatable {
    public var make: String
    public var model: String
    public var lens: String
    public var iso: Float
    public var shutterSeconds: Float
    public var aperture: Float
    public var focalLengthMillimeters: Float
    /// Camera clock time. Cameras store local time with no zone, and LibRaw
    /// converts it using this Mac's time zone; apply the import clock offset
    /// before filing.
    public var captureDate: Date?
    public var rawWidth: Int
    /// The visible image in sensor orientation, and how to turn it upright
    /// (an EXIF orientation: 1, 3, 6 or 8); 0 and 1 when unknown.
    public var imageWidth = 0
    public var imageHeight = 0
    public var exifOrientation = 1
    public var rawHeight: Int
    public var cameraWhiteBalance: [Float]

    public init(make: String = "", model: String = "", lens: String = "", iso: Float = 0,
                shutterSeconds: Float = 0, aperture: Float = 0, focalLengthMillimeters: Float = 0,
                captureDate: Date? = nil, rawWidth: Int = 0, rawHeight: Int = 0,
                cameraWhiteBalance: [Float] = []) {
        self.make = make
        self.model = model
        self.lens = lens
        self.iso = iso
        self.shutterSeconds = shutterSeconds
        self.aperture = aperture
        self.focalLengthMillimeters = focalLengthMillimeters
        self.captureDate = captureDate
        self.rawWidth = rawWidth
        self.rawHeight = rawHeight
        self.cameraWhiteBalance = cameraWhiteBalance
    }
}

/// Linear RGB, 16 bits per channel, interleaved.
public struct LinearImage: Sendable {
    public var width: Int
    public var height: Int
    public var colorSpace: RawColorSpace
    public var pixels: [UInt16]
    public var metadata: RawMetadata
}

public enum RawDecodeError: Error, CustomStringConvertible {
    case unreadable(URL, any Error)
    case libraw(code: Int32, message: String)

    public var description: String {
        switch self {
        case .unreadable(let url, let error):
            "Could not read \(url.path): \(error.localizedDescription)"
        case .libraw(let code, let message):
            "LibRaw error \(code): \(message)"
        }
    }
}

extension RawDecodeError {
    /// Why the raw can't be edited, for the person looking at it: nil when
    /// the file itself couldn't be read (a disk or permissions problem, not
    /// the raw's).
    public var reasonCantEdit: String? {
        switch self {
        case .unreadable:
            return nil
        case .libraw(let code, let message):
            switch code {
            case -2: return "Its raw format isn't supported yet."
            case -100008, -100009: return "The file looks damaged or incomplete."
            case -100007: return "There wasn't enough memory to decode it."
            case -100012: return "It's larger than the raw decoder can handle."
            case -1 where message.contains("Bayer"):
                return "Only Bayer and X-Trans raws can be edited; this one is another kind."
            default:
                return "The raw decoder couldn't read it (\(message.isEmpty ? "error \(code)" : message))."
            }
        }
    }
}

public enum RawDecoder {
    /// Reads a whole raw file in one sequential read. Network shares handle one
    /// large read far better than the many small seeks a decoder makes, so the
    /// decoder always works from memory.
    public static func load(_ url: URL) throws -> Data {
        do {
            return try Data(contentsOf: url)
        } catch {
            throw RawDecodeError.unreadable(url, error)
        }
    }

    public static func metadata(of data: Data) throws -> RawMetadata {
        var meta = cp_metadata()
        let rc = data.withUnsafeBytes { bytes in
            cp_read_metadata(bytes.baseAddress, bytes.count, &meta)
        }
        guard rc == 0 else {
            throw RawDecodeError.libraw(code: rc, message: "could not read metadata")
        }
        return RawMetadata(meta)
    }

    /// LibRaw's own demosaic and color conversion with as-shot white balance,
    /// no brightening and clipped highlights. A reference baseline for the
    /// Metal pipeline, not the app's renderer.
    public static func decodeLinear(
        _ data: Data,
        colorSpace: RawColorSpace = .rec2020,
        halfSize: Bool = false
    ) throws -> LinearImage {
        var image = cp_image()
        var error = [CChar](repeating: 0, count: 256)
        let rc = data.withUnsafeBytes { bytes in
            cp_decode_linear(bytes.baseAddress, bytes.count, colorSpace.cpValue,
                             halfSize ? 1 : 0, &image, &error, error.count)
        }
        guard rc == 0, let base = image.pixels else {
            let message = String(decoding: error.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }, as: UTF8.self)
            throw RawDecodeError.libraw(code: rc, message: message)
        }
        defer { cp_image_free(&image) }
        let count = Int(image.width) * Int(image.height) * 3
        let pixels = Array(UnsafeBufferPointer(start: base, count: count))
        return LinearImage(
            width: Int(image.width),
            height: Int(image.height),
            colorSpace: colorSpace,
            pixels: pixels,
            metadata: RawMetadata(image.metadata)
        )
    }
}

extension RawMetadata {
    init(_ m: cp_metadata) {
        func string<T>(_ tuple: T) -> String {
            withUnsafeBytes(of: tuple) { raw in
                String(decoding: raw.prefix { $0 != 0 }, as: UTF8.self)
            }
        }
        make = string(m.make)
        model = string(m.model)
        lens = string(m.lens)
        iso = m.iso
        shutterSeconds = m.shutter_seconds
        aperture = m.aperture
        focalLengthMillimeters = m.focal_length_mm
        captureDate = m.timestamp > 0 ? Date(timeIntervalSince1970: TimeInterval(m.timestamp)) : nil
        rawWidth = Int(m.raw_width)
        rawHeight = Int(m.raw_height)
        imageWidth = Int(m.width)
        imageHeight = Int(m.height)
        exifOrientation = (RawOrientation(rawValue: Int(m.flip)) ?? .up).exifValue
        cameraWhiteBalance = [m.camera_wb.0, m.camera_wb.1, m.camera_wb.2, m.camera_wb.3]
    }
}
