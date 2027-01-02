import CLibRaw
import Foundation

/// Image orientation, as stored by the camera.
public enum RawOrientation: Int, Sendable {
    case up = 0
    case upsideDown = 3
    case rotatedLeft = 5    // display needs 90° counterclockwise
    case rotatedRight = 6   // display needs 90° clockwise

    /// The matching EXIF / TIFF orientation tag value.
    public var exifValue: Int {
        switch self {
        case .up: 1
        case .upsideDown: 3
        case .rotatedLeft: 8
        case .rotatedRight: 6
        }
    }

    /// Quarter turns clockwise that show the image upright.
    public var quarterTurns: Int {
        switch self {
        case .up: 0
        case .rotatedRight: 1
        case .upsideDown: 2
        case .rotatedLeft: 3
        }
    }

    public init(quarterTurns: Int) {
        switch ((quarterTurns % 4) + 4) % 4 {
        case 1: self = .rotatedRight
        case 2: self = .upsideDown
        case 3: self = .rotatedLeft
        default: self = .up
        }
    }

    /// This orientation with `quarterTurns` more clockwise turns (negative
    /// for counterclockwise): the camera's orientation and a rotation chosen
    /// in the app, together.
    public func turned(by quarterTurns: Int) -> RawOrientation {
        RawOrientation(quarterTurns: self.quarterTurns + quarterTurns)
    }

    /// Whether width and height trade places.
    public var isSideways: Bool { self == .rotatedLeft || self == .rotatedRight }
}

/// Undemosaiced sensor data, Bayer or X-Trans, and the calibration needed
/// to develop it.
public struct RawSensorData: Sendable {
    public enum Channel: UInt8, Sendable { case red = 0, green = 1, blue = 2 }

    public var width: Int
    public var height: Int
    /// One value per photosite, row-major.
    public var photosites: [UInt16]
    /// Color of each position of the color filter's repeating tile, row-major:
    /// 4 for a Bayer sensor's 2x2 (top-left, top-right, bottom-left,
    /// bottom-right), 36 for an X-Trans sensor's 6x6.
    public var cfa: [Channel]
    /// Black level per tile position, same order as `cfa`.
    public var blackLevels: [Float]
    public var whiteLevel: Float
    /// As-shot white balance multipliers, R, G, B.
    public var cameraWhiteBalance: [Float]
    /// XYZ (D65) to camera RGB, row-major 3x3, or nil if the camera has none.
    public var xyzToCamera: [Float]?
    public var orientation: RawOrientation
    public var metadata: RawMetadata

    public init(width: Int, height: Int, photosites: [UInt16], cfa: [Channel],
                blackLevels: [Float], whiteLevel: Float, cameraWhiteBalance: [Float],
                xyzToCamera: [Float]?, orientation: RawOrientation = .up,
                metadata: RawMetadata) {
        precondition(photosites.count == width * height)
        precondition((cfa.count == 4 || cfa.count == 36) && blackLevels.count == cfa.count
                     && cameraWhiteBalance.count == 3)
        self.width = width
        self.height = height
        self.photosites = photosites
        self.cfa = cfa
        self.blackLevels = blackLevels
        self.whiteLevel = whiteLevel
        self.cameraWhiteBalance = cameraWhiteBalance
        self.xyzToCamera = xyzToCamera
        self.orientation = orientation
        self.metadata = metadata
    }

    /// The side of the color filter's repeating tile: 2, or 6 for X-Trans.
    public var patternSize: Int { cfa.count == 36 ? 6 : 2 }

    public var isXTrans: Bool { cfa.count == 36 }

    /// Where the photosite at (x, y) falls in the tile, an index into `cfa`
    /// and `blackLevels`.
    public func patternIndex(x: Int, y: Int) -> Int {
        let n = patternSize
        return (y % n) * n + x % n
    }
}

