import Foundation

/// What the sidebar knows about the library's folders, kept between
/// launches: each folder's subfolders and how many raws it holds, with the
/// folder's modification date when it was listed.
///
/// A folder's date changes whenever something is added to it, removed from
/// it or renamed in it (not when a file in it is edited). So checking for
/// changes is one date read per folder, and only folders whose date moved
/// are listed again: a library of 100,000 photos in 2,000 folders shows its
/// counts at once, then costs 2,000 small reads to confirm.
public struct FolderIndex: Codable, Sendable, Equatable {
    public struct Entry: Codable, Sendable, Equatable {
        /// The folder's modification date when it was listed.
        public var modified: Date
        /// Subfolder names, sorted as Finder sorts them.
        public var subfolders: [String]
        /// Raw file names directly in the folder, sorted as Finder sorts them.
        public var photos: [String]
        /// When each photo arrived in the folder (seconds since 2001), in
        /// `photos` order; -1 where the disk doesn't say.
        public var added: [Double]
        /// Lowercased stems of the photos with an XMP sidecar.
        public var xmp: [String]
        /// Lowercased raw names whose edit sidecar holds edits, with the
        /// sidecar's date (seconds since 2001).
        public var edits: [String: Double]
        /// Edit sidecars holding none (a photo reset to as shot), by date, so
        /// they aren't read again while unchanged.
        public var resets: [String: Double]
        /// Each XMP sidecar's date when its edits were last read, by
        /// lowercased stem, so an unchanged one isn't read again.
        public var xmpChecked: [String: Double]?
        /// The rating in each XMP sidecar, by lowercased stem, as
        /// `FolderIndex.code(_:)` gives it; unrated ones are left out. nil
        /// in an entry saved before ratings were kept: the next check lists
        /// that folder again (when it has XMPs) to fill them in.
        public var ratings: [String: Int]?

        public var raws: Int { photos.count }

        public init(modified: Date, subfolders: [String] = [], photos: [String] = [], added: [Double] = [],
                    xmp: [String] = [], edits: [String: Double] = [:], resets: [String: Double] = [:],
                    xmpChecked: [String: Double]? = nil, ratings: [String: Int]? = nil) {
            self.xmpChecked = xmpChecked
            self.ratings = ratings
            self.modified = modified
            self.subfolders = subfolders
            self.photos = photos
            self.added = added.count == photos.count ? added : Array(repeating: -1, count: photos.count)
            self.xmp = xmp
            self.edits = edits
            self.resets = resets
        }
    }

    /// Bumped when what an entry holds changes; an index saved by another
    /// format is dropped and built again.
    public static let format = 3
    public var format = FolderIndex.format

    /// By full path, without a trailing slash.
    public var folders: [String: Entry] = [:]

    public init(folders: [String: Entry] = [:]) { self.folders = folders }

    /// CROSSPROCESS_FOLDER_INDEX=<file> uses another file.
    public static var standardURL: URL {
        if let path = ProcessInfo.processInfo.environment["CROSSPROCESS_FOLDER_INDEX"], !path.isEmpty {
            return URL(fileURLWithPath: path)
        }
        return URL.applicationSupportDirectory.appendingPathComponent("cross-process/folder-index.json")
    }

    /// Empty when nothing is saved yet or the file can't be read; it is only
    /// a head start, and the next check rebuilds it.
    public static func load(from url: URL = standardURL) -> FolderIndex {
        guard let data = try? Data(contentsOf: url),
              let index = try? JSONDecoder().decode(FolderIndex.self, from: data),
              index.format == format else { return FolderIndex() }
        return index
    }

