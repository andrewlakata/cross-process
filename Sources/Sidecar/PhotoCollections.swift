import Foundation

/// A collection of photos chosen by hand, which can hold other collections.
/// A photo can be in any number of collections; the raw stays where it is.
public struct PhotoCollection: Codable, Sendable, Equatable, Identifiable {
    public var id: UUID
    public var name: String
    /// Full paths of the raws, in the order they were added. Shown in the
    /// order they were taken (`PhotoCollections.chronological`).
    public var paths: [String]
    public var children: [PhotoCollection]

    public init(id: UUID = UUID(), name: String, paths: [String] = [], children: [PhotoCollection] = []) {
        self.id = id
        self.name = name
        self.paths = paths
        self.children = children
    }

    /// This collection's photos and, nested or not, its collections' photos,
    /// each once.
    public var allPaths: [String] {
        var seen = Set<String>()
        var out: [String] = []
        func walk(_ c: PhotoCollection) {
            for p in c.paths where seen.insert(p).inserted { out.append(p) }
            c.children.forEach(walk)
        }
        walk(self)
        return out
    }

    /// Children, as a disclosure list wants them: nil when there are none.
    public var childList: [PhotoCollection]? { children.isEmpty ? nil : children }
}

/// Every collection, as a tree. Stored with the app's support files, not in
/// the library: collections cross folders, and a sidecar describes one photo.
public struct PhotoCollections: Codable, Sendable, Equatable {
    public var top: [PhotoCollection] = []
    /// When each photo in a collection was taken, by path, as sortable text
    /// ("20261226140322", the camera's clock): read once, so a collection
    /// on a network volume opens in order without reading every raw again.
    public var taken: [String: String]?

    public init(top: [PhotoCollection] = []) { self.top = top }

    /// These photos in the order they were taken; photos with no known time
    /// last, by name. Ties (a burst in one second) go by name.
    public func chronological(_ paths: [String]) -> [String] {
        let taken = taken ?? [:]
        return paths.sorted { a, b in
            let ta = taken[Self.filePath(ofKey: a)], tb = taken[Self.filePath(ofKey: b)]
            if ta != tb {
                guard let ta else { return false }
                guard let tb else { return true }
                return ta < tb
            }
            let na = (a as NSString).lastPathComponent, nb = (b as NSString).lastPathComponent
            if na != nb { return na.localizedStandardCompare(nb) == .orderedAscending }
            return a < b
        }
    }

    /// Notes when photos were taken.
    public mutating func noteTaken(_ times: [String: String]) {
        guard !times.isEmpty else { return }
        taken = (taken ?? [:]).merging(times) { _, new in new }
    }

    /// Forgets the times of photos no longer in any collection.
    public mutating func pruneTaken() {
        guard let known = taken else { return }
        var kept = Set<String>()
        func walk(_ c: PhotoCollection) { kept.formUnion(c.paths.map(Self.filePath(ofKey:))); c.children.forEach(walk) }
        top.forEach(walk)
        let pruned = known.filter { kept.contains($0.key) }
        if pruned.count != known.count { taken = pruned }
    }

    /// CROSSPROCESS_COLLECTIONS=<file> uses another file, for trying the app
    /// without touching the real collections.
    public static var standardURL: URL {
        if let path = ProcessInfo.processInfo.environment["CROSSPROCESS_COLLECTIONS"], !path.isEmpty {
            return URL(fileURLWithPath: path)
        }
        return URL.applicationSupportDirectory.appendingPathComponent("cross-process/collections.json")
    }

    /// Empty when nothing has been saved yet, or the file can't be read.
    public static func load(from url: URL = standardURL) -> PhotoCollections {
        guard let data = try? Data(contentsOf: url),
              let decoded = try? JSONDecoder().decode(PhotoCollections.self, from: data) else { return PhotoCollections() }
        return decoded
    }

