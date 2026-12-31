import Foundation
import ImageIO

/// Where photos come from: a memory card (any mounted volume with a DCIM
/// folder), a folder you choose, or a camera over USB (ImageCaptureCore),
/// whose photos aren't files on this Mac: their URLs are `cameraScheme`
/// ones, read through the camera.
public struct ImportSource: Identifiable, Hashable, Sendable {
    public enum Kind: Hashable, Sendable { case card, folder, camera }

    public static let cameraScheme = "cp-camera"

    /// A camera's photo, by the camera's id and its path on the camera.
    public static func cameraFile(camera: String, path: String) -> URL {
        var parts = URLComponents()
        parts.scheme = cameraScheme
        parts.host = camera.lowercased()
        parts.path = path.hasPrefix("/") ? path : "/" + path
        return parts.url ?? URL(string: "\(cameraScheme)://\(camera.lowercased())/")!
    }

    /// A camera, as a source.
    public static func camera(id: String, name: String) -> ImportSource {
        ImportSource(url: cameraFile(camera: id, path: "/"), name: name, kind: .camera)
    }

    public var id: URL { url }
    public var url: URL
    public var name: String
    public var kind: Kind

    public init(url: URL, name: String, kind: Kind) {
        self.url = url
        self.name = name
        self.kind = kind
    }

    /// Mounted volumes that look like camera cards.
    public static func cards() -> [ImportSource] {
        let keys: [URLResourceKey] = [.volumeNameKey, .volumeIsRemovableKey, .volumeIsEjectableKey]
        let volumes = FileManager.default.mountedVolumeURLs(includingResourceValuesForKeys: keys,
                                                            options: [.skipHiddenVolumes]) ?? []
        return volumes.compactMap { volume in
            var isDirectory: ObjCBool = false
            let dcim = volume.appendingPathComponent("DCIM")
            guard FileManager.default.fileExists(atPath: dcim.path, isDirectory: &isDirectory), isDirectory.boolValue
            else { return nil }
            let name = (try? volume.resourceValues(forKeys: [.volumeNameKey]).volumeName) ?? volume.lastPathComponent
            return ImportSource(url: volume, name: name, kind: .card)
        }
    }
}

public enum ImportScanner {
    public static let rawExtensions: Set<String> = ["nef", "nrw", "raf", "dng", "cr2", "cr3", "arw", "orf", "rw2"]
    public static let jpegExtensions: Set<String> = ["jpg", "jpeg"]

    /// Every photo under `root`, reading only file headers. Skips hidden
    /// files and the ._ files macOS leaves on exFAT cards.
    public static func scan(_ root: URL, includeJPEGs: Bool,
                            isCancelled: () -> Bool = { false }) -> [ImportCandidate] {
        let keys: [URLResourceKey] = [.isRegularFileKey, .fileSizeKey, .contentModificationDateKey]
        guard let walker = FileManager.default.enumerator(at: root, includingPropertiesForKeys: keys,
                                                          options: [.skipsHiddenFiles, .skipsPackageDescendants])
        else { return [] }
        var out: [ImportCandidate] = []
        for case let url as URL in walker {
            if isCancelled() { break }
            let ext = url.pathExtension.lowercased()
            let isRaw = rawExtensions.contains(ext)
            guard isRaw || (includeJPEGs && jpegExtensions.contains(ext)),
                  !url.lastPathComponent.hasPrefix("._"),
                  let values = try? url.resourceValues(forKeys: Set(keys)), values.isRegularFile == true,
                  let size = values.fileSize, size > 0
            else { continue }
            out.append(ImportCandidate(source: url, size: Int64(size), captureTime: captureTime(url),
                                       fileTime: CaptureTime(values.contentModificationDate ?? Date()), isRaw: isRaw))
        }
        return out
    }

    /// DateTimeOriginal from the file's EXIF, without decoding the image.
    public static func captureTime(_ url: URL) -> CaptureTime? {
        guard let source = CGImageSourceCreateWithURL(url as CFURL, [kCGImageSourceShouldCache: false] as CFDictionary),
              let props = CGImageSourceCopyPropertiesAtIndex(source, 0, [kCGImageSourceShouldCache: false] as CFDictionary)
                as? [CFString: Any]
        else { return nil }
        let exif = props[kCGImagePropertyExifDictionary] as? [CFString: Any]
        let tiff = props[kCGImagePropertyTIFFDictionary] as? [CFString: Any]
        let text = exif?[kCGImagePropertyExifDateTimeOriginal] as? String
            ?? exif?[kCGImagePropertyExifDateTimeDigitized] as? String
            ?? tiff?[kCGImagePropertyTIFFDateTime] as? String
        return text.flatMap(CaptureTime.init(exif:))
    }
}