    public func save(to url: URL = standardURL) throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try JSONEncoder().encode(self).write(to: url, options: .atomic)
    }

    public static func key(_ url: URL) -> String {
        let path = url.standardizedFileURL.path
        return path.count > 1 && path.hasSuffix("/") ? String(path.dropLast()) : path
    }

    // MARK: Reading the disk

    /// A folder's modification date; nil when it isn't there (or isn't a folder).
    public static func modified(_ folder: URL) -> Date? {
        guard let values = try? folder.resourceValues(forKeys: [.contentModificationDateKey, .isDirectoryKey]),
              values.isDirectory == true else { return nil }
        return values.contentModificationDate
    }

    /// Lists one folder: its raws (non-empty regular files with one of
    /// `extensions`), when each arrived, which have XMP and edit sidecars,
    /// and its subfolders. Hidden items and packages are left out, as the
    /// folder scan leaves them out. An edit sidecar is read (to see whether
    /// it holds edits) only when `previous` doesn't already know it at the
    /// same date. nil when the folder can't be read.
    public static func list(_ folder: URL, extensions: Set<String>, previous: Entry? = nil) -> Entry? {
        // The date first: a change while listing then shows as a change next time.
        guard let modified = modified(folder) else { return nil }
        let keys: [URLResourceKey] = [.isDirectoryKey, .isPackageKey, .isRegularFileKey, .fileSizeKey,
                                      .addedToDirectoryDateKey, .creationDateKey, .contentModificationDateKey]
        guard let items = try? FileManager.default.contentsOfDirectory(
            at: folder, includingPropertiesForKeys: keys, options: [.skipsHiddenFiles]) else { return nil }
        var photos: [(name: String, added: Double)] = []
        var subfolders: [String] = []
        var xmp: [String] = []
        var edits: [String: Double] = [:], resets: [String: Double] = [:]
        // Edits in XMP sidecars, which win over an older .edit.json.
        var xmpEdits: [String: Double] = [:], xmpResets: [String: Double] = [:], checked: [String: Double] = [:]
        var ratings: [String: Int] = [:]
        for item in items {
            let values = try? item.resourceValues(forKeys: Set(keys))
            let name = item.lastPathComponent
            let lower = name.lowercased()
            if values?.isDirectory == true {
                if values?.isPackage != true { subfolders.append(name) }
            } else if lower.hasSuffix(".edit.json") {
                let raw = String(lower.dropLast(".edit.json".count))
                let date = values?.contentModificationDate?.timeIntervalSinceReferenceDate ?? 0
                if previous?.edits[raw] == date {
                    edits[raw] = date
                } else if previous?.resets[raw] == date {
                    resets[raw] = date
                } else {
                    let rawURL = folder.appendingPathComponent(String(name.dropLast(".edit.json".count)), isDirectory: false)
                    let holdsEdits = (try? SidecarStore.read(for: rawURL))
                        .map { $0?.document.holdsEdits ?? false } ?? false
                    if holdsEdits { edits[raw] = date } else { resets[raw] = date }
                }
            } else if item.pathExtension.lowercased() == "xmp" {
                let stem = String(lower.dropLast(4))
                xmp.append(stem)
                let date = values?.contentModificationDate?.timeIntervalSinceReferenceDate ?? 0
                func ofThisStem(_ key: String) -> Bool { (key as NSString).deletingPathExtension == stem }
                if let previous, let known = previous.ratings, previous.xmpChecked?[stem] == date {
                    for (key, d) in previous.edits where ofThisStem(key) { xmpEdits[key] = d }
                    for (key, d) in previous.resets where ofThisStem(key) { xmpResets[key] = d }
                    if let r = known[stem] { ratings[stem] = r }
                    checked[stem] = date
                } else if let data = try? Data(contentsOf: item) {
                    // One read for both: on a network volume each read counts.
                    let rating = code(XMPSidecar.rating(in: data))
                    if rating != 0 { ratings[stem] = rating }
                    if let documents = SidecarStore.documents(inXMPData: data) {
                        for (ext, document) in documents {
                            if document.holdsEdits { xmpEdits[stem + "." + ext] = date }
                            else { xmpResets[stem + "." + ext] = date }
                        }
                        checked[stem] = date
                    }
                }
            } else if extensions.contains(item.pathExtension.lowercased()),
                      values?.isRegularFile == true, (values?.fileSize ?? 0) > 0 {
                let added = values?.addedToDirectoryDate ?? values?.creationDate
                photos.append((name, added?.timeIntervalSinceReferenceDate ?? -1))
            }
        }
        subfolders.sort { $0.localizedStandardCompare($1) == .orderedAscending }
        let shown = Set(PairedJPEG.withoutPaired(photos.map(\.name)))
        photos = photos.filter { shown.contains($0.name) }
        photos.sort { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
        for key in Set(xmpEdits.keys).union(xmpResets.keys) {
            edits[key] = xmpEdits[key]
            resets[key] = xmpResets[key]
        }
        return Entry(modified: modified, subfolders: subfolders, photos: photos.map(\.name),
                     added: photos.map(\.added), xmp: xmp.sorted(), edits: edits, resets: resets,
                     xmpChecked: checked.isEmpty ? nil : checked, ratings: ratings)
    }

    // MARK: Ratings

    /// A rating as the index keeps it: the stars, plus 10 for a pick; -1 a
    /// reject; 0 unrated.
    public static func code(_ rating: PhotoRating) -> Int {
        rating.flag == .reject ? -1 : rating.stars + (rating.flag == .pick ? 10 : 0)
    }

    public static func rating(_ code: Int) -> PhotoRating {
        if code < 0 { return PhotoRating(flag: .reject) }
        return PhotoRating(stars: code % 10, flag: code >= 10 ? .pick : .none)
    }

    // MARK: Counts

    /// Every indexed folder's raws, its own and its subfolders', all the way
    /// down. A subfolder not listed yet counts as none until it is.
    public func totals() -> [String: Int] {
        var totals: [String: Int] = [:]
        totals.reserveCapacity(folders.count)
        func total(_ path: String, depth: Int) -> Int {
            if let known = totals[path] { return known }
            guard let entry = folders[path], depth < 512 else { return 0 }
            var sum = entry.raws
            for name in entry.subfolders { sum += total(path + "/" + name, depth: depth + 1) }
            totals[path] = sum
            return sum
        }
        for path in folders.keys { _ = total(path, depth: 0) }
        return totals
    }

    // MARK: Photos

    /// A photo as the index knows it.
    public struct Photo: Sendable, Equatable {
        public var url: URL
        /// When it arrived in its folder.
        public var added: Date?
        public var hasXMP: Bool
        public var hasEditSidecar: Bool
        /// When its edit sidecar was written, if it holds edits.
        public var edited: Date?
        /// Its rating, from its XMP; nil when the index hasn't read its
        /// folder's ratings yet.
        public var rating: PhotoRating?
    }

    /// The photos in `folder`, and in its subfolders when `recursive`,
    /// sorted by folder and then by name as the folder scan sorts them. nil
    /// when a folder there hasn't been indexed yet.
    public func photos(in folder: URL, recursive: Bool) -> [Photo]? {
        var found: [(path: String, entry: Entry)] = []
        var stack = [Self.key(folder)]
        while let path = stack.popLast() {
            guard let entry = folders[path] else { return nil }
            found.append((path, entry))
            if recursive { stack += entry.subfolders.map { path + "/" + $0 } }
        }
        found.sort { $0.path.localizedStandardCompare($1.path) == .orderedAscending }
        var photos: [Photo] = []
        for (path, entry) in found {
            let dir = URL(fileURLWithPath: path, isDirectory: true)
            // isDirectory: false throughout: without it, making each URL
            // asks the disk whether it's a folder, and on a network volume
            // tens of thousands of those hung the app.
            let xmp = Set(entry.xmp)
            let ratings = entry.ratings
            for (i, name) in entry.photos.enumerated() {
                let lower = name.lowercased()
                let stem = (lower as NSString).deletingPathExtension
                let added = entry.added[i]
                photos.append(Photo(url: dir.appendingPathComponent(name, isDirectory: false),
                                    added: added >= 0 ? Date(timeIntervalSinceReferenceDate: added) : nil,
                                    hasXMP: xmp.contains(stem),
                                    hasEditSidecar: entry.edits[lower] != nil || entry.resets[lower] != nil,
                                    edited: entry.edits[lower].map(Date.init(timeIntervalSinceReferenceDate:)),
                                    rating: ratings.map { known in known[stem].map(Self.rating) ?? .unrated }))
            }
        }
        return photos
    }

    /// Every photo under the roots; nil until all of them are indexed.
    public func photos(under roots: [URL]) -> [Photo]? {
        var all: [Photo] = []
        for root in roots {
            guard let photos = photos(in: root, recursive: true) else { return nil }
            all += photos
        }
        return all
    }

    /// Indexed folders under none of the roots (a folder taken out of the sidebar).
    public func outside(_ roots: [URL]) -> Set<String> {
        let keys = roots.map(Self.key)
        return Set(folders.keys.filter { path in
            !keys.contains { path == $0 || path.hasPrefix($0 == "/" ? "/" : $0 + "/") }
        })
    }

    // MARK: Keeping up with the app's own writes

    /// After the app writes or removes a photo's edit sidecar: whether it
    /// now holds edits. The folder's date has moved too, so the next check
    /// lists it again anyway; this keeps the index right until then.
    public mutating func noteEdits(of raw: URL, edited: Bool, at date: Date = Date()) {
        let path = Self.key(raw.deletingLastPathComponent())
        guard folders[path] != nil else { return }
        let name = raw.lastPathComponent.lowercased()
        folders[path]?.edits[name] = edited ? date.timeIntervalSinceReferenceDate : nil
        folders[path]?.resets[name] = edited ? nil : date.timeIntervalSinceReferenceDate
    }

    /// After the app writes a photo's XMP sidecar.
    public mutating func noteXMP(of raw: URL) {
        let path = Self.key(raw.deletingLastPathComponent())
        let stem = raw.deletingPathExtension().lastPathComponent.lowercased()
        guard let entry = folders[path], !entry.xmp.contains(stem) else { return }
        folders[path]?.xmp.append(stem)
    }

    /// After the app writes a photo's rating into its XMP sidecar.
    public mutating func noteRating(_ rating: PhotoRating, of raw: URL) {
        noteXMP(of: raw)
        let path = Self.key(raw.deletingLastPathComponent())
        guard folders[path]?.ratings != nil else { return }
        let stem = raw.deletingPathExtension().lastPathComponent.lowercased()
        let code = Self.code(rating)
        folders[path]?.ratings?[stem] = code == 0 ? nil : code
    }

    /// After the app moves photos (and their sidecars) to the Trash: out of
    /// their folders' entries, so a listing from the index before the next
    /// check doesn't show them. An XMP stem stays while a photo still uses it.
    public mutating func noteRemoved(_ photos: [URL]) {
        for (folder, gone) in Dictionary(grouping: photos, by: { Self.key($0.deletingLastPathComponent()) }) {
            guard var entry = folders[folder] else { continue }
            let names = Set(gone.map { $0.lastPathComponent.lowercased() })
            var kept: [String] = [], added: [Double] = []
            for (i, name) in entry.photos.enumerated() where !names.contains(name.lowercased()) {
                kept.append(name)
                if i < entry.added.count { added.append(entry.added[i]) }
            }
            entry.photos = kept
            entry.added = added.count == kept.count ? added : []
            for name in names {
                entry.edits[name] = nil
                entry.resets[name] = nil
            }
            let stems = Set(kept.map { ($0 as NSString).deletingPathExtension.lowercased() })
            for stem in Set(gone.map { $0.deletingPathExtension().lastPathComponent.lowercased() }) where !stems.contains(stem) {
                entry.xmp.removeAll { $0 == stem }
                entry.xmpChecked?[stem] = nil
                entry.ratings?[stem] = nil
            }
            folders[folder] = entry
        }
    }

    // MARK: Checking for changes

    public struct Change: Sendable {
        /// Folders listed again (new, or their date moved) and their new entries.
        public var listed: [String: Entry] = [:]
        /// Folders gone since (deleted, moved, or no longer under a root).
        public var removed: Set<String> = []
        public var isEmpty: Bool { listed.isEmpty && removed.isEmpty }

        public init(listed: [String: Entry] = [:], removed: Set<String> = []) {
            self.listed = listed
            self.removed = removed
        }
    }

    public mutating func apply(_ change: Change) {
        for (path, entry) in change.listed { folders[path] = entry }
        for path in change.removed { folders[path] = nil }
    }

    public struct CheckResult: Sendable {
        public var folders = 0
        public var relisted = 0
        public var removed = 0
        public var cancelled = false
        /// Roots that couldn't be read (a disk or network volume not
        /// connected, or the folder moved): what the index knows of them is
        /// kept, not reported removed.
        public var unreachable: [String] = []
    }

    /// Walks every folder under `roots`, reading each one's date and listing
    /// those that are new or have changed since `index` was made. `report`
    /// gets the changes in batches as the walk goes (every `interval`
    /// seconds and at the end), off the caller's thread if it calls this off
    /// the main thread. Folders the walk doesn't reach are reported removed,
    /// unless it was cancelled; folders outside the roots are left alone
    /// (see `outside(_:)`), and so are those under a root that can't be read
    /// at all: a volume that isn't connected keeps its index until it is.
    public static func check(roots: [URL], against index: FolderIndex, extensions: Set<String>,
                             interval: TimeInterval = 0.25,
                             cancelled: () -> Bool = { false },
                             progress: ((Int) -> Void)? = nil,
                             report: (Change) -> Void) -> CheckResult {
        var result = CheckResult()
        var visited = Set<String>()     // walked
        var seen = Set<String>()        // walked and still there
        var pending = Change()
        var lastReport = Date()
        var stack = roots.map(key).reversed() as [String]
        while let path = stack.popLast() {
            if cancelled() {
                if !pending.isEmpty { report(pending) }
                result.cancelled = true
                return result
            }
            guard visited.insert(path).inserted else { continue }
            let url = URL(fileURLWithPath: path, isDirectory: true)
            guard let date = modified(url) else {
                if roots.contains(where: { key($0) == path }) { result.unreachable.append(path) }
                continue        // gone: removed below, unless it's a root
            }
            seen.insert(path)
            result.folders += 1
            var entry = index.folders[path]
            // An entry from before ratings were kept is listed again once.
            let ratingsMissing = entry.map { !$0.xmp.isEmpty && $0.ratings == nil } ?? false
            if entry?.modified != date || ratingsMissing {
                entry = list(url, extensions: extensions, previous: entry)
                if let entry {
                    pending.listed[path] = entry
                    result.relisted += 1
                }
            }
            for name in (entry?.subfolders ?? []).reversed() { stack.append(path + "/" + name) }
            if Date().timeIntervalSince(lastReport) >= interval {
                progress?(result.folders)
                if !pending.isEmpty { report(pending) }
                pending = Change()
                lastReport = Date()
            }
        }
        // Only folders under the roots walked: a check of one folder leaves the rest alone.
        // A root read again now: a volume unplugged during the walk keeps its index too.
        for root in roots.map(key) where !result.unreachable.contains(root)
            && modified(URL(fileURLWithPath: root, isDirectory: true)) == nil {
            result.unreachable.append(root)
        }
        let walked = roots.map(key).filter { !result.unreachable.contains($0) }
        pending.removed = Set(index.folders.keys.filter { path in
            walked.contains { path == $0 || path.hasPrefix($0 == "/" ? "/" : $0 + "/") }
        }).subtracting(seen)
        result.removed = pending.removed.count
        if !pending.isEmpty { report(pending) }
        return result
    }
}

/// A camera's raw + JPEG pair is one photo, the raw, as Lightroom shows it
/// by default: a JPEG with a raw of the same name beside it is left out.
public enum PairedJPEG {
    public static let extensions: Set<String> = ["jpg", "jpeg"]

    static func isJPEG(_ name: String) -> Bool {
        extensions.contains((name as NSString).pathExtension.lowercased())
    }

    static func stem(_ path: String) -> String { (path as NSString).deletingPathExtension.lowercased() }

    /// File names (or paths) without the JPEGs that have a raw.
    public static func withoutPaired(_ names: [String]) -> [String] {
        let raws = Set(names.filter { !isJPEG($0) }.map(stem))
        guard !raws.isEmpty else { return names }
        return names.filter { !isJPEG($0) || !raws.contains(stem($0)) }
    }

    public static func withoutPaired(_ urls: [URL]) -> [URL] {
        let raws = Set(urls.filter { !isJPEG($0.path) }.map { stem($0.path) })
        guard !raws.isEmpty else { return urls }
        return urls.filter { !isJPEG($0.path) || !raws.contains(stem($0.path)) }
    }
}
