import Foundation

/// What stays the same about each photo while the folder's list of files
/// does: the key its details are kept by, which folder run it's in, where
/// its original is listed (a virtual copy shares it), its name (and folded
/// for matching) and kind. Made once when the list changes, so a sort or
/// filter of a large library works on plain values instead of taking each
/// URL apart again, which is most of the time a sort takes.
public struct PhotoTable: Sendable {
    public let urls: [URL]
    /// The details-store key: the photo file's path.
    public let keys: [String]
    /// Photos of one folder together, in listing order; a collection is one run.
    public let folderRun: [Int32]
    /// Where the photo itself is listed: its own place, or for a copy, its photo's.
    public let photo: [Int32]
    public let names: [String]
    public let foldedNames: [String]
    public let kinds: [PhotoFacts.Kind]
    public let isCopy: [Bool]

    /// `oneRun`: the list is one run in time (a collection), not by folder.
    /// `imageExtensions`: lowercased extensions of already-rendered images (JPEG).
    public init(_ files: [URL], oneRun: Bool, imageExtensions: Set<String>) {
        urls = files
        var keys: [String] = [], runs: [Int32] = [], photos: [Int32] = [], names: [String] = []
        var folded: [String] = [], kinds: [PhotoFacts.Kind] = [], copies: [Bool] = []
        keys.reserveCapacity(files.count); runs.reserveCapacity(files.count); photos.reserveCapacity(files.count)
        names.reserveCapacity(files.count); folded.reserveCapacity(files.count)
        kinds.reserveCapacity(files.count); copies.reserveCapacity(files.count)
        var lastFolder = Substring(), run: Int32 = oneRun ? 0 : -1, lastPhoto: Int32 = 0
        for (i, url) in files.enumerated() {
            let copy = url.isVirtualCopy
            let path = (copy ? url.originalPhoto : url).path
            let slash = path.lastIndex(of: "/") ?? path.startIndex
            if !oneRun {
                let folder = path[..<slash]
                if run < 0 || folder != lastFolder { run += 1; lastFolder = folder }
            }
            if !copy { lastPhoto = Int32(i) }
            let fileName = path[path.index(after: slash)...]
            let ext = fileName.lastIndex(of: ".").map { fileName[fileName.index(after: $0)...].lowercased() } ?? ""
            let name = copy ? url.photoName : String(fileName)
            keys.append(path)
            runs.append(run)
            photos.append(lastPhoto)
            names.append(name)
            folded.append(FilterRule.fold(name))
            kinds.append(imageExtensions.contains(ext) ? .jpeg : .raw)
            copies.append(copy)
        }
        self.keys = keys
        folderRun = runs
        photo = photos
        self.names = names
        foldedNames = folded
        self.kinds = kinds
        isCopy = copies
    }

    public var count: Int { urls.count }
}

/// The quick filter under the grid: least stars, picks only, rejects hidden.
public struct QuickFilter: Sendable, Equatable {
    public var minStars = 0
    public var picksOnly = false
    public var hideRejected = false

    public init(minStars: Int = 0, picksOnly: Bool = false, hideRejected: Bool = false) {
        self.minStars = minStars
        self.picksOnly = picksOnly
        self.hideRejected = hideRejected
    }

    public var isActive: Bool { self != QuickFilter() }

    public func passes(_ r: PhotoRating) -> Bool {
        if r.flag == .reject { return !hideRejected && !picksOnly }
        if picksOnly && r.flag != .pick { return false }
        return r.stars >= minStars
    }
}

/// What a photo's edits tell the filter.
public struct EditFacts: Sendable, Equatable {
    public var edited: Bool
    public var look: String?
    public init(edited: Bool, look: String?) {
        self.edited = edited
        self.look = look
    }
}

/// Everything the visible list is worked out from, taken on the main
/// thread (cheap: the big dictionaries are shared, not copied) and worked
/// through on another, so a large library doesn't hold up the window.
public struct PhotoListingRequest: Sendable {
    public enum Order: Sendable { case listed, taken, rating }

    public var table: PhotoTable
    public var ratings: [URL: PhotoRating]
    public var quick: QuickFilter
    public var rules: FilterRules
    public var details: PhotoDetailsStore?
    /// Photos with edits saved; only when a rule goes by edits or looks.
    public var edits: [URL: EditFacts]?
    /// The look a raw without saved edits has; a JPEG has none.
    public var defaultRawLook: String?
    /// For Date added rows.
    public var folderIndex: FolderIndex?
    public var order: Order
    public var ascending: Bool
    public var now: Date

