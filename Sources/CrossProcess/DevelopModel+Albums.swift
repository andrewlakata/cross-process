import CoreTransferable
import Foundation
import Sidecar
import UniformTypeIdentifiers

/// What is dragged inside the library: photos (onto a collection) or a
/// collection (into another). Carried as text with a marker line, so it can
/// never land in Finder as a file and move a raw.
enum LibraryDrag: Transferable, Equatable {
    case photos([String])
    case album(UUID)

    static let marker = "cross-process library drag"

    var text: String {
        switch self {
        case .photos(let paths): ([Self.marker, "photos"] + paths).joined(separator: "\n")
        case .album(let id): [Self.marker, "collection", id.uuidString].joined(separator: "\n")
        }
    }

    init(text: String) throws {
        let lines = text.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
        guard lines.count >= 2, lines[0] == Self.marker else { throw CocoaError(.coderReadCorrupt) }
        switch lines[1] {
        case "photos": self = .photos(Array(lines.dropFirst(2)))
        case "collection":
            guard lines.count == 3, let id = UUID(uuidString: lines[2]) else { throw CocoaError(.coderReadCorrupt) }
            self = .album(id)
        default: throw CocoaError(.coderReadCorrupt)
        }
    }

    static var transferRepresentation: some TransferRepresentation {
        ProxyRepresentation(exporting: \.text, importing: { try LibraryDrag(text: $0) })
    }
}

extension DevelopModel {
    static let newAlbumName = "Untitled Collection"

    func saveAlbums() {
        albums.pruneTaken()
        do {
            try albums.save()
        } catch {
            notify("Couldn't save collections: \(error.localizedDescription)")
        }
    }

    /// A confirmation, shown in place of the folder's status for a few
    /// seconds, in the status bar's own plain text.
    func notify(_ text: String, for seconds: Double = 2.5) {
        albumNotice = text
        albumNoticeClear?.cancel()
        albumNoticeClear = Task { @MainActor in
            try? await Task.sleep(for: .seconds(seconds))
            guard !Task.isCancelled else { return }
            self.albumNotice = nil
        }
    }

    /// How many photos a collection shows when opened.
    func albumCount(_ c: PhotoCollection) -> Int {
        includeSubfolders ? c.allPaths.count : c.paths.count
    }

    /// The open collection is `id` or holds it, so its photos may have changed.
    private func showsAlbum(_ id: UUID) -> Bool {
        guard let open = album else { return false }
        return open == id || (includeSubfolders && albums.descendants(of: open).contains(id))
    }

    /// A new collection, optionally inside another and holding photos; its
    /// name is then typed in the sidebar.
    @discardableResult
    func newAlbum(in parent: UUID? = nil, with photos: [URL] = []) -> UUID {
        let id = albums.create(named: Self.newAlbumName, in: parent)
        if !photos.isEmpty { albums.add(photos, to: id) }
        if let parent { expandedAlbums.insert(parent) }
        saveAlbums()
        renamingAlbum = id
        Self.log("collection created\(parent == nil ? "" : " inside \(albums.find(parent!)?.name ?? "?")")"
                 + (photos.isEmpty ? "" : " with \(photos.count) photo\(photos.count == 1 ? "" : "s")"))
        return id
    }

    func renameAlbum(_ id: UUID, to name: String) {
        renamingAlbum = nil
        let old = albums.find(id)?.name
        albums.rename(id, to: name)
        guard albums.find(id)?.name != old else { return }
        saveAlbums()
        Self.log("collection renamed \(old ?? "?") → \(albums.find(id)?.name ?? "?")")
    }

    /// Deletes the collection and those inside it; the photos stay where they are.
    func deleteAlbum(_ id: UUID) {
        let inside = albums.descendants(of: id)
        guard let gone = albums.delete(id) else { return }
        expandedAlbums.subtract(inside)
        saveAlbums()
        Self.log("collection deleted: \(gone.name)")
        if let open = album, inside.contains(open) {
            source = roots.first.map { .folder($0) }
        } else if album != nil {
            listFolder()            // a nested one shown inside the open collection went
        }
    }

