import Foundation
import Sidecar
import SwiftUI

/// The sidebar: the folders you added, browsable as a tree, and right under
/// them, past a line, the smart collections drawn from all of them. One list,
/// so the collections follow however long the tree is. Each folder level is
/// listed only when its parent row appears, off the main thread, so a large
/// library on a NAS costs one directory listing per visible folder.
struct FolderTree: View {
    @Bindable var model: DevelopModel
    /// Between a section's heading and its first row.
    static let headingGap: CGFloat = 4

    var body: some View {
        List(selection: $model.source) {
            Section {
                ForEach(model.roots, id: \.self) { root in
                    FolderRow(url: root, model: model, isRoot: true)
                }
            } header: {
                SidebarHeading(title: "Folders", lineAbove: false) {
                    HeadingButton(title: "Add Folder…", help: "Add a folder to the sidebar (⌘O)") { model.chooseFolder() }
                }
            }
            Section {
                ForEach(SmartCollection.allCases) { collection in
                    SmartCollectionRow(collection: collection, count: model.collectionCounts[collection])
                        .tag(LibrarySource.collection(collection))
                }
            } header: {
                SidebarHeading(title: "Smart Folders") { EmptyView() }
            }
            Section {
                ForEach(model.albums.top) { album in
                    AlbumRow(album: album, model: model)
                }
                if model.albums.top.isEmpty {
                    Text("Drag photos here to make a collection.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.vertical, 2)
                        .background(emptyTargeted ? Color.primary.opacity(0.12) : .clear,
                                    in: RoundedRectangle(cornerRadius: 4))
                        .dropDestination(for: LibraryDrag.self) { items, _ in
                            model.drop(items, onto: nil)
                        } isTargeted: { emptyTargeted = $0 }
                }
            } header: {
                CollectionsHeader(model: model)
            }
        }
        .listStyle(.sidebar)
        // Small rows, icons and text (11 pt), as the edit panel is.
        .environment(\.sidebarRowSize, .small)
        .task(id: "\(model.roots)#\(model.treeRevision)") {
            model.checkFolders()
            model.refreshCollections()
            model.watchFolders()
            model.watchUnmounts()
            model.refreshEjectableVolumes()
        }
        // Back from Finder or another app: photos may have come or gone.
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            model.checkFolders(soon: true)
            // Changes made on another computer, which the folder watch can't see.
            model.recheckOpen()
            model.folderColorsRevision += 1   // a colour set in Finder meanwhile
            model.loadPresets()               // presets renamed or grouped in Finder
            model.refreshLookLibrary()        // looks added, renamed or removed in Finder
        }
        // A drive or network volume connected or ejected: its folders come back, or go unavailable.
        .onReceive(NSWorkspace.shared.notificationCenter.publisher(for: NSWorkspace.didMountNotification)) { _ in
            model.checkFolders()
            model.refreshEjectableVolumes()
        }
        .onReceive(NSWorkspace.shared.notificationCenter.publisher(for: NSWorkspace.didUnmountNotification)) { _ in
            model.checkFolders()
            model.refreshEjectableVolumes()
        }
        .confirmationDialog(deleteTitle, isPresented: deleteAsked, titleVisibility: .visible) {
            Button("Delete", role: .destructive) {
                if let id = model.deletingAlbum { model.deleteAlbum(id) }
                model.deletingAlbum = nil
            }
            Button("Cancel", role: .cancel) { model.deletingAlbum = nil }
        } message: {
            Text(deleteMessage)
        }
    }

    @State private var emptyTargeted = false

    private var deleteAsked: Binding<Bool> {
        Binding { model.deletingAlbum != nil } set: { if !$0 { model.deletingAlbum = nil } }
    }

    private var deleteTitle: String {
        "Delete “\(model.deletingAlbum.flatMap { model.albums.find($0)?.name } ?? "")”?"
    }

    private var deleteMessage: String {
        guard let c = model.deletingAlbum.flatMap({ model.albums.find($0) }) else { return "" }
        let nested = c.children.isEmpty ? ""
            : " The \(c.children.count == 1 ? "collection" : "\(c.children.count) collections") inside it go too."
        return "The photos stay where they are on disk." + nested
    }
}

/// A section's heading: a line across the sidebar above it (but the first),
/// the title, and an optional button at the right, set in from the edge
/// the way the rows' counts are.
private struct SidebarHeading<Accessory: View>: View {
    let title: String
    var lineAbove = true
    var targeted = false
    @ViewBuilder let accessory: Accessory

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            if lineAbove {
                // Across the whole sidebar, past the list's own insets.
                Divider().padding(.horizontal, -40)
            }
            HStack {
                Text(title)
                Spacer()
                accessory
            }
            // The first heading: in the old look the list starts right at
            // the line under the toolbar, so it gets the room the edit
            // panel's first heading has.
            .padding(.top, lineAbove ? 14 : ClassicLook.isOn ? 10 : 0)
            .padding(.bottom, FolderTree.headingGap)
            .padding(.trailing, 8)
            .contentShape(Rectangle())
            .background(targeted ? Color.primary.opacity(0.12) : .clear, in: RoundedRectangle(cornerRadius: 4))
        }
    }
}

