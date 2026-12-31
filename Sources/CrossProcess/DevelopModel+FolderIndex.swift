import Foundation
import Sidecar

extension DevelopModel {
    /// Checks the sidebar's folders against the saved index, off the main
    /// thread: one date read per folder, a listing only where something
    /// changed. Counts update as the check goes, and the index is saved when
    /// it ends. `soon` skips the check if one ran in the last 30 seconds
    /// (coming back to the app often happens many times a minute).
    func checkFolders(soon: Bool = false) {
        if soon, let last = lastFolderCheck, Date().timeIntervalSince(last) < 30 { return }
        lastFolderCheck = Date()
        folderCheckCancel?.value = true
        let cancel = CancelFlag()
        folderCheckCancel = cancel
        if folderTotals.isEmpty, !folderIndex.folders.isEmpty { folderTotals = folderIndex.totals() }
        let outside = folderIndex.outside(roots)
        if !outside.isEmpty { folderIndex.apply(FolderIndex.Change(removed: outside)) }
        let roots = roots, snapshot = folderIndex
        let started = Date()
        let known = snapshot.folders.count
        let verb = known == 0 ? "Indexing folders" : "Checking folders for changes"
        begin("folders", verb + "…")
        Task.detached(priority: .utility) {
            let result = FolderIndex.check(roots: roots, against: snapshot, extensions: Self.photoExtensions,
                                           cancelled: { cancel.value }, progress: { done in
                let text = known > done ? "\(verb)… \(done.formatted()) of \(known.formatted())"
                    : "\(verb)… \(done.formatted())"
                DispatchQueue.main.async {
                    MainActor.assumeIsolated { if !cancel.value { self.begin("folders", text) } }
                }
            }) { change in
                // In order with the end of the check below.
                DispatchQueue.main.async { MainActor.assumeIsolated { self.folderIndex.apply(change) } }
            }
            let ms = Int(Date().timeIntervalSince(started) * 1000)
            let unreachable = Self.why(result.unreachable)
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    guard !result.cancelled else { return }
                    self.end("folders")
                    if self.unreachableRoots != unreachable {
                        let cameBack = self.unreachableRoots.keys.contains { unreachable[$0] == nil }
                        self.unreachableRoots = unreachable
                        if cameBack { self.reopenIfAvailable() }
                    }
                    if !unreachable.isEmpty {
                        Self.log("folder index: \(unreachable.count) folder\(unreachable.count == 1 ? "" : "s") can't be read; kept as indexed")
                    }
                    let photos = roots.compactMap { self.folderTotals[FolderIndex.key($0)] }.reduce(0, +)
                    Self.log("folder index: \(result.folders) folders, \(photos) photos; listed \(result.relisted) again, "
                             + "\(result.removed) gone, in \(ms) ms")
                    if result.relisted > 0 || result.removed > 0 {
                        self.saveFolderIndex()
                        self.refreshCollections()      // from the index, now current
                    }
                }
            }
        }
    }

    /// Why each of these folders can't be read. Reads the disk: not on the main thread.
    nonisolated static func why(_ paths: [String]) -> [String: Unavailable] {
        Dictionary(paths.map { ($0, MissingPhotos.why($0) { FileManager.default.fileExists(atPath: $0) }) },
                   uniquingKeysWith: { a, _ in a })
    }

    /// Why a folder or photo the app shows can't be read now, if it can't:
    /// its sidebar folder isn't there, or (in a collection) its volume isn't
    /// connected. From what the last check found; reads nothing.
    func unavailability(of url: URL) -> Unavailable? {
        if unreachableRoots.isEmpty && unavailablePhotos.isEmpty { return nil }
        let path = url.path
        if let why = unavailablePhotos[path] { return why }
        for (root, why) in unreachableRoots where path == root || path.hasPrefix(root + "/") { return why }
        return nil
    }

    /// Lists one folder straight away (one the sidebar shows before the
    /// check has reached it).
    func indexFolderNow(_ url: URL) {
        let key = FolderIndex.key(url)
        Task.detached(priority: .userInitiated) {
            guard let entry = FolderIndex.list(url, extensions: Self.photoExtensions) else { return }
            await MainActor.run {
                guard self.folderIndex.folders[key] == nil else { return }
                self.folderIndex.apply(FolderIndex.Change(listed: [key: entry]))
            }
        }
    }

    private func saveFolderIndex() {
        let index = folderIndex
        Task.detached(priority: .utility) {
            do {
                try index.save()
            } catch {
                Self.log("folder index not saved: \(error.localizedDescription)")
            }
        }
    }
}

extension DevelopModel {
    /// A folder's photos and which have sidecars, from the index; nil when
    /// part of it isn't indexed yet.
    func indexedContents(of folder: URL, recursive: Bool) -> FolderContents? {
        folderIndex.photos(in: folder, recursive: recursive).map { Self.contents($0) }
    }

    /// The index's photos as a listing (all of them, or `keeping` those, in
    /// that order).
    nonisolated static func contents(_ photos: [FolderIndex.Photo], keeping: [URL]? = nil) -> FolderContents {
        var contents = FolderContents()
        contents.photos = keeping ?? photos.map(\.url)
        contents.xmpEditsKnown = true
        let wanted = keeping.map(Set.init)
        var ratings: [URL: PhotoRating]? = [:]
        for p in photos where wanted?.contains(p.url) ?? true {
            if p.hasXMP { contents.xmpStems.insert(FolderContents.stemKey(p.url)) }
            if p.hasEditSidecar { contents.editedPaths.insert(p.url.path.lowercased()) }
            // All known, or read them all (a folder indexed before ratings were kept).
            if let rating = p.rating {
                if rating != .unrated { ratings?[p.url] = rating }
            } else if p.hasXMP {
                ratings = nil
            }
        }
        contents.ratings = ratings
        return contents
    }

    /// Checks the folder just opened from the index against the disk (one
    /// date read per folder), and updates the grid if anything changed.
    func recheckOpenFolder(_ url: URL, recursive: Bool, generation: Int) {
        let snapshot = folderIndex
        let activity = "recheck-\(generation)"
        begin(activity, "Checking \(url.lastPathComponent) for changes…")
        Task.detached(priority: .userInitiated) {
            var changes = FolderIndex.Change()
            let roots = [url]
            _ = FolderIndex.check(roots: roots, against: snapshot, extensions: Self.photoExtensions) { change in
                changes.listed.merge(change.listed) { _, new in new }
                changes.removed.formUnion(change.removed)
            }
            // An XMP changed in place (a rating from another app) leaves the
            // folder's date alone: one listing of the open folder finds it,
            // reading only the sidecars whose dates moved. Not for a folder
            // shown with its subfolders: on a network volume that could be
            // hundreds of listings.
            let key = FolderIndex.key(url)
            if !recursive, changes.listed[key] == nil, let previous = snapshot.folders[key],
               let now = FolderIndex.list(url, extensions: Self.photoExtensions, previous: previous),
               now != previous {
                changes.listed[key] = now
            }
            let found = changes
            await MainActor.run {
                self.end(activity)
                guard !found.isEmpty else { return }
                self.folderIndex.apply(found)
                guard generation == self.listGeneration, self.folder == url,
                      let now = self.indexedContents(of: url, recursive: recursive) else { return }
                self.updateListing(now)
                self.refreshCollections()
            }
        }
    }
}
