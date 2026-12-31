import CoreServices
import Foundation

/// Tells when files change under some folders (FSEvents), a second or so
/// after: photos copied in by Finder, a sidecar written by another app.
/// The app's own writes are left out (it knows about those). Changes made
/// by another computer on a network volume aren't reported by macOS;
/// those are found by checking the folders.
public final class FolderWatcher {
    private var stream: FSEventStreamRef?
    private let latency: TimeInterval
    private let queue: DispatchQueue
    /// Called on `queue` with the changed paths (files and folders).
    private let onChange: ([String]) -> Void
    public private(set) var watched: [String] = []

    public init(latency: TimeInterval = 1, queue: DispatchQueue = .main, onChange: @escaping ([String]) -> Void) {
        self.latency = latency
        self.queue = queue
        self.onChange = onChange
    }

    deinit { stop() }

    /// Watches these folders and everything under them, in place of any
    /// watched before.
    public func watch(_ folders: [URL]) {
        let paths = folders.map { $0.resolvingSymlinksInPath().path }
        guard paths != watched || stream == nil else { return }
        stop()
        watched = paths
        guard !paths.isEmpty else { return }
        var context = FSEventStreamContext(version: 0, info: Unmanaged.passUnretained(self).toOpaque(),
                                           retain: nil, release: nil, copyDescription: nil)
        let callback: FSEventStreamCallback = { _, info, count, paths, _, _ in
            guard let info else { return }
            let watcher = Unmanaged<FolderWatcher>.fromOpaque(info).takeUnretainedValue()
            let changed = (unsafeBitCast(paths, to: NSArray.self) as? [String]) ?? []
            if !changed.isEmpty { watcher.onChange(Array(changed.prefix(count))) }
        }
        let flags = kFSEventStreamCreateFlagUseCFTypes | kFSEventStreamCreateFlagFileEvents
            | kFSEventStreamCreateFlagIgnoreSelf | kFSEventStreamCreateFlagWatchRoot
        guard let created = FSEventStreamCreate(nil, callback, &context, paths as CFArray,
                                                FSEventStreamEventId(kFSEventStreamEventIdSinceNow), latency,
                                                FSEventStreamCreateFlags(flags))
        else { return }
        FSEventStreamSetDispatchQueue(created, queue)
        FSEventStreamStart(created)
        stream = created
    }

    public func stop() {
        guard let stream else { return }
        FSEventStreamStop(stream)
        FSEventStreamInvalidate(stream)
        FSEventStreamRelease(stream)
        self.stream = nil
        watched = []
    }

    /// Whether a changed path is something the app shows: not inside a
    /// hidden file or folder (".DS_Store", an import's ".importing" file).
    public static func isVisible(_ path: String) -> Bool {
        !path.split(separator: "/").contains { $0.hasPrefix(".") }
    }

    /// Whether `path` is in `folder` (directly, unless `recursive`) or is the folder.
    public static func path(_ path: String, isIn folder: String, recursive: Bool) -> Bool {
        let p = path.lowercased(), f = folder.lowercased()
        if p == f { return true }
        let base = f.hasSuffix("/") ? f : f + "/"
        guard p.hasPrefix(base) else { return false }
        return recursive || !p.dropFirst(base.count).contains("/")
    }
}
