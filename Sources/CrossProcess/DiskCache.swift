import CoreGraphics
import CryptoKit
import Foundation
import ImageIO

/// Thumbnails kept on disk between launches, in ~/Library/Caches: the
/// camera's embedded previews and renders of edited photos. Reading a
/// preview out of a raw on a slow disk or a NAS, or rendering an edited
/// photo from its raw, then happens once per photo, not once per launch.
///
/// Everything here can be rebuilt, so it can be purged at any time. Past
/// the size limit, the files used longest ago go first. Entries are keyed
/// by the photo's path, size and modification date (and, for an edited
/// photo, its edits and the pipeline version), so a changed file or edit
/// misses rather than showing something stale.
final class DiskCache: @unchecked Sendable {
    static let shared = DiskCache()

    static let limitKey = "cacheLimitBytes"
    /// Decimal gigabytes, as Finder counts them.
    static let gigabyte = 1_000_000_000
    static let defaultLimit = 10 * gigabyte
    static let limitChoices = [1, 2, 5, 10, 20, 50, 100].map { $0 * gigabyte }

    let folder: URL
    /// All file work happens here, one thing at a time.
    private let queue = DispatchQueue(label: "cross-process.disk-cache", qos: .utility)
    /// Bytes on disk as last counted plus what was written since; only
    /// touched on the queue.
    private var counted: Int?

    /// CROSSPROCESS_CACHE=<folder> keeps thumbnails there instead.
    static var standardFolder: URL {
        if let path = ProcessInfo.processInfo.environment["CROSSPROCESS_CACHE"], !path.isEmpty {
            return URL(fileURLWithPath: path, isDirectory: true)
        }
        return FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("cross-process/Thumbnails", isDirectory: true)
    }

    init(folder: URL = DiskCache.standardFolder) {
        self.folder = folder
        UserDefaults.standard.register(defaults: [Self.limitKey: Self.defaultLimit])
    }

    var limit: Int {
        get { UserDefaults.standard.integer(forKey: Self.limitKey) }
        set {
            UserDefaults.standard.set(newValue, forKey: Self.limitKey)
            queue.async { self.trimIfNeeded() }
        }
    }

    // MARK: - Keys

    /// The photo as it is on disk now: a changed file gets a new key.
    /// The photo's path, and for a virtual copy's renders which copy: the
    /// camera's preview is the same for all of them, renders are not.
    static func path(of url: URL, variant: String) -> String {
        let path = url.standardizedFileURL.path
        guard variant != "preview", let number = url.virtualCopy else { return path }
        return path + "#copy-\(number)"
    }

    static func key(for url: URL, variant: String) -> String? {
        guard let values = try? url.resourceValues(forKeys: [.fileSizeKey, .contentModificationDateKey]),
              let size = values.fileSize, let modified = values.contentModificationDate else { return nil }
        let identity = "\(path(of: url, variant: variant))|\(size)|\(modified.timeIntervalSinceReferenceDate)|\(variant)"
        return SHA256.hash(data: Data(identity.utf8)).prefix(16).map { String(format: "%02x", $0) }.joined()
    }

    /// By the photo's path alone: where the key it was last stored under is
    /// kept, so its thumbnail still shows while the photo can't be read (on
    /// a volume that isn't connected), when its size and date can't be.
    private func pointer(for url: URL, variant: String) -> URL {
        let identity = "\(Self.path(of: url, variant: variant))|\(variant)"
        let name = SHA256.hash(data: Data(identity.utf8)).prefix(16).map { String(format: "%02x", $0) }.joined()
        return folder.appendingPathComponent("paths", isDirectory: true)
            .appendingPathComponent(String(name.prefix(2)), isDirectory: true)
            .appendingPathComponent(name + ".key", isDirectory: false)
    }

    private func file(for key: String) -> URL {
        // Two levels, so no folder holds more than a few thousand files.
        folder.appendingPathComponent(String(key.prefix(2)), isDirectory: true)
            .appendingPathComponent(key + ".jpg", isDirectory: false)
    }

    // MARK: - Reading and writing

