import Foundation

/// The looks saved in the app: each a copy of a converted look folder, kept
/// in the app's own folder on this Mac (Application Support), so a look
/// stays available after the folder it was added from moves or goes. Never
/// part of the app or its source: looks are the user's own files.
///
/// Each look's folder is named after the look, so adding a look again
/// (an updated conversion, say) replaces it in place, and photos whose edits
/// name it find it at the same path.
public struct LookLibrary: Sendable {
    public let folder: URL

    public init(folder: URL) {
        self.folder = folder.standardizedFileURL
    }

    /// ~/Library/Application Support/cross-process/Looks
    public static var standard: LookLibrary {
        LookLibrary(folder: FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("cross-process/Looks", isDirectory: true))
    }

    /// Every saved look that loads, by name. One that no longer loads is
    /// left out rather than stopping the rest.
    public func looks() -> [Look] {
        let folders = (try? FileManager.default.contentsOfDirectory(
            at: folder, includingPropertiesForKeys: [.isDirectoryKey], options: [.skipsHiddenFiles])) ?? []
        return folders
            .filter { (try? $0.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true }
            .compactMap { try? Look.load(folder: $0) }
            .sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }

    /// What's in the folder, cheaply: each look folder's name and the
    /// modification dates of it and its files. It changes when a look is
    /// added, removed, renamed or edited in Finder, so the app re-reads
    /// the looks only then.
    public func signature() -> String {
        let fm = FileManager.default
        let keys: [URLResourceKey] = [.isDirectoryKey, .contentModificationDateKey]
        func stamp(_ url: URL) -> String {
            let date = (try? url.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate
            return "\(url.lastPathComponent)@\(date?.timeIntervalSinceReferenceDate ?? 0)"
        }
        let folders = ((try? fm.contentsOfDirectory(at: folder, includingPropertiesForKeys: keys,
                                                    options: [.skipsHiddenFiles])) ?? [])
            .filter { (try? $0.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true }
            .sorted { $0.lastPathComponent < $1.lastPathComponent }
        return folders.map { look in
            let files = ((try? fm.contentsOfDirectory(at: look, includingPropertiesForKeys: keys,
                                                      options: [.skipsHiddenFiles])) ?? [])
                .sorted { $0.lastPathComponent < $1.lastPathComponent }
            return ([stamp(look)] + files.map(stamp)).joined(separator: ",")
        }.joined(separator: "\n")
    }

    /// The look folders in a folder someone picked: the folder itself if
    /// it holds a look, or else the look folders directly inside it (a
    /// converted pack).
    public static func lookFolders(in url: URL) -> [URL] {
        let fm = FileManager.default
        if fm.fileExists(atPath: url.appendingPathComponent("preset.json").path) { return [url] }
        let inside = (try? fm.contentsOfDirectory(at: url, includingPropertiesForKeys: [.isDirectoryKey],
                                                  options: [.skipsHiddenFiles])) ?? []
        return inside
            .filter { fm.fileExists(atPath: $0.appendingPathComponent("preset.json").path) }
            .sorted { $0.lastPathComponent.localizedStandardCompare($1.lastPathComponent) == .orderedAscending }
    }

    /// Looks named for a stock and an exposure, "Stock +1EV Lab", group
    /// under the stock: ("Stock", "+1EV Lab"). Nil for other names.
    public static func family(of name: String) -> (family: String, variant: String)? {
        guard let match = name.firstMatch(of: /^(.+?)\s+([+\-\x{2212}]?\d+(?:\.\d+)?\s?EV\b.*)$/.ignoresCase())
        else { return nil }
        return (String(match.1), String(match.2))
    }

    public func contains(_ look: Look) -> Bool {
        guard let parent = look.folder?.deletingLastPathComponent() else { return false }
        return parent.resolvingSymlinksInPath().path == folder.resolvingSymlinksInPath().path
    }

    /// Checks that the folder is a look, copies its files in, and returns
    /// the saved copy. A saved look of the same name is replaced.
    @discardableResult
    public func add(from source: URL) throws -> Look {
        let original = try Look.load(folder: source)
        if contains(original) { return original }
        let fm = FileManager.default
        try fm.createDirectory(at: folder, withIntermediateDirectories: true)
        let destination = folder.appendingPathComponent(Self.folderName(for: original.name), isDirectory: true)

        // Built beside the old copy, then swapped in, so a failed copy
        // leaves the old one as it was.
        let staging = folder.appendingPathComponent(".adding-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: staging, withIntermediateDirectories: false)
        do {
            // The look's own files only: what sits at the top of its folder.
            for file in try fm.contentsOfDirectory(at: source, includingPropertiesForKeys: [.isRegularFileKey],
                                                   options: [.skipsHiddenFiles])
            where (try? file.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true {
                try fm.copyItem(at: file, to: staging.appendingPathComponent(file.lastPathComponent))
            }
            if fm.fileExists(atPath: destination.path) {
                _ = try fm.replaceItemAt(destination, withItemAt: staging)
            } else {
                try fm.moveItem(at: staging, to: destination)
            }
        } catch {
            try? fm.removeItem(at: staging)
            throw error
        }
        return try Look.load(folder: destination)
    }

    /// The profiles (see `ProfileConversion`) in what someone picked: the
    /// file itself, or those anywhere inside a folder, in Finder's order.
    public static func profiles(in url: URL) -> [URL] {
        var isFolder: ObjCBool = false
        guard FileManager.default.fileExists(atPath: url.path, isDirectory: &isFolder) else { return [] }
        guard isFolder.boolValue else { return ProfileConversion.isProfile(url) ? [url] : [] }
        guard let walk = FileManager.default.enumerator(at: url, includingPropertiesForKeys: [.isRegularFileKey],
                                                        options: [.skipsHiddenFiles, .skipsPackageDescendants])
        else { return [] }
        var found: [URL] = []
        for case let file as URL in walk where ProfileConversion.isProfile(file) { found.append(file) }
        return found.sorted { $0.path.localizedStandardCompare($1.path) == .orderedAscending }
    }

    /// Converts a profile made for another editor into a look and saves it
    /// as `add` does: one of the same name is replaced.
    @discardableResult
    public func addProfile(_ xmp: URL) throws -> (look: Look, notes: [String]) {
        let scratch = FileManager.default.temporaryDirectory
            .appendingPathComponent("cross-process-profile-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: scratch) }
        let (made, converted) = try ProfileConversion.convert(xmp, into: scratch)
        return (try add(from: made), converted.notes)
    }

    /// Takes a saved look out of the app: to the Trash, so it can be put
    /// back. Looks outside the library are not touched.
    public func remove(_ look: Look, toTrash: Bool = true) throws {
        guard contains(look), let url = look.folder else { return }
        if toTrash {
            try FileManager.default.trashItem(at: url, resultingItemURL: nil)
        } else {
            try FileManager.default.removeItem(at: url)
        }
    }

    /// The look's name as a folder name: no slashes or colons, not hidden.
    static func folderName(for name: String) -> String {
        let cleaned = name
            .replacingOccurrences(of: "/", with: "-")
            .replacingOccurrences(of: ":", with: "-")
            .trimmingCharacters(in: .whitespacesAndNewlines.union(CharacterSet(charactersIn: ".")))
        return cleaned.isEmpty ? "Look" : cleaned
    }
}
