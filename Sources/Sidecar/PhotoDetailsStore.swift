import Foundation
import ImageIO

/// Photo details (when taken, camera, lens, ISO, focal length) by file path,
/// read from each file's header once and kept between launches, so the
/// filter can go by them without reading a library again. Raws don't change
/// in place; a photo renamed or moved is read again at its new path.
public struct PhotoDetailsStore: Codable, Sendable, Equatable {
    public static let format = 1
    public var format = PhotoDetailsStore.format
    public var details: [String: PhotoDetails] = [:]

    public init(details: [String: PhotoDetails] = [:]) { self.details = details }

    /// CROSSPROCESS_PHOTO_DETAILS=<file> uses another file.
    public static var standardURL: URL {
        if let path = ProcessInfo.processInfo.environment["CROSSPROCESS_PHOTO_DETAILS"], !path.isEmpty {
            return URL(fileURLWithPath: path)
        }
        return URL.cachesDirectory.appendingPathComponent("cross-process/photo-details.json")
    }

    /// Empty when nothing is saved yet or the file can't be read: it's a
    /// cache, filled again as photos are filtered.
    public static func load(from url: URL = standardURL) -> PhotoDetailsStore {
        guard let data = try? Data(contentsOf: url),
              let store = try? JSONDecoder().decode(PhotoDetailsStore.self, from: data),
              store.format == format else { return PhotoDetailsStore() }
        return store
    }

    public func save(to url: URL = standardURL) throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try JSONEncoder().encode(self).write(to: url, options: .atomic)
    }

    /// A photo's key: its file's path (a virtual copy shares its photo's),
    /// as the folder listing gives it. Not standardized: that costs several
    /// times as much, done for every photo of a large library at each change.
    public static func key(_ url: URL) -> String { url.originalPhoto.path }

    /// Reads the header's details; empty details (not nil) when the file
    /// has none, so it isn't read again. nil only when it can't be opened.
    public static func read(_ url: URL) -> PhotoDetails? {
        let file = url.originalPhoto
        let options = [kCGImageSourceShouldCache: false] as CFDictionary
        guard let source = CGImageSourceCreateWithURL(file as CFURL, options) else { return nil }
        guard let props = CGImageSourceCopyPropertiesAtIndex(source, 0, options) as? [CFString: Any] else {
            return PhotoDetails()
        }
        return details(from: props)
    }

    /// The details in a file's image properties.
    public static func details(from props: [CFString: Any]) -> PhotoDetails {
        let exif = props[kCGImagePropertyExifDictionary] as? [CFString: Any] ?? [:]
        let aux = props[kCGImagePropertyExifAuxDictionary] as? [CFString: Any] ?? [:]
        let tiff = props[kCGImagePropertyTIFFDictionary] as? [CFString: Any] ?? [:]
        let taken = (exif[kCGImagePropertyExifDateTimeOriginal] as? String
            ?? exif[kCGImagePropertyExifDateTimeDigitized] as? String
            ?? tiff[kCGImagePropertyTIFFDateTime] as? String).flatMap(date(exif:))
        let make = (tiff[kCGImagePropertyTIFFMake] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let model = (tiff[kCGImagePropertyTIFFModel] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let lens = (exif[kCGImagePropertyExifLensModel] as? String ?? aux[kCGImagePropertyExifAuxLensModel] as? String ?? "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let iso = (exif[kCGImagePropertyExifISOSpeedRatings] as? [NSNumber])?.first?.doubleValue ?? 0
        let focal = (exif[kCGImagePropertyExifFocalLength] as? NSNumber)?.doubleValue ?? 0
        return PhotoDetails(taken: taken, camera: cameraName(make: make, model: model), lens: lens, iso: iso, focalLength: focal)
    }

    /// Make and model without the make twice: "NIKON CORPORATION" and
    /// "NIKON Z 6_2" make "NIKON Z 6_2"; "FUJIFILM" and "X-T5", "FUJIFILM X-T5".
    public static func cameraName(make: String, model: String) -> String {
        guard !make.isEmpty else { return model }
        guard !model.isEmpty else { return make }
        let brand = make.split(separator: " ").first.map(String.init) ?? make
        return model.lowercased().hasPrefix(brand.lowercased()) ? model : make + " " + model
    }

    /// "2026:12:30 14:05:09", as the camera's clock had it, in the Mac's time zone.
    public static func date(exif text: String) -> Date? {
        let parts = text.split(whereSeparator: { ": ".contains($0) }).compactMap { Int($0) }
        guard parts.count >= 6, parts[0] > 1900 else { return nil }
        var c = DateComponents()
        (c.year, c.month, c.day, c.hour, c.minute, c.second) = (parts[0], parts[1], parts[2], parts[3], parts[4], parts[5])
        return Calendar.current.date(from: c)
    }
}
