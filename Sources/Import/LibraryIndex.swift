import Foundation

/// The photos already in a library, by size, for finding a card's photos
/// there whatever their name or folder: renamed under other settings, moved
/// by hand, or put there by another app. Building it lists the library
/// without reading any file; only a photo whose size matches one on the
/// card is opened, to compare the two.
public struct LibraryIndex: Sendable {
    public let root: URL
    /// Relative paths of the library's photos, by byte size.
    private var bySize: [Int64: [String]] = [:]
    public private(set) var count = 0

    /// Lists `root`, skipping hidden files and packages.
    public init(root: URL, isCancelled: () -> Bool = { false }) {
        self.root = root.standardizedFileURL
        let keys: [URLResourceKey] = [.isRegularFileKey, .fileSizeKey]
        guard let walker = FileManager.default.enumerator(at: self.root, includingPropertiesForKeys: keys,
                                                          options: [.skipsHiddenFiles, .skipsPackageDescendants])
        else { return }
        let photos = ImportScanner.rawExtensions.union(ImportScanner.jpegExtensions)
        let prefix = self.root.path.hasSuffix("/") ? self.root.path : self.root.path + "/"
        for case let url as URL in walker {
            if isCancelled() { break }
            guard photos.contains(url.pathExtension.lowercased()), !url.lastPathComponent.hasPrefix("._"),
                  let values = try? url.resourceValues(forKeys: Set(keys)), values.isRegularFile == true,
                  let size = values.fileSize, size > 0
            else { continue }
            let path = url.standardizedFileURL.path
            guard path.hasPrefix(prefix) else { continue }
            bySize[Int64(size), default: []].append(String(path.dropFirst(prefix.count)))
            count += 1
        }
    }

    /// Where a copy of this file already is, relative to the root: a photo
    /// of the same size, kind, and the same first and last 256 KB. A raw's
    /// first bytes hold its EXIF (capture time to the second, shutter
    /// count), so two different photos never pass.
    /// `ends` reads those bytes of a candidate that isn't a file on this
    /// Mac (a camera's): `endRanges` says which.
    public func copy(of candidate: ImportCandidate, ends: ((ImportCandidate) -> Data?)? = nil) -> String? {
        guard let paths = bySize[candidate.size] else { return nil }
        let ext = candidate.source.pathExtension.lowercased()
        guard let original = ends.map({ $0(candidate) }) ?? Self.ends(of: candidate.source, size: candidate.size)
        else { return nil }
        for path in paths where (path as NSString).pathExtension.lowercased() == ext {
            let url = root.appendingPathComponent(path, isDirectory: false)
            if url.standardizedFileURL == candidate.source.standardizedFileURL { return path }
            if Self.ends(of: url, size: candidate.size) == original { return path }
        }
        return nil
    }

    public static let sample = 256 << 10

    /// The byte ranges `ends` reads, as (offset, length): the first and
    /// last `sample` bytes, or the whole of a smaller file.
    public static func endRanges(size: Int64) -> [(offset: Int64, length: Int64)] {
        let sample = Int64(sample)
        if size > sample * 2 { return [(0, sample), (size - sample, sample)] }
        return [(0, size)]
    }

    /// The first and last `sample` bytes (all of a smaller file).
    static func ends(of url: URL, size: Int64) -> Data? {
        guard let handle = try? FileHandle(forReadingFrom: url) else { return nil }
        defer { try? handle.close() }
        guard var data = try? handle.read(upToCount: sample) else { return nil }
        if size > Int64(sample) * 2 {
            guard (try? handle.seek(toOffset: UInt64(size) - UInt64(sample))) != nil,
                  let tail = try? handle.read(upToCount: sample) else { return nil }
            data.append(tail)
        } else if let rest = try? handle.readToEnd() {
            data.append(rest)
        }
        return data
    }
}