    /// The cached image, if there is one. Safe from any thread.
    func image(for key: String) -> CGImage? {
        let url = file(for: key)
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil),
              let image = CGImageSourceCreateImageAtIndex(source, 0, [kCGImageSourceShouldCacheImmediately: true] as CFDictionary)
        else { return nil }
        // Used now: it goes last when trimming.
        queue.async { try? FileManager.default.setAttributes([.modificationDate: Date()], ofItemAtPath: url.path) }
        return image
    }

    /// Notes that `url`'s image for `variant` is the one under `key` now,
    /// in the background (written only when it changed).
    func remember(_ key: String, for url: URL, variant: String) {
        queue.async {
            let file = self.pointer(for: url, variant: variant)
            if let known = try? String(contentsOf: file, encoding: .utf8), known == key { return }
            try? FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            try? Data(key.utf8).write(to: file, options: .atomic)
        }
    }

    /// The image last stored for `url` and `variant`, found by its path:
    /// for a photo that can't be read now. Safe from any thread.
    func lastImage(for url: URL, variant: String) -> CGImage? {
        guard let key = try? String(contentsOf: pointer(for: url, variant: variant), encoding: .utf8),
              !key.isEmpty, !key.contains("/") else { return nil }
        return image(for: key)
    }

    /// Writes in the background, then trims if over the limit.
    func store(_ image: CGImage, for key: String) {
        queue.async {
            let url = self.file(for: key)
            let data = NSMutableData()
            guard let destination = CGImageDestinationCreateWithData(data, "public.jpeg" as CFString, 1, nil) else { return }
            CGImageDestinationAddImage(destination, image, [kCGImageDestinationLossyCompressionQuality: 0.85] as CFDictionary)
            guard CGImageDestinationFinalize(destination) else { return }
            do {
                try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
                try (data as Data).write(to: url, options: .atomic)
            } catch {
                DevelopModel.log("cache write failed: \(error.localizedDescription)")
                return
            }
            if self.counted != nil { self.counted! += data.length }
            self.trimIfNeeded()
        }
    }

    // MARK: - Size, limit and purge

    /// Bytes on disk, counted afresh.
    func size() async -> Int {
        await withCheckedContinuation { done in
            queue.async {
                let total = self.entries().reduce(0) { $0 + $1.bytes }
                self.counted = total
                done.resume(returning: total)
            }
        }
    }

    /// Deletes every cached file.
    func purge() async {
        await withCheckedContinuation { (done: CheckedContinuation<Void, Never>) in
            queue.async {
                try? FileManager.default.removeItem(at: self.folder)
                self.counted = 0
                done.resume()
            }
        }
    }

    /// At launch: counts what is there and trims to the limit.
    func start() {
        queue.async { self.trimIfNeeded() }
    }

    private struct Entry { let url: URL; let bytes: Int; let used: Date }

    private func entries() -> [Entry] {
        let keys: [URLResourceKey] = [.isRegularFileKey, .totalFileAllocatedSizeKey, .contentModificationDateKey]
        guard let walk = FileManager.default.enumerator(at: folder, includingPropertiesForKeys: keys) else { return [] }
        var result: [Entry] = []
        for case let url as URL in walk {
            guard let v = try? url.resourceValues(forKeys: Set(keys)), v.isRegularFile == true else { continue }
            result.append(Entry(url: url, bytes: v.totalFileAllocatedSize ?? 0, used: v.contentModificationDate ?? .distantPast))
        }
        return result
    }

    /// Over the limit, deletes the files used longest ago until the cache
    /// is down to 90% of it, so it is not trimmed again on the next write.
    private func trimIfNeeded() {
        if counted == nil { counted = entries().reduce(0) { $0 + $1.bytes } }
        let limit = self.limit
        guard let total = counted, total > limit else { return }
        var remaining = total
        for entry in entries().sorted(by: { $0.used < $1.used }) {
            guard remaining > limit / 10 * 9 else { break }
            if (try? FileManager.default.removeItem(at: entry.url)) != nil { remaining -= entry.bytes }
        }
        counted = remaining
        DevelopModel.log("cache trimmed from \(total / 1_000_000) MB to \(remaining / 1_000_000) MB")
    }
}
