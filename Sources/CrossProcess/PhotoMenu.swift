import AppKit
import Sidecar
import SwiftUI

/// A thumbnail's right-click menu. On a selected photo it acts on the whole
/// selection; on another photo, on that photo alone.
struct PhotoMenu: View {
    let model: DevelopModel
    let url: URL
    /// The grid offers Open (into the loupe); the film strip is already there.
    var canOpen = true

    var body: some View {
        let count = model.targetCount(for: url)
        let photos = count > 1 ? " \(count) Photos" : ""
        if canOpen {
            Button("Open") { model.open(url) }
            Divider()
        }
        Menu(count > 1 ? "Rate \(count) Photos" : "Rating") {
            ForEach(0...5, id: \.self) { n in
                Button(n == 0 ? "No Stars" : String(repeating: "★", count: n)) { model.setStars(n, for: url) }
            }
        }
        Button("Pick" + photos) { model.setFlag(.pick, for: url) }
        Button("Reject" + photos) { model.setFlag(.reject, for: url) }
        Button("Unflag" + photos) { model.setFlag(.none, for: url) }
        Divider()
        Button("Copy Edits") { model.copyEdits(from: url) }
        Button("Paste Edits" + (count > 1 ? " to\(photos)" : "")) { model.pasteEdits(onto: url) }
            .disabled(model.copiedEdits == nil)
        if count > 1, let open = model.selection {
            Button("Sync Edits from \(open.deletingPathExtension().lastPathComponent)") { model.syncEdits() }
        }
        Button("Reset Edits" + (count > 1 ? " on\(photos)" : "")) { model.resetEdits(for: url) }
        if !model.presets.isEmpty {
            Menu(count > 1 ? "Apply Preset to\(photos)" : "Apply Preset") {
                ForEach(model.presets) { entry in
                    Button(entry.section.map { "\($0) / \(entry.name)" } ?? entry.name) {
                        model.usePreset(entry, on: url)
                    }
                }
            }
        }
        Divider()
        Button(count > 1 ? "Create \(count) Virtual Copies" : "Create Virtual Copy") {
            model.createVirtualCopies(for: url)
        }
        Divider()
        Menu(count > 1 ? "Add \(count) Photos to Collection" : "Add to Collection") {
            Button("New Collection…") { model.newAlbum(with: model.targets(for: url)) }
            if !model.albums.top.isEmpty {
                Divider()
                AlbumMenuItems(albums: model.albums.top, model: model, url: url)
            }
        }
        if let open = model.album, let name = model.albums.find(open)?.name {
            Button("Remove" + photos + " from \(name)") { model.removeFromOpenAlbum(for: url) }
        }
        Divider()
        Button("Export" + photos + "…") { model.exportSelected(.saved, for: url) }
            .disabled(model.exporting)
        Button("Show in Finder") {
            let files = model.targets(for: url).map(\.originalPhoto)
            NSWorkspace.shared.activateFileViewerSelecting(Array(NSOrderedSet(array: files)) as? [URL] ?? files)
        }
        Divider()
        // A virtual copy is removed, not trashed: the file is its photo's.
        let allCopies = model.targets(for: url).allSatisfy(\.isVirtualCopy)
        Button(allCopies ? (count > 1 ? "Remove \(count) Virtual Copies…" : "Remove Virtual Copy…")
               : "Move" + photos + " to Trash…") { model.confirmTrashing(for: url) }
            .disabled(model.trashing)
    }
}

/// Collections as menu items: one with collections inside it is a submenu
/// that can still take the photos itself.
private struct AlbumMenuItems: View {
    let albums: [PhotoCollection]
    let model: DevelopModel
    let url: URL

    var body: some View {
        ForEach(albums) { album in
            if album.children.isEmpty {
                Button(album.name) { model.addToAlbum(album.id, for: url) }
            } else {
                Menu(album.name) {
                    Button("Add to \(album.name)") { model.addToAlbum(album.id, for: url) }
                    Divider()
                    AlbumMenuItems(albums: album.children, model: model, url: url)
                }
            }
        }
    }
}

extension View {
    /// Drags the photo, or the whole selection when it's in it, onto a
    /// collection in the sidebar.
    func photoDrag(model: DevelopModel, url: URL) -> some View {
        draggable(model.dragPayload(for: url)) {
            let count = model.targetCount(for: url)
            Label(count > 1 ? "\(count) Photos" : url.deletingPathExtension().lastPathComponent,
                  systemImage: count > 1 ? "photo.on.rectangle" : "photo")
                .font(.system(size: 12, weight: .medium))
                .padding(.horizontal, 8)
                .padding(.vertical, 5)
                .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 6))
        }
    }
}
