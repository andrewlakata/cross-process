import ColorPipeline
import Foundation
import RawDecode
import Sidecar

/// A camera or lens, and how many of the open photos it took.
struct FoundDetail: Hashable {
    var value: String
    var count: Int
}

/// While a list of suggestions shows under a text field, the keys it
/// takes: DevelopModel's key monitor sends every key of a text field
/// straight to it, so the list asks for ↑, ↓, Return and Esc here first.
@MainActor enum TextSuggestionKeys {
    static var handler: ((UInt16) -> Bool)?
}

/// How the photos are ordered. Name is the order they're listed in: by
/// file name in a folder, the collection's own order in a collection.
enum PhotoSort: String, CaseIterable, Identifiable {
    case name, taken, rating
    var id: Self { self }

    func title(inCollection: Bool) -> String {
        switch self {
        case .name: inCollection ? "Collection Order" : "File Name"
        case .taken: "Capture Date"
        case .rating: "Rating"
        }
    }

    func orderTitle(ascending: Bool) -> String {
        switch self {
        case .name: ascending ? "First to Last" : "Last to First"
        case .taken: ascending ? "Oldest First" : "Newest First"
        case .rating: ascending ? "Lowest First" : "Highest First"
        }
    }

    /// The way round a sort starts when chosen: oldest first, best first.
    var startsAscending: Bool { self != .rating }
}

/// What the visible list was worked out from: when none of it has
/// changed, the list is the one worked out before.
struct VisibleKey: Equatable {
    var list: Int
    var edits: Int
    var details: Int
    var filter: PhotoFilter
    var rules: FilterRules
    /// "Within the last" rows count from the start of today.
    var day: Int
    var sort: PhotoSort
    var ascending: Bool
    /// A collection is one run; a folder's list keeps each folder together.
    var oneRun: Bool
}

/// The visible list and what it's made from, kept between uses.
final class VisibleListing {
    /// Bumped when the photos listed change (not their ratings).
    var filesVersion = 0
    var table: (files: Int, oneRun: Bool, table: PhotoTable)?
    /// The last list worked out: for which key and file list, and each
    /// photo's place in the table (nil: all of them, in order).
    var result: (key: VisibleKey, files: Int, urls: [URL], indexes: [Int]?)?
    /// A list being worked out in the background, and which.
    var scheduled: VisibleKey?
    var generation = 0
    var groups: (urls: [URL], groups: [[URL]])?
}

/// Everything a list is worked out from, taken on the main thread (the big
/// dictionaries are shared, not copied) to be worked through on another.
struct ListingJob: Sendable {
    var files: [URL]
    var oneRun: Bool
    var filesVersion: Int
    var table: PhotoTable?
    var ratings: [URL: PhotoRating]
    var quick: QuickFilter
    var rules: FilterRules
    var details: PhotoDetailsStore?
    var edits: [URL: EditFacts]?
    var defaultRawLook: String?
    var folderIndex: FolderIndex?
    var order: PhotoListingRequest.Order
    var ascending: Bool

    func run() -> (table: PhotoTable, urls: [URL], indexes: [Int]) {
        let t = table ?? PhotoTable(files, oneRun: oneRun, imageExtensions: ImageDecoder.extensions)
        let indexes = PhotoListing.visible(PhotoListingRequest(
            table: t, ratings: ratings, quick: quick, rules: rules, details: details, edits: edits,
            defaultRawLook: defaultRawLook, folderIndex: folderIndex, order: order, ascending: ascending))
        return (t, indexes.map { t.urls[$0] }, indexes)
    }
}

/// The filter's rows (Finder-style rules on rating, flag, kind, edits,
/// look, name, dates, camera, lens, ISO and focal length) on top of the
/// quick rating and flag filter, and the sort. The list they make is worked
/// out once per change, not at every use: the grid, film strip, arrow keys
/// and selection all ask for it.
///
/// For a large library it's worked out in the background, a moment after
/// the last change (so typing in a row doesn't start one per key), from a
/// table of each photo's fixed facts made once per list of files; until it's
/// ready the grid keeps the order it had. Timed on 100,000 photos: a sort
/// went from half a second on the main thread to 26 ms off it.
///
/// Rules on what the camera recorded need each file's header: those are
/// read in the background, only while such a rule or the Capture Date sort
/// is on, a file at a time and cancelled when the folder or the rules
/// change, and kept in a cache so each file is read once. Photos whose
/// header isn't read yet don't match such a rule until it is, and sort last.
extension DevelopModel {
    /// Lists up to this long are worked out straight away: a few milliseconds.
    static let listInline = 5_000