/// The small + at the right of a heading.
private struct HeadingButton: View {
    let title: String
    let help: String
    let action: () -> Void

    var body: some View {
        // Muted like the heading beside it, as the edit panel's chevrons are.
        Button(action: action) {
            Image(systemName: "plus")
                .font(.system(size: 10, weight: .semibold))
                .foregroundStyle(.secondary)
                .frame(width: 16, height: 16)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(title)
        .help(help)
    }
}

/// "Collections", with a button for a new one. Photos dropped on it make a
/// new collection; a nested collection dropped on it moves to the top.
private struct CollectionsHeader: View {
    let model: DevelopModel
    @State private var targeted = false

    var body: some View {
        SidebarHeading(title: "Collections", targeted: targeted) {
            HeadingButton(title: "New Collection", help: "New Collection (⌘N)") { model.newAlbum() }
        }
        .dropDestination(for: LibraryDrag.self) { items, _ in
            model.drop(items, onto: nil)
        } isTargeted: { targeted = $0 }
    }
}

/// A collection: its name (or a field to type one), how many photos it
/// shows, and the collections inside it. Photos and other collections can be
/// dropped on it; it can itself be dragged into another.
private struct AlbumRow: View {
    let album: PhotoCollection
    let model: DevelopModel
    @State private var targeted = false

    var body: some View {
        if album.children.isEmpty {
            label
        } else {
            DisclosureGroup(isExpanded: expanded) {
                ForEach(album.children) { AlbumRow(album: $0, model: model) }
            } label: {
                label
            }
        }
    }

    private var expanded: Binding<Bool> {
        Binding {
            model.expandedAlbums.contains(album.id)
        } set: { open in
            if open { model.expandedAlbums.insert(album.id) } else { model.expandedAlbums.remove(album.id) }
        }
    }

    private var label: some View {
        HStack {
            if model.renamingAlbum == album.id {
                Label {
                    AlbumNameField(album: album, model: model)
                } icon: {
                    Image(systemName: "rectangle.stack").sidebarIcon()
                }
            } else {
                Label { Text(album.name).lineLimit(1) } icon: { Image(systemName: "rectangle.stack").sidebarIcon() }
            }
            Spacer()
            let count = model.albumCount(album)
            if count > 0 {
                SidebarCount(count: count)
            }
        }
        .tag(LibrarySource.album(album.id))
        .background(targeted ? Color.primary.opacity(0.12) : .clear, in: RoundedRectangle(cornerRadius: 4))
        .draggable(LibraryDrag.album(album.id)) {
            Label(album.name, systemImage: "rectangle.stack")
                .padding(6)
                .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 6))
        }
        .dropDestination(for: LibraryDrag.self) { items, _ in
            model.drop(items, onto: album.id)
        } isTargeted: { targeted = $0 && model.albums.find(album.id) != nil }
        .contextMenu {
            Button("New Collection Inside") { model.newAlbum(in: album.id) }
            Button("Rename") { model.renamingAlbum = album.id }
            if model.albums.parent(of: album.id) != nil {
                Button("Move to Top Level") { model.moveAlbum(album.id, into: nil) }
            }
            Divider()
            Button("Remove Missing Photos from Collection") { model.removeMissingPhotos(from: album.id) }
                .help("Takes out photos that were moved or deleted; photos on a disk that isn't connected stay")
            Divider()
            Button("Delete Collection…") { model.deletingAlbum = album.id }
        }
    }
}

/// Typing a collection's name: Return keeps it, Escape leaves it as it was,
/// clicking away keeps what was typed.
private struct AlbumNameField: View {
    let album: PhotoCollection
    let model: DevelopModel
    @State private var name = ""
    @FocusState private var focused: Bool

    var body: some View {
        TextField("Name", text: $name)
            .textFieldStyle(.plain)
            .focused($focused)
            .onAppear {
                name = album.name
                DispatchQueue.main.async { focused = true }
            }
            .onSubmit { model.renameAlbum(album.id, to: name) }
            .onExitCommand { model.renamingAlbum = nil }
            .onChange(of: focused) { _, now in
                if !now, model.renamingAlbum == album.id { model.renameAlbum(album.id, to: name) }
            }
    }
}

/// A smart collection, with how many photos it holds.
private struct SmartCollectionRow: View {
    let collection: SmartCollection
    let count: Int?

    var body: some View {
        HStack {
            // A folder like the others, with a gear: its photos are gathered by a rule.
            Label { Text(collection.title).lineLimit(1) } icon: { Image(systemName: "folder.badge.gearshape").sidebarIcon() }
            Spacer()
            if let count, count > 0 {
                SidebarCount(count: count)
            }
        }
        .help(collection.rule)
    }
}