    public init(table: PhotoTable, ratings: [URL: PhotoRating], quick: QuickFilter, rules: FilterRules,
                details: PhotoDetailsStore?, edits: [URL: EditFacts]? = nil, defaultRawLook: String? = nil,
                folderIndex: FolderIndex? = nil, order: Order, ascending: Bool, now: Date = Date()) {
        self.table = table
        self.ratings = ratings
        self.quick = quick
        self.rules = rules
        self.details = details
        self.edits = edits
        self.defaultRawLook = defaultRawLook
        self.folderIndex = folderIndex
        self.order = order
        self.ascending = ascending
        self.now = now
    }
}

public enum PhotoListing {
    /// The places in `request.table` of the photos to show, in the order to
    /// show them: those the quick filter and rules let through, each
    /// folder's together (as listed) and ordered among themselves, a copy
    /// right after its photo, ties as listed, photos with no capture date
    /// yet last either way round.
    public static func visible(_ request: PhotoListingRequest) -> [Int] {
        let t = request.table
        var ratingOf = [PhotoRating](repeating: .unrated, count: t.count)
        for i in 0..<t.count {
            let url = t.isCopy[i] ? t.urls[Int(t.photo[i])] : t.urls[i]
            ratingOf[i] = request.ratings[url] ?? .unrated
        }

        var kept: [Int]
        let rules = request.rules
        if rules.isActive {
            let matcher = FilterRules.Matcher(rules, now: request.now)
            let details = rules.needsDetails ? request.details : nil
            let added = rules.needsAdded ? addedDates(t, request.folderIndex) : nil
            kept = []
            for i in 0..<t.count where request.quick.passes(ratingOf[i]) {
                var f = PhotoFacts(name: t.names[i], kind: t.kinds[i], isVirtualCopy: t.isCopy[i], rating: ratingOf[i])
                f.foldedName = t.foldedNames[i]
                if rules.needsEdits {
                    if let e = request.edits?[t.urls[i]] {
                        f.edited = e.edited
                        f.look = e.look
                    } else {
                        f.look = t.kinds[i] == .raw ? request.defaultRawLook : nil
                    }
                }
                if let added { f.added = added[i] }
                if let details { f.details = details.details[t.keys[i]] }
                if matcher.matches(f) { kept.append(i) }
            }
        } else if request.quick.isActive {
            kept = (0..<t.count).filter { request.quick.passes(ratingOf[$0]) }
        } else {
            kept = Array(0..<t.count)
        }

        if request.order == .listed && request.ascending { return kept }
        var key = [Double?](repeating: nil, count: t.count)
        for i in kept {
            switch request.order {
            case .listed: key[i] = Double(t.photo[i])
            case .taken: key[i] = request.details?.details[t.keys[i]]?.taken?.timeIntervalSinceReferenceDate
            case .rating:
                let r = ratingOf[i]
                key[i] = Double(r.stars * 3 + (r.flag == .pick ? 2 : r.flag == .reject ? 0 : 1))
            }
        }
        let ascending = request.ascending
        return kept.sorted { a, b in
            if t.folderRun[a] != t.folderRun[b] { return t.folderRun[a] < t.folderRun[b] }
            switch (key[a], key[b]) {
            case let (x?, y?) where x != y: return ascending ? x < y : x > y
            case (.some, .none): return true
            case (.none, .some): return false
            default: return t.photo[a] != t.photo[b] ? t.photo[a] < t.photo[b] : a < b
            }
        }
    }

    /// When each photo arrived in its folder, from the folder index: one
    /// lookup of the index per folder, not per photo.
    static func addedDates(_ t: PhotoTable, _ index: FolderIndex?) -> [Date?] {
        var dates = [Date?](repeating: nil, count: t.count)
        guard let index else { return dates }
        var folder = "", names: [String: Date] = [:]
        for i in 0..<t.count {
            let path = t.keys[i]
            let slash = path.lastIndex(of: "/") ?? path.startIndex
            let dir = String(path[..<slash])
            if dir != folder {
                folder = dir
                names = [:]
                if let entry = index.folders[FolderIndex.key(URL(fileURLWithPath: dir, isDirectory: true))] {
                    for (name, seconds) in zip(entry.photos, entry.added) where seconds >= 0 {
                        names[name] = Date(timeIntervalSinceReferenceDate: seconds)
                    }
                }
            }
            dates[i] = names[String(path[path.index(after: slash)...])]
        }
        return dates
    }
}