    var visibleFiles: [URL] {
        // Read what the list depends on, so views showing it follow changes.
        let files = self.files, filter = self.filter, rules = self.filterRules
        let sort = self.sort, ascending = self.sortAscending
        _ = visibleRevision
        _ = ratings.count
        if rules.needsEdits { _ = edits.count }
        let usesDetails = rules.needsDetails || sort == .taken
        if usesDetails { _ = detailsVersion }
        let day = Int(Calendar.current.startOfDay(for: Date()).timeIntervalSinceReferenceDate / 86_400)
        let key = VisibleKey(list: listVersion, edits: rules.needsEdits ? editsVersion : 0,
                             details: usesDetails ? detailsVersion : 0, filter: filter, rules: rules,
                             day: rules.isActive ? day : 0, sort: sort, ascending: ascending, oneRun: isCollection)
        if let result = listing.result, result.key == key { return result.urls }
        // Nothing to filter or sort: the list as it is.
        if !rules.isActive && !filter.isActive && sort == .name && ascending {
            listing.result = (key, listing.filesVersion, files, nil)
            return files
        }
        if files.count <= Self.listInline {
            let job = listingJob()
            let (table, urls, indexes) = job.run()
            listing.table = (job.filesVersion, job.oneRun, table)
            listing.result = (key, job.filesVersion, urls, indexes)
            return urls
        }
        scheduleListing(key)
        // Until it's ready: the last list of these same photos, else them as listed.
        if let result = listing.result, result.files == listing.filesVersion { return result.urls }
        return files
    }

    private func listingJob() -> ListingJob {
        let rules = filterRules
        var editFacts: [URL: EditFacts]?
        if rules.needsEdits {
            var facts: [URL: EditFacts] = [:]
            facts.reserveCapacity(edits.count)
            for (url, saved) in edits {
                facts[url] = EditFacts(
                    edited: saved.isEdited(defaultLook: defaultLook(for: url), defaultLens: defaultLens(for: url)),
                    look: saved.missingLook?.name ?? saved.look?.name)
            }
            editFacts = facts
        }
        let oneRun = isCollection
        let table = listing.table.flatMap { $0.files == listing.filesVersion && $0.oneRun == oneRun ? $0.table : nil }
        let order: PhotoListingRequest.Order = switch sort {
        case .name: .listed
        case .taken: .taken
        case .rating: .rating
        }
        return ListingJob(
            files: files, oneRun: oneRun, filesVersion: listing.filesVersion, table: table, ratings: ratings,
            quick: QuickFilter(minStars: filter.minStars, picksOnly: filter.picksOnly, hideRejected: filter.hideRejected),
            rules: rules, details: rules.needsDetails || sort == .taken ? detailsStore : nil,
            edits: editFacts, defaultRawLook: rawDefaultLook?.name,
            folderIndex: rules.needsAdded ? folderIndex : nil, order: order, ascending: sortAscending)
    }