    /// Nests a collection inside another, or (nil) moves it to the top.
    func moveAlbum(_ id: UUID, into parent: UUID?) {
        guard albums.move(id, into: parent) else { return }
        if let parent { expandedAlbums.insert(parent) }
        saveAlbums()
        Self.log("collection moved: \(albums.find(id)?.name ?? "?") into \(parent.flatMap { albums.find($0)?.name } ?? "the top level")")
        if album != nil, includeSubfolders { listFolder() }
    }

    /// Adds photos (the selection, when `url` is in it) to a collection.
    func addToAlbum(_ id: UUID, for url: URL?) {
        addPhotos(targets(for: url), to: id)
    }

    func addPhotos(_ photos: [URL], to id: UUID) {
        guard let c = albums.find(id), !photos.isEmpty else { return }
        let added = albums.add(photos, to: id)
        saveAlbums()
        Self.log("added \(added) of \(photos.count) photo\(photos.count == 1 ? "" : "s") to \(c.name)")
        notify(added == 0 ? "Already in \(c.name)" : "Added \(added) to \(c.name)")
        if added > 0, showsAlbum(id) { listFolder() }
    }

    /// Takes the photos that can't be found (not those on a volume that
    /// isn't connected) out of a collection and the ones nested in it. The
    /// disk is checked off the main thread; undo puts them back.
    func removeMissingPhotos(from id: UUID) {
        guard let c = albums.find(id) else { return }
        let paths = c.allPaths
        Task.detached(priority: .userInitiated) {
            // Checked by file: a virtual copy goes with its photo's.
            let files = Set(paths.map(PhotoCollections.filePath(ofKey:)))
            var missing = MissingPhotos.find(files.sorted()) { FileManager.default.fileExists(atPath: $0) }
            let goneFiles = Set(missing.gone)
            missing.gone = paths.filter { goneFiles.contains(PhotoCollections.filePath(ofKey: $0)) }
            await MainActor.run {
                guard !missing.gone.isEmpty else {
                    self.notify(missing.offline.isEmpty ? "Every photo in \(c.name) is there"
                                : "The missing photos in \(c.name) are on a disk that isn't connected")
                    return
                }
                var removed = 0
                self.undoableCollections("Remove Missing Photos") {
                    removed = self.albums.removeEverywhere(Set(missing.gone), under: id)
                }
                self.saveAlbums()
                self.notify("Removed \(removed) missing photo\(removed == 1 ? "" : "s") from \(c.name)")
                if self.showsAlbum(id) { self.listFolder() }
            }
        }
    }

    /// Takes photos (the selection, when `url` is in it) out of the open collection.
    func removeFromOpenAlbum(for url: URL?) {
        guard let id = album, let c = albums.find(id) else { return }
        let photos = targets(for: url)
        let removed = albums.remove(photos, from: id)
        saveAlbums()
        Self.log("removed \(removed) photo\(removed == 1 ? "" : "s") from \(c.name)")
        // Still shown if a nested collection holds them.
        let stillShown = Set(includeSubfolders ? (albums.find(id)?.allPaths ?? []) : [])
        dropFromList(Set(photos.filter { !stillShown.contains(PhotoCollections.key($0)) }))
    }

    /// What dragging a thumbnail carries: the selection, if it's in it.
    func dragPayload(for url: URL) -> LibraryDrag {
        .photos(targets(for: url).map(PhotoCollections.key))
    }

    /// Something dropped on a collection (nil: on the Collections heading).
    func drop(_ items: [LibraryDrag], onto target: UUID?) -> Bool {
        var handled = false
        for item in items {
            switch item {
            case .photos(let paths):
                let photos = paths.map(PhotoCollections.url(forKey:))
                if let target { addPhotos(photos, to: target) } else { newAlbum(with: photos) }
                handled = true
            case .album(let id):
                guard id != target else { continue }
                moveAlbum(id, into: target)
                handled = true
            }
        }
        return handled
    }

    /// Whether a drop of these items onto `target` would do anything.
    func canDrop(_ items: [LibraryDrag], onto target: UUID?) -> Bool {
        items.contains { item in
            switch item {
            case .photos: true
            case .album(let id):
                if let target { !albums.descendants(of: id).contains(target) }
                else { albums.parent(of: id) != nil }
            }
        }
    }
}