/// One folder: its name, how many raws it holds (with its subfolders', when
/// those are shown), and its subfolders, all from the saved folder index.
private struct FolderRow: View {
    let url: URL
    let model: DevelopModel
    var isRoot = false
    @State private var expanded = false

    private var key: String { FolderIndex.key(url) }

    var body: some View {
        let entry = model.folderIndex.folders[key]
        Group {
            if let entry, !entry.subfolders.isEmpty {
                DisclosureGroup(isExpanded: $expanded) {
                    ForEach(entry.subfolders, id: \.self) { name in
                        FolderRow(url: url.appendingPathComponent(name, isDirectory: true), model: model)
                    }
                } label: {
                    label(entry)
                }
            } else {
                label(entry)
            }
        }
        // A folder the index hasn't reached yet is listed now, ahead of the check.
        .task(id: key) { if entry == nil { model.indexFolderNow(url) } }
        .task(id: "\(key)#\(model.folderColorsRevision)") { await model.readFolderColor(url) }
    }

    private func label(_ entry: FolderIndex.Entry?) -> some View {
        let color = model.folderColor(url)
        let unavailable = model.unavailability(of: url)
        // As Finder's sidebar: an eject button on a drive or network volume.
        let volume = isRoot && unavailable == nil ? model.ejectableVolumes[key] : nil
        return HStack {
            Label {
                HStack(spacing: 5) {
                    Text(url.lastPathComponent).lineLimit(1)
                        .foregroundStyle(unavailable == nil ? .primary : .secondary)
                    // As Finder marks a coloured folder: a dot after its name.
                    if color != .none {
                        Circle().fill(color.color).frame(width: 7, height: 7)
                            .accessibilityLabel("\(color.name) color")
                    }
                }
            } icon: {
                // The sidebar folder marked, not each folder under it: one
                // mark says the whole volume is away.
                if isRoot, let unavailable {
                    Image(systemName: unavailable.symbol).sidebarIcon()
                } else {
                    Image(systemName: "folder").sidebarIcon().opacity(unavailable == nil ? 1 : 0.5)
                }
            }
            Spacer()
            if let entry {
                let count = model.includeSubfolders ? model.folderTotals[key] ?? entry.raws : entry.raws
                SidebarCount(count: count)
            }
            if let volume {
                EjectButton(volume: volume, model: model)
            }
        }
        .help(unavailable.map { $0.explain("This folder") + " Its photos show as they were last seen." } ?? "")
        .tag(LibrarySource.folder(url))
        .contextMenu {
            Menu("Color") {
                ForEach([FinderColor.none] + FinderColor.choices) { choice in
                    Button {
                        model.setFolderColor(choice, for: url)
                    } label: {
                        Label { Text(choice.name) } icon: { Image(nsImage: choice.menuImage(current: choice == color)) }
                    }
                }
            }
            Button("Show in Finder") { NSWorkspace.shared.activateFileViewerSelecting([url]) }
                .disabled(unavailable != nil)
            if isRoot {
                Divider()
                if let volume {
                    Button("Eject \u{201C}\(volume.name)\u{201D}") { model.eject(volume) }
                        .disabled(model.ejecting.contains(volume.url.path))
                }
                Button("Remove from Sidebar") { model.remove(root: url) }
            }
        }
    }
}

/// How many photos a row holds: small and faint, as the status bar's text is,
/// so the names lead.
private struct SidebarCount: View {
    let count: Int

    var body: some View {
        Text(count.formatted())
            .font(.system(size: 10).monospacedDigit())
            .foregroundStyle(.tertiary)
    }
}

/// Ejects a sidebar folder's drive or network volume, after saving edits
/// and stopping reads from it (DevelopModel+Eject).
private struct EjectButton: View {
    let volume: EjectableVolume
    let model: DevelopModel

    var body: some View {
        let busy = model.ejecting.contains(volume.url.path)
        Button {
            model.eject(volume)
        } label: {
            Image(systemName: "eject.fill")
                .font(.system(size: 9))
                .foregroundStyle(.secondary)
                .opacity(busy ? 0.4 : 1)
        }
        .buttonStyle(.borderless)
        .disabled(busy)
        .help("Eject \u{201C}\(volume.name)\u{201D}. Edits are saved first; its photos stay in the library, shown as they were last seen, until it's connected again.")
        .accessibilityLabel("Eject \(volume.name)")
    }
}

extension Image {
    /// A sidebar row's icon in the accent colour, set here rather than left to
    /// the sidebar list. Left to the list, the icon takes its vibrant accent
    /// tint, which Mission Control's picture of the window leaves out when the
    /// app is in front: the rows showed a blank gap where each icon goes.
    func sidebarIcon() -> some View {
        foregroundStyle(Color.accentColor)
    }
}
