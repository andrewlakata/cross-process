import Foundation

/// A collection's photos that can't be shown, sorted by why: on a drive or
/// network volume that isn't connected (they come back when it is), or gone
/// from a disk that is there (moved, renamed or deleted).
public struct MissingPhotos: Equatable, Sendable {
    /// By volume name ("Archive Disk"), the paths on it.
    public var offline: [String: [String]] = [:]
    public var gone: [String] = []

    public init(offline: [String: [String]] = [:], gone: [String] = []) {
        self.offline = offline
        self.gone = gone
    }

    public var isEmpty: Bool { offline.isEmpty && gone.isEmpty }
    public var offlineCount: Int { offline.values.reduce(0) { $0 + $1.count } }

    /// Sorts the paths that `exists` says aren't there. A path under
    /// /Volumes/<name> whose volume `exists` says isn't there either is offline.
    public static func find(_ paths: [String], exists: (String) -> Bool) -> MissingPhotos {
        var out = MissingPhotos()
        var mounted: [String: Bool] = [:]
        for path in paths where !exists(path) {
            if let volume = volume(of: path) {
                let isMounted = mounted[volume] ?? exists("/Volumes/" + volume)
                mounted[volume] = isMounted
                if !isMounted { out.offline[volume, default: []].append(path); continue }
            }
            out.gone.append(path)
        }
        return out
    }

    /// "Archive Disk" for /Volumes/Archive Disk/2025/x.NEF; nil off /Volumes.
    public static func volume(of path: String) -> String? {
        let parts = path.split(separator: "/", omittingEmptySubsequences: true)
        guard parts.count >= 3, parts[0] == "Volumes" else { return nil }
        return String(parts[1])
    }

    /// Why a path that isn't there isn't: on a volume that isn't connected
    /// (it comes back when it is), or gone from a disk that is.
    public static func why(_ path: String, exists: (String) -> Bool) -> Unavailable {
        if let volume = volume(of: path), !exists("/Volumes/" + volume) { return .disconnected(volume: volume) }
        return .missing
    }

    /// What to tell the person, in a line: nil when nothing is missing.
    public var summary: String? {
        var parts: [String] = []
        if !offline.isEmpty {
            let n = offlineCount
            let names = offline.keys.sorted()
            let list = names.count == 1 ? names[0] : names.dropLast().joined(separator: ", ") + " and " + names.last!
            parts.append("\(n) photo\(n == 1 ? " is" : "s are") on \(list), which \(names.count == 1 ? "isn't" : "aren't") connected")
        }
        if !gone.isEmpty {
            parts.append("\(gone.count) photo\(gone.count == 1 ? "" : "s") can't be found")
        }
        guard !parts.isEmpty else { return nil }
        return parts.joined(separator: "; ") + "."
    }
}

/// A folder or photo the app knows of but can't reach.
public enum Unavailable: Equatable, Sendable {
    /// On a drive or network volume that isn't connected.
    case disconnected(volume: String)
    /// Moved, renamed or deleted.
    case missing

    /// A line for a tooltip or the loupe: `what` is "This folder", a file name…
    public func explain(_ what: String) -> String {
        switch self {
        case .disconnected(let volume): "\(what) is on “\(volume)”, which isn't connected."
        case .missing: "\(what) can't be found. It may have been moved, renamed or deleted."
        }
    }
}