extension RawDecoder {
    /// Unpacks the sensor data without demosaicing, for the color pipeline,
    /// with its hot pixels filled in.
    public static func sensorData(_ data: Data) throws -> RawSensorData {
        var raw = cp_raw()
        var error = [CChar](repeating: 0, count: 256)
        let rc = data.withUnsafeBytes { bytes in
            cp_unpack_raw(bytes.baseAddress, bytes.count, &raw, &error, error.count)
        }
        guard rc == 0, let base = raw.data else {
            let message = String(decoding: error.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }, as: UTF8.self)
            throw RawDecodeError.libraw(code: rc, message: message)
        }
        defer { cp_raw_free(&raw) }

        let count = Int(raw.width) * Int(raw.height)
        let positions = Int(raw.pattern_size * raw.pattern_size)
        let cfa = withUnsafeBytes(of: raw.cfa) { Array($0.prefix(positions)) }
            .map { RawSensorData.Channel(rawValue: $0)! }
        let black = withUnsafeBytes(of: raw.black) { Array($0.bindMemory(to: Float.self).prefix(positions)) }
        let m = raw.xyz_to_camera
        let matrix: [Float] = [m.0.0, m.0.1, m.0.2, m.1.0, m.1.1, m.1.2, m.2.0, m.2.1, m.2.2]
        var sensor = RawSensorData(
            width: Int(raw.width),
            height: Int(raw.height),
            photosites: Array(UnsafeBufferPointer(start: base, count: count)),
            cfa: cfa,
            blackLevels: black,
            whiteLevel: raw.white,
            cameraWhiteBalance: [raw.camera_wb.0, raw.camera_wb.1, raw.camera_wb.2],
            xyzToCamera: raw.has_matrix != 0 ? matrix : nil,
            orientation: RawOrientation(rawValue: Int(raw.flip)) ?? .up,
            metadata: RawMetadata(raw.metadata)
        )
        sensor.repairHotPixels()
        return sensor
    }
}

/// What a raw's header gives without unpacking the photosites: the photo's
/// details and its as-shot white balance.
public struct RawHeader: Sendable {
    public var cameraWhiteBalance: [Float]
    public var xyzToCamera: [Float]?
    public var metadata: RawMetadata
}

extension RawDecoder {
    /// Reads only as much of the file as the header needs, trying the first
    /// megabyte, then more, then the whole file: on a network share this is
    /// a small fraction of opening the photo.
    public static func header(of url: URL) throws -> RawHeader {
        let handle: FileHandle
        do { handle = try FileHandle(forReadingFrom: url) } catch { throw RawDecodeError.unreadable(url, error) }
        defer { try? handle.close() }
        var data = Data()
        var lastError: Error = RawDecodeError.libraw(code: -1, message: "empty file")
        for size in [1 << 20, 8 << 20, Int.max] {
            do {
                if let more = try handle.read(upToCount: size == .max ? .max : size - data.count) { data.append(more) }
            } catch {
                throw RawDecodeError.unreadable(url, error)
            }
            do { return try header(of: data) } catch { lastError = error }
            // The whole file was read already: more will not help.
            if data.count < size { break }
        }
        throw lastError
    }

    public static func header(of data: Data) throws -> RawHeader {
        var header = cp_header()
        let rc = data.withUnsafeBytes { bytes in cp_read_header(bytes.baseAddress, bytes.count, &header) }
        guard rc == 0 else { throw RawDecodeError.libraw(code: rc, message: "could not read the header") }
        let m = header.xyz_to_camera
        let matrix: [Float] = [m.0.0, m.0.1, m.0.2, m.1.0, m.1.1, m.1.2, m.2.0, m.2.1, m.2.2]
        return RawHeader(cameraWhiteBalance: [header.camera_wb.0, header.camera_wb.1, header.camera_wb.2],
                         xyzToCamera: header.has_matrix != 0 ? matrix : nil,
                         metadata: RawMetadata(header.metadata))
    }
}
