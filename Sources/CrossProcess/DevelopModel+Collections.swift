import Foundation
import Sidecar

/// What the grid and film strip show: a folder, a smart collection drawn
/// from every folder in the sidebar, or a collection made by hand.
enum LibrarySource: Hashable {
    case folder(URL)
    case collection(SmartCollection)
    case album(UUID)
}

extension DevelopModel {
    /// A smart collection or one made by hand is open, not a folder: its
    /// photos are shown in time order without folder headings.
    var isCollection: Bool { collection != nil || album != nil }

    /// The open folder's or collection's name.
    var sourceTitle: String? {
        switch source {
        case .folder(let url): url.lastPathComponent
        case .collection(let c): c.title
        case .album(let id): albums.find(id)?.name
        case nil: nil
        }
    }

    /// Every photo in the sidebar's folders, with which have sidecars.
    nonisolated static func listLibrary(_ roots: [URL], cancel: CancelFlag) -> FolderContents? {
        var all = FolderContents()
        for root in roots {
            guard let contents = FolderScan.list(root, recursive: true, extensions: photoExtensions, cancel: cancel)
            else { return nil }
            all.photos += contents.photos
            all.xmpStems.formUnion(contents.xmpStems)
            all.editedPaths.formUnion(contents.editedPaths)
        }
        return all
    }

    /// Counts the smart collections' photos in the background: on launch,
    /// when folders are added or removed, and after an import.
    func refreshCollections() {
        collectionsGeneration += 1
        let generation = collectionsGeneration
        let roots = roots
        let index = folderIndex
        begin("smart", "Updating smart folders…")
        Task.detached(priority: .utility) {
            var found: [SmartCollection: [URL]] = [:]
            let record = ImportRecord.load()
            if let indexed = index.photos(under: roots) {
                for c in SmartCollection.allCases { found[c] = c.photos(among: indexed, lastImport: record) }
            } else {
                // Not all indexed yet (the first launch): from the disk.
                guard let contents = Self.listLibrary(roots, cancel: CancelFlag()) else { return }
                for c in SmartCollection.allCases {
                    found[c] = c.photos(among: contents.photos, hasEdits: contents.hasEdits, lastImport: record)
                }
            }
            let result = found
            await MainActor.run {
                guard generation == self.collectionsGeneration else { return }
                self.end("smart")
                self.collectionCounts = result.mapValues(\.count)
                self.collectionCounts[.editedThisSession] = self.sessionEdits.count
                Self.log("smart collections: " + SmartCollection.allCases
                    .map { "\($0.title) \(result[$0]?.count ?? 0)" }.joined(separator: ", "))
                self.recentlyEdited = Set(result[.recentlyEdited] ?? [])
            }
        }
    }

    /// After a photo's edits are saved: in or out of Recently Edited and
    /// Edited This Session.
    func noteEdited(_ url: URL, edited: Bool) {
        // A photo with virtual copies counts as edited: its sidecar must be
        // read for them to show.
        let original = url.originalPhoto
        folderIndex.noteEdits(of: original, edited: edited || url.isVirtualCopy || virtualCopies[original] != nil)
        if sessionEdits.note(url, edited: edited) {
            collectionCounts[.editedThisSession] = sessionEdits.count
        }
        let changed = edited ? recentlyEdited.insert(url).inserted : recentlyEdited.remove(url) != nil
        if changed { collectionCounts[.recentlyEdited] = recentlyEdited.count }
    }
}