    /// Works out the list for `key` in the background, a moment from now
    /// unless something changes again first.
    private func scheduleListing(_ key: VisibleKey) {
        guard listing.scheduled != key else { return }
        listing.scheduled = key
        listing.generation += 1
        let generation = listing.generation
        Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(120))
            guard generation == self.listing.generation else { return }
            let job = self.listingJob()
            let (table, urls, indexes) = await Task.detached(priority: .userInitiated) { job.run() }.value
            // The table holds for these photos even if the rest has moved on.
            if self.listing.filesVersion == job.filesVersion {
                self.listing.table = (job.filesVersion, job.oneRun, table)
            }
            guard generation == self.listing.generation else { return }
            self.listing.result = (key, job.filesVersion, urls, indexes)
            self.listing.scheduled = nil
            self.visibleRevision &+= 1
        }
    }

    /// The visible photos in rows as the grid shows them: each folder's
    /// together, a collection as one.
    func visibleGroups() -> [[URL]] {
        let visible = visibleFiles
        // The same array as last time (checked by identity, at once).
        if let cached = listing.groups, cached.urls == visible { return cached.groups }
        var groups: [[URL]] = []
        if isCollection {
            groups = visible.isEmpty ? [] : [visible]
        } else if let result = listing.result, result.urls == visible,
                  let table = listing.table, table.files == result.files {
            let t = table.table
            var run: Int32 = -1
            for i in result.indexes ?? Array(0..<t.count) {
                if t.folderRun[i] != run || groups.isEmpty { groups.append([]); run = t.folderRun[i] }
                groups[groups.count - 1].append(t.urls[i])
            }
        } else {
            groups = photoGroups(visible)
        }
        listing.groups = (visible, groups)
        return groups
    }

    /// A filter row or the sort needs what the camera recorded.
    var wantsPhotoDetails: Bool { filterRules.wantsDetails || sort == .taken }

    var isFiltering: Bool { filter.isActive || filterRules.isActive }

    func clearFilters() {
        filter = PhotoFilter()
        filterRules.rules = []
    }

    /// Every look a row can pick: the built-in ones, then the library's.
    var filterLookNames: [String] {
        var seen = Set<String>()
        return (Look.builtIns + lookLibrary).map(\.name).filter { seen.insert($0).inserted }
    }

    /// Cameras or lenses among the open photos whose details are read, most
    /// photos first, for a row's suggestions. Counted again only when the
    /// photos or their details change, not at each key typed.
    func foundDetails(_ field: FilterRule.Field) -> [FoundDetail] {
        _ = detailsVersion
        _ = files.count
        guard let store = detailsStore else { return [] }
        if let cached = foundDetailsCache[field], cached.list == listVersion, cached.details == detailsVersion {
            return cached.values
        }
        var counts: [String: Int] = [:]
        func count(_ d: PhotoDetails?) {
            guard let d else { return }
            let value = field == .lens ? d.lens : d.camera
            if !value.isEmpty { counts[value, default: 0] += 1 }
        }
        if let table = listing.table, table.files == listing.filesVersion {
            let t = table.table
            for i in 0..<t.count where !t.isCopy[i] { count(store.details[t.keys[i]]) }
        } else {
            for url in files where !url.isVirtualCopy { count(store.details[PhotoDetailsStore.key(url)]) }
        }
        let values = counts.sorted { $0.value != $1.value ? $0.value > $1.value : $0.key < $1.key }
            .map { FoundDetail(value: $0.key, count: $0.value) }
        foundDetailsCache[field] = (listVersion, detailsVersion, values)
        return values
    }

    // MARK: Photo details

    func filterRulesChanged() {
        if wantsPhotoDetails { scheduleDetailsRead() } else { stopReadingDetails() }
    }

    /// Reads, in a moment, the details of open photos not read yet (once
    /// for several changes in a row).
    func scheduleDetailsRead() {
        detailsGeneration += 1
        let generation = detailsGeneration
        Task { @MainActor in
            await Task.yield()
            guard generation == self.detailsGeneration else { return }
            self.readPhotoDetails()
        }
    }

    func stopReadingDetails() {
        detailsGeneration += 1
        detailsCancel?.value = true
        detailsCancel = nil
        if detailsProgress != nil { detailsProgress = nil }
        end("details")
    }

    private func readPhotoDetails() {
        guard wantsPhotoDetails else { return }
        detailsCancel?.value = true
        let cancel = CancelFlag()
        detailsCancel = cancel
        let generation = detailsGeneration
        let store = detailsStore
        // Each file once: copies share their photo's; a disk that isn't
        // connected is left until it is.
        let wanted = files.filter { !$0.isVirtualCopy && unavailability(of: $0) == nil }
        Task.detached(priority: .utility) {
            let known = store ?? PhotoDetailsStore.load()
            let missing = wanted.filter { known.details[PhotoDetailsStore.key($0)] == nil }
            await MainActor.run {
                guard generation == self.detailsGeneration else { return }
                if self.detailsStore == nil {
                    self.detailsStore = known
                    self.detailsVersion += 1
                }
                if missing.isEmpty { self.stopReadingDetails() }
                else {
                    self.detailsProgress = (0, missing.count)
                    self.begin("details", "Reading photo details…")
                }
            }
            guard !missing.isEmpty else { return }
            // New details go to the list every 2 s (each sorts and filters
            // it again); the count moves every half second.
            var batch: [String: PhotoDetails] = [:]
            var done = 0, lastMerged = Date(), lastShown = Date()
            for url in missing {
                if cancel.value { return }
                // nil: can't be opened now (gone, or its disk went): tried again next time.
                if let details = PhotoDetailsStore.read(url) { batch[PhotoDetailsStore.key(url)] = details }
                done += 1
                if batch.count >= 2_000 || Date().timeIntervalSince(lastMerged) > 2 {
                    let sent = batch, count = done
                    batch = [:]
                    lastMerged = Date()
                    lastShown = lastMerged
                    await MainActor.run {
                        guard !cancel.value else { return }
                        self.mergeDetails(sent, done: count, of: missing.count)
                    }
                } else if Date().timeIntervalSince(lastShown) > 0.5 {
                    let count = done
                    lastShown = Date()
                    await MainActor.run {
                        guard !cancel.value else { return }
                        self.detailsProgress = (count, missing.count)
                    }
                }
            }
            let sent = batch
            await MainActor.run {
                guard !cancel.value else { return }
                self.mergeDetails(sent, done: missing.count, of: missing.count)
                self.detailsProgress = nil
                self.end("details")
                self.saveDetailsStore()
            }
        }
    }

    private func mergeDetails(_ batch: [String: PhotoDetails], done: Int, of total: Int) {
        if !batch.isEmpty {
            if detailsStore == nil { detailsStore = PhotoDetailsStore() }
            detailsStore?.details.merge(batch) { _, new in new }
            detailsVersion += 1
        }
        detailsProgress = (done, total)
    }

    private func saveDetailsStore() {
        guard let store = detailsStore else { return }
        Task.detached(priority: .background) { try? store.save() }
    }
}