    public func save(to url: URL = standardURL) throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        try encoder.encode(self).write(to: url, options: .atomic)
    }

    /// How a photo is kept in a collection: its file's path, and for a
    /// virtual copy, "#copy-N" after it.
    public static func key(_ url: URL) -> String {
        let path = url.standardizedFileURL.path
        return url.virtualCopy.map { path + copyMark + String($0) } ?? path
    }

    private static let copyMark = "#copy-"

    /// The photo (or virtual copy) a key stands for.
    public static func url(forKey key: String) -> URL {
        let file = URL(fileURLWithPath: filePath(ofKey: key), isDirectory: false)
        return copyNumber(ofKey: key).map(file.virtualCopy) ?? file
    }

    /// The file a key's photo is in: a virtual copy's is its original's.
    public static func filePath(ofKey key: String) -> String {
        guard copyNumber(ofKey: key) != nil, let mark = key.range(of: copyMark, options: .backwards) else { return key }
        return String(key[..<mark.lowerBound])
    }

    private static func copyNumber(ofKey key: String) -> Int? {
        guard let mark = key.range(of: copyMark, options: .backwards) else { return nil }
        let digits = key[mark.upperBound...]
        guard !digits.isEmpty, digits.allSatisfy(\.isASCII), digits.allSatisfy(\.isNumber) else { return nil }
        return Int(digits)
    }

    /// Takes these photos (keys) out of every collection; returns how many entries went.
    @discardableResult
    public mutating func removeFromAll(_ keys: Set<String>) -> Int {
        var removed = 0
        func strip(_ c: inout PhotoCollection) {
            let before = c.paths.count
            c.paths.removeAll { keys.contains($0) }
            removed += before - c.paths.count
            for i in c.children.indices { strip(&c.children[i]) }
        }
        for i in top.indices { strip(&top[i]) }
        return removed
    }

    // MARK: Finding

    public func find(_ id: UUID) -> PhotoCollection? {
        func search(_ list: [PhotoCollection]) -> PhotoCollection? {
            for c in list {
                if c.id == id { return c }
                if let found = search(c.children) { return found }
            }
            return nil
        }
        return search(top)
    }

    /// The collection holding `id`; nil at the top level or when not found.
    public func parent(of id: UUID) -> UUID? {
        func search(_ list: [PhotoCollection], _ parent: UUID?) -> UUID?? {
            for c in list {
                if c.id == id { return .some(parent) }
                if let found = search(c.children, c.id) { return found }
            }
            return nil
        }
        return search(top, nil) ?? nil
    }

    /// `id` and every collection inside it.
    public func descendants(of id: UUID) -> Set<UUID> {
        guard let c = find(id) else { return [] }
        var ids: Set<UUID> = []
        func walk(_ c: PhotoCollection) { ids.insert(c.id); c.children.forEach(walk) }
        walk(c)
        return ids
    }

    /// Every collection, depth first, with its depth.
    public var flattened: [(collection: PhotoCollection, depth: Int)] {
        var out: [(PhotoCollection, Int)] = []
        func walk(_ list: [PhotoCollection], _ depth: Int) {
            for c in list { out.append((c, depth)); walk(c.children, depth + 1) }
        }
        walk(top, 0)
        return out
    }

    /// Change the collection `id` in place; false when it isn't there.
    @discardableResult
    mutating func modify(_ id: UUID, _ change: (inout PhotoCollection) -> Void) -> Bool {
        func search(_ list: inout [PhotoCollection]) -> Bool {
            for i in list.indices {
                if list[i].id == id { change(&list[i]); return true }
                if search(&list[i].children) { return true }
            }
            return false
        }
        return search(&top)
    }

    // MARK: Changing

    /// A new, empty collection at the top level or inside `parent`, its
    /// name made unique among its siblings.
    @discardableResult
    public mutating func create(named name: String, in parent: UUID? = nil) -> UUID {
        let siblings = parent.flatMap { find($0)?.children } ?? top
        let c = PhotoCollection(name: Self.unique(name, among: siblings.map(\.name)))
        if let parent {
            guard modify(parent, { $0.children.append(c) }) else { top.append(c); return c.id }
        } else {
            top.append(c)
        }
        return c.id
    }

    static func unique(_ name: String, among names: [String]) -> String {
        let taken = Set(names.map { $0.lowercased() })
        guard taken.contains(name.lowercased()) else { return name }
        var n = 2
        while taken.contains("\(name) \(n)".lowercased()) { n += 1 }
        return "\(name) \(n)"
    }

    public mutating func rename(_ id: UUID, to name: String) {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        modify(id) { $0.name = trimmed }
    }

    /// Removes the collection and the ones inside it. The photos stay where they are.
    @discardableResult
    public mutating func delete(_ id: UUID) -> PhotoCollection? {
        func remove(_ list: inout [PhotoCollection]) -> PhotoCollection? {
            if let i = list.firstIndex(where: { $0.id == id }) { return list.remove(at: i) }
            for i in list.indices { if let r = remove(&list[i].children) { return r } }
            return nil
        }
        return remove(&top)
    }

    /// Puts the collection inside `parent` (nil: the top level). Refused
    /// when that would put it inside itself.
    @discardableResult
    public mutating func move(_ id: UUID, into parent: UUID?) -> Bool {
        if let parent, descendants(of: id).contains(parent) || find(parent) == nil { return false }
        guard self.parent(of: id) != parent || find(id) == nil else { return false }
        guard var moving = delete(id) else { return false }
        let siblings = parent.flatMap { find($0)?.children } ?? top
        moving.name = Self.unique(moving.name, among: siblings.map(\.name))
        if let parent { modify(parent) { $0.children.append(moving) } } else { top.append(moving) }
        return true
    }

    /// Adds the photos not already in the collection; returns how many.
    @discardableResult
    public mutating func add(_ photos: [URL], to id: UUID) -> Int {
        var added = 0
        modify(id) { c in
            var have = Set(c.paths)
            for p in photos.map(Self.key) where have.insert(p).inserted {
                c.paths.append(p)
                added += 1
            }
        }
        return added
    }

    /// Takes the photos out of the collection (not out of ones inside it).
    @discardableResult
    /// Takes these paths out of a collection and the collections nested in
    /// it; returns how many entries went.
    public mutating func removeEverywhere(_ paths: Set<String>, under id: UUID) -> Int {
        var removed = 0
        func strip(_ c: inout PhotoCollection) {
            let before = c.paths.count
            c.paths.removeAll { paths.contains($0) }
            removed += before - c.paths.count
            for i in c.children.indices { strip(&c.children[i]) }
        }
        func walk(_ list: inout [PhotoCollection]) -> Bool {
            for i in list.indices {
                if list[i].id == id { strip(&list[i]); return true }
                if walk(&list[i].children) { return true }
            }
            return false
        }
        _ = walk(&top)
        return removed
    }

    /// Names of the collections holding a photo inside `folder`, in sidebar order.
    public func holding(photosIn folder: URL) -> [String] {
        let prefix = folder.standardizedFileURL.path
        let inside = prefix == "/" ? "/" : prefix + "/"
        var names: [String] = []
        func walk(_ c: PhotoCollection) {
            if c.paths.contains(where: { $0.hasPrefix(inside) }) { names.append(c.name) }
            c.children.forEach(walk)
        }
        top.forEach(walk)
        return names
    }

    public mutating func remove(_ photos: [URL], from id: UUID) -> Int {
        let gone = Set(photos.map(Self.key))
        var removed = 0
        modify(id) { c in
            let before = c.paths.count
            c.paths.removeAll { gone.contains($0) }
            removed = before - c.paths.count
        }
        return removed
    }
}
