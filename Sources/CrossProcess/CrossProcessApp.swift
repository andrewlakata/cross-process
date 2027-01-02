import AppKit
import ColorPipeline
import RawDecode
import Sidecar
import SwiftUI
import Lenses

/// A minimal preview window over the pipeline, for looking at renders while
/// the real app is designed. Run it with an optional folder and look:
///
///     swift run -c release CrossProcess [folder] [--look <converted look folder>]
///
/// A folder given at launch is added to the sidebar; folders added there
/// are remembered.
@main
struct CrossProcessApp: App {
    @AppStorage("showStatusBar") private var showStatusBar = true
    // Settings from the app's previous bundle ID first: the model reads them.
    @State private var model: DevelopModel = {
        SettingsMigration.run()
        return DevelopModel()
    }()
    @AppStorage("panelMode") private var panelMode = PanelMode.edit

    init() {
        // Launched from the command line there is no app bundle, so ask for a
        // regular Dock icon and bring the window forward.
        // A folder given on the command line is ours to read; left to AppKit
        // it becomes a request to open a document, and SwiftUI then opens no
        // window at all.
        UserDefaults.standard.register(defaults: ["NSTreatUnknownArgumentsAsOpen": "NO"])
        Monochrome.register()
        AppAppearance.apply()
        DiskCache.shared.start()
        _ = AppUpdater.shared  // starts Sparkle's daily check
        DevelopModel.log("launched")
        NSApplication.shared.setActivationPolicy(.regular)
        DispatchQueue.main.async { NSApplication.shared.activate() }
    }

    var body: some Scene {
        WindowGroup("Cross Process") {
            ContentView(model: model)
                .frame(minWidth: 1100, minHeight: 700)
                .task {
                    DevelopModel.log("window open")
                    applyLaunchArguments()
                }
        }
        .commands {
            CommandGroup(replacing: .newItem) {
                Button("Import Photos…") { model.showingImport = true }.keyboardShortcut("i", modifiers: [.command, .shift])
                Button("Add Folder…") { model.chooseFolder() }.keyboardShortcut("o")
                Button("New Collection") { model.newAlbum() }.keyboardShortcut("n")
                Button(model.selectedCount > 1 ? "New Collection with \(model.selectedCount) Photos"
                       : "New Collection with Photo") {
                    model.newAlbum(with: model.selectedPhotos)
                }
                    .keyboardShortcut("n", modifiers: [.command, .shift])
                    .disabled(model.selection == nil)
                Divider()
                Button(model.selectedCount > 1 ? "Export \(model.selectedCount) Photos…" : "Export Photo…") {
                    model.exportSelected(.saved)
                }
                    .keyboardShortcut("e")
                    .disabled(model.selection == nil || model.exporting)
                Divider()
                UpdateMenuItem(updater: AppUpdater.shared)
            }
            // ⌘Z and ⇧⌘Z undo and redo photo changes, except while typing:
            // a text field undoes its own typing. Fixed names, so SwiftUI
            // keeps their shortcuts; the status bar names what was undone.
            // (The key monitor handles ⌘Z and ⇧⌘Z first, outside text fields.)
            CommandGroup(replacing: .undoRedo) {
                Button("Undo") {
                    if Self.typing { Self.sendToText(Selector(("undo:"))) } else { model.undo() }
                }
                .keyboardShortcut("z")
                Button("Redo") {
                    if Self.typing { Self.sendToText(Selector(("redo:"))) } else { model.redo() }
                }
                .keyboardShortcut("z", modifiers: [.command, .shift])
            }
            // ⌘C and ⌘V copy and paste a photo's edits, except while typing:
            // a text field (the import sheet's, Settings) gets them as usual.
            CommandGroup(replacing: .pasteboard) {
                Button("Cut") { Self.sendToText(#selector(NSText.cut(_:))) }
                    .keyboardShortcut("x")
                Button("Copy") {
                    if Self.typing { Self.sendToText(#selector(NSText.copy(_:))) } else { model.copyEdits() }
                }
                .keyboardShortcut("c")
                Button("Paste") {
                    if Self.typing { Self.sendToText(#selector(NSText.paste(_:))) } else { model.pasteEdits() }
                }
                .keyboardShortcut("v")
                Button("Select All") {
                    if Self.typing || model.showingImport { Self.sendToText(#selector(NSText.selectAll(_:))) }
                    else { model.selectAll() }
                }
                .keyboardShortcut("a")
                Button("Deselect Others") { model.clearExtraSelection() }
                    .keyboardShortcut("d")
                    .disabled(model.extraSelection.isEmpty)
            }
            CommandMenu("Photo") {
                Button("Previous Photo") { model.selectPrevious() }.keyboardShortcut(.leftArrow, modifiers: .command)
                Button("Next Photo") { model.selectNext() }.keyboardShortcut(.rightArrow, modifiers: .command)
                Divider()
                // Single keys, as in other photo apps. Off while the import
                // sheet is up, or they would swallow typing in its fields.
                Group {
                    ForEach(0...5, id: \.self) { n in
                        Button(n == 0 ? "No Stars" : "\(n) Star\(n == 1 ? "" : "s")") { model.setStars(n) }
                            .keyboardShortcut(KeyEquivalent(Character("\(n)")), modifiers: [])
                    }
                    Divider()
                    Button("Pick") { model.setFlag(.pick) }.keyboardShortcut("p", modifiers: [])
                    Button("Reject") { model.setFlag(.reject) }.keyboardShortcut("x", modifiers: [])
                    Button("Unflag") { model.setFlag(.none) }.keyboardShortcut("u", modifiers: [])
                }
                .disabled(model.showingImport || model.selection == nil)
                Divider()
                Button(model.selectedCount > 1 ? "Create \(model.selectedCount) Virtual Copies" : "Create Virtual Copy") {
                    model.createVirtualCopies()
                }
                    .keyboardShortcut("'", modifiers: .command)
                    .disabled(model.showingImport || model.selection == nil)
                Divider()
                // In the grid, the loupe and the crop panel alike: every selected photo.
                Group {
                    Button("Rotate Left") { model.rotateSelected(clockwise: false) }
                        .keyboardShortcut("l", modifiers: .command)
                    Button("Rotate Right") { model.rotateSelected(clockwise: true) }
                        .keyboardShortcut("r", modifiers: .command)
                }
                .disabled(model.showingImport || model.selection == nil)
                Divider()
                // Also ⌘C and ⌘V, when no text field has the keyboard.
                Button("Copy Edits") { model.copyEdits() }
                    .disabled(model.selection == nil)
                Button(model.selectedCount > 1 ? "Paste Edits to \(model.selectedCount) Photos" : "Paste Edits") {
                    model.pasteEdits()
                }
                .disabled(!model.canPasteEdits)
                Button("Sync Edits to Selected") { model.syncEdits() }
                    .keyboardShortcut("s", modifiers: [.command, .shift])
                    .disabled(model.extraSelection.isEmpty)
                Button("Reset Edits") { model.resetDevelop() }.keyboardShortcut("r", modifiers: [.command, .shift])
                    .disabled(!model.canReset)
            }
            CommandGroup(before: .sidebar) {
                Group {
                    Button("Grid") { model.layout = .grid }.keyboardShortcut("g", modifiers: [])
                    Button("Loupe") { model.layout = .loupe }.keyboardShortcut("e", modifiers: [])
                }
                .disabled(model.showingImport)
                Button("Edit Sliders") { panelMode = .edit }.keyboardShortcut("1")
                Button("Crop & Straighten") { panelMode = .crop }.keyboardShortcut("2")
                Button("Photo Info") { panelMode = .info }.keyboardShortcut("3")
                Button("Export Settings") { panelMode = .export }.keyboardShortcut("4")
                Divider()
                Button(model.showsFilterRules ? "Hide Filter Rules" : "Filter…") {
                    if model.showsFilterRules { model.showsFilterRules = false }
                    else { model.layout = .grid; model.showsFilterRules = true }
                }
                .keyboardShortcut("f")
                .disabled(model.showingImport)
                Menu("Sort By") {
                    Picker("Sort By", selection: Binding(get: { model.sort }, set: { model.sort = $0 })) {
                        ForEach(PhotoSort.allCases) { Text($0.title(inCollection: model.isCollection)).tag($0) }
                    }
                    .pickerStyle(.inline)
                    Picker("Order", selection: Binding(get: { model.sortAscending }, set: { model.sortAscending = $0 })) {
                        Text(model.sort.orderTitle(ascending: true)).tag(true)
                        Text(model.sort.orderTitle(ascending: false)).tag(false)
                    }
                    .pickerStyle(.inline)
                }
                .disabled(model.showingImport)
                Toggle("Show Photos in Subfolders",
                       isOn: Binding(get: { model.includeSubfolders }, set: { model.includeSubfolders = $0 }))
                // As Finder's View > Show Status Bar, and its shortcut.
                Toggle("Show Status Bar", isOn: $showStatusBar).keyboardShortcut("/")
                Divider()
                // Only in the loupe; ⌘= also zooms in (DevelopModel's key monitor).
                Group {
                    // U and Y are handled by DevelopModel's key monitor; the
                    // shortcuts here are shown in the menu. Names stay put
                    // (a checkmark shows which is on): a renamed item loses
                    // its shortcut.
                    Toggle("Show Before Edits", isOn: Binding(get: { model.viewMode == .before },
                                                              set: { _ in model.toggleBefore() }))
                        .keyboardShortcut("u", modifiers: [])
                    Toggle("Before and After Side by Side", isOn: Binding(get: { model.viewMode == .sideBySide },
                                                                          set: { _ in model.toggleCompare() }))
                        .keyboardShortcut("y", modifiers: [])
                    Divider()
                    Button("Zoom In") { model.zoomIn() }.keyboardShortcut("+", modifiers: .command)
                    Button("Zoom Out") { model.zoomOut() }.keyboardShortcut("-", modifiers: .command)
                    Button("Zoom to Fit") { model.zoomToFit() }.keyboardShortcut("0", modifiers: .command)
                }
                .disabled(model.showingImport || model.layout != .loupe)
                // F and Esc are handled by DevelopModel's key monitor; shown here.
                Toggle("Full Screen Preview", isOn: Binding(get: { model.fullScreenPreview },
                                                            set: { _ in model.toggleFullScreenPreview() }))
                    .keyboardShortcut("f", modifiers: [])
                    .disabled(model.showingImport || (model.selection == nil && !model.fullScreenPreview))
                Divider()
            }
            CommandGroup(replacing: .help) {
                Button("Getting Started") { model.showingWelcome = true }
            }
            UpdateCommands(updater: AppUpdater.shared)
        }
        Settings { SettingsView(model: model) }
    }

    /// Whether a text field has the keyboard.
    @MainActor static var typing: Bool { NSApp.keyWindow?.firstResponder is NSText }

    @MainActor static func sendToText(_ action: Selector) {
        if !NSApp.sendAction(action, to: nil, from: nil) { NSSound.beep() }
    }

    @MainActor private func applyLaunchArguments() {
        var args = Array(CommandLine.arguments.dropFirst())
        if let i = args.firstIndex(of: "--look"), i + 1 < args.count {
            model.loadLook(URL(fileURLWithPath: args[i + 1]), asDefault: true)
            args.removeSubrange(i...(i + 1))
        }
        var openAlbum: String?
        if let i = args.firstIndex(of: "--open-collection"), i + 1 < args.count {
            openAlbum = args[i + 1]
            args.removeSubrange(i...(i + 1))
        }
        var collection: SmartCollection?
        if let i = args.firstIndex(of: "--collection"), i + 1 < args.count {
            collection = SmartCollection(rawValue: args[i + 1])
            args.removeSubrange(i...(i + 1))
        }
        if let folder = args.first(where: { !$0.hasPrefix("-") }) {
            model.add(root: URL(fileURLWithPath: folder, isDirectory: true))
        } else if let first = model.roots.first {
            model.folder = first
        }
        if let collection { model.source = .collection(collection) }
        if let openAlbum, let found = model.albums.flattened.first(where: { $0.collection.name == openAlbum }) {
            model.source = .album(found.collection.id)
        }
    }
}

struct ContentView: View {
    @Bindable var model: DevelopModel
    @Environment(\.openSettings) private var openSettings
    @State private var importer = ImportModel()
    @AppStorage("panelMode") private var panelMode = PanelMode.edit
    /// The panel the loupe had, to go back to when the grid closes.
    @AppStorage("loupePanelMode") private var loupePanelMode = PanelMode.edit
    @AppStorage("showStatusBar") private var showStatusBar = true

    var body: some View {
        // The status bar runs the width of the window, under all three columns.
        VStack(spacing: 0) {
            splitView
            if showStatusBar { StatusBar(model: model, importer: importer) }
        }
            .background(WindowReader { model.mainWindow = $0 })
            // F: the photo alone on black, over everything.
            .overlay {
                if model.fullScreenPreview {
                    FullScreenPreview(model: model).ignoresSafeArea()
                }
            }
            .onChange(of: model.fullScreenPreview) { updateCropping() }
            // The grid opens on the photo's details; the loupe goes back to
            // whatever it showed. Edit and Export stay a click away in both.
            .onChange(of: model.layout) { old, new in
                if new == .grid, old != .grid {
                    loupePanelMode = panelMode
                    panelMode = .info
                } else if old == .grid, new != .grid {
                    panelMode = loupePanelMode
                }
                updateCropping()
            }
            // Cropping happens in the loupe: choosing it in the grid opens the photo.
            .onChange(of: panelMode) {
                if panelMode == .crop, model.layout == .grid, model.selection != nil {
                    loupePanelMode = .crop
                    model.layout = .loupe
                }
                updateCropping()
            }
            .onAppear { updateCropping() }
            .onChange(of: model.selection) { updateCropping() }
            .task { await snapshotWindowIfAsked() }
            .task { await model.undoSelfTestIfAsked() }
    }

    private func updateCropping() {
        model.cropping = panelMode == .crop && model.layout == .loupe && !model.fullScreenPreview
    }

    /// For checking the layout: CROSSPROCESS_SNAPSHOT=<file.png> saves a
    /// picture of the window, header included, a few seconds after launch;
    /// CROSSPROCESS_SNAPSHOT_SETTINGS=<file.png> opens Settings and saves one
    /// of that. The app draws its own views, so it needs no screen recording
    /// access (Metal and glass may draw flat).
    private func snapshotWindowIfAsked() async {
        let env = ProcessInfo.processInfo.environment
        guard env["CROSSPROCESS_SNAPSHOT"] != nil || env["CROSSPROCESS_SNAPSHOT_SETTINGS"] != nil else { return }
        // CROSSPROCESS_SNAPSHOT_DELAY=<seconds> waits longer, for a slow first photo.
        try? await Task.sleep(for: .seconds(env["CROSSPROCESS_SNAPSHOT_DELAY"].flatMap(Double.init) ?? 5))
        if let path = env["CROSSPROCESS_SNAPSHOT"], let window = model.mainWindow { Self.snapshot(window, to: path) }
        if let path = env["CROSSPROCESS_SNAPSHOT_SETTINGS"] {
            openSettings()
            try? await Task.sleep(for: .seconds(2))
            if let window = NSApp.windows.first(where: { $0.isVisible && $0 !== model.mainWindow && $0.contentView != nil }) {
                Self.snapshot(window, to: path)
            }
        }
    }

    private static func snapshot(_ window: NSWindow, to path: String) {
        guard let frame = window.contentView?.superview,
              let rep = frame.bitmapImageRepForCachingDisplay(in: frame.bounds) else { return }
        frame.cacheDisplay(in: frame.bounds, to: rep)
        try? rep.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: path))
        DevelopModel.log("snapshot \(path)")
    }

    private var splitView: some View {
        NavigationSplitView {
            FolderTree(model: model)
                .navigationSplitViewColumnWidth(min: 180, ideal: 230, max: 360)
        } detail: {
            VStack(spacing: 0) {
                // The line under the header.
                Divider()
                if let missing = model.albumMissing, let id = model.album {
                    MissingPhotosBar(missing: missing) { model.removeMissingPhotos(from: id) }
                    Divider()
                }
                if model.roots.isEmpty || model.showingWelcome {
                    WelcomeView(addFolder: { model.chooseFolder() },
                                importPhotos: { model.showingImport = true },
                                dropFolders: { $0.forEach { model.add(root: $0) } },
                                close: model.roots.isEmpty ? nil : { model.showingWelcome = false })
                } else {
                switch model.layout {
                case .grid:
                    GridView(model: model)
                case .loupe:
                    preview
                    Divider()
                    LoupeInfoBar(model: model)
                    Divider()
                    Filmstrip(model: model)
                }
                }
            }
            .sheet(isPresented: $model.showingImport) {
                ImportView(importer: importer) { folder, sidebar in model.finishImport(into: folder, sidebar: sidebar) }
            }
            .navigationTitle(model.selection?.photoName ?? model.sourceTitle ?? "Cross Process")
            .toolbar {
                ToolbarItem(placement: .primaryAction) {
                    Button("Import…", systemImage: "square.and.arrow.down") { model.showingImport = true }
                        .help("Import photos from a card or folder (⇧⌘I)")
                }
                ToolbarGap(flexible: false)
                // Toggle buttons, not a segmented control: no separator lines
                // come and go between the unselected ones.
                ToolbarItemGroup(placement: .primaryAction) {
                    ChoiceToggle(title: "Grid", symbol: "square.grid.2x2", value: LibraryLayout.grid,
                                 selection: $model.layout)
                        .help("All the photos (G)")
                    ChoiceToggle(title: "Loupe", symbol: "photo", value: LibraryLayout.loupe,
                                 selection: $model.layout)
                        .help("One photo (E)")
                }
            }
        }
        // The develop panel is a column of the window's own, top to bottom
        // and up through the header, as the folder sidebar is. (Inside the
        // detail column it would sit under the header.) It stays in the grid
        // too: sliding it in and out made the window rearrange the sidebar.
        .inspector(isPresented: .constant(true)) {
            VStack(spacing: 0) {
                Divider()
                DevelopPanel(model: model, mode: panelMode)
            }
            .inspectorColumnWidth(min: 290, ideal: 290, max: 290)
            // Header items of the panel's own give it its own part of the
            // header, so its border runs to the top of the window.
            .toolbar {
                ToolbarItemGroup(placement: .primaryAction) {
                    ChoiceToggle(title: "Edit", symbol: "slider.horizontal.3", value: PanelMode.edit,
                                 selection: $panelMode)
                        .help("Edit sliders (⌘1)")
                    // Cropping is done in the loupe: in the grid, Crop opens
                    // the selected photo to crop it (see onChange(of: panelMode)).
                    ChoiceToggle(title: "Crop", symbol: "crop", value: PanelMode.crop,
                                 selection: $panelMode)
                        .help(model.layout == .grid ? "Open the selected photo to crop and straighten it (⌘2)"
                              : "Crop and straighten (⌘2)")
                        .disabled(model.layout == .grid && model.selection == nil)
                    ChoiceToggle(title: "Info", symbol: "info.circle", value: PanelMode.info, selection: $panelMode)
                        .help("The photo's details (⌘3)")
                    ChoiceToggle(title: "Export", symbol: "square.and.arrow.up", value: PanelMode.export,
                                 selection: $panelMode)
                        .help("Export settings (⌘4)")
                }
                ToolbarGap(flexible: true)
                if panelMode == .edit {
                    ToolbarItem(placement: .primaryAction) {
                        Button("Reset Edits", systemImage: "arrow.counterclockwise") { model.resetDevelop() }
                            .help("Reset this photo's edits (⇧⌘R)")
                            .disabled(!model.canReset || model.cantEdit != nil)
                    }
                } else if panelMode == .crop {
                    ToolbarItem(placement: .primaryAction) {
                        Button("Reset Crop", systemImage: "arrow.counterclockwise") { model.resetCrop() }
                            .help("Back to the whole photo, unturned")
                            .disabled(!model.canResetCrop)
                    }
                }
            }
        }
    }

    private var preview: some View {
        ZStack {
            Surface.canvas.color
            // In full screen the renderer draws there instead.
            if let renderer = model.renderer, !model.fullScreenPreview {
                MetalPreview(renderer: renderer)
            }
            if model.cropping, model.hasImage, model.cropFrameRect != nil {
                CropOverlay(model: model)
            }
            if model.isListing || (model.isLoadingPhoto && !model.hasImage && !model.showingStandIn) {
                LoadingLabel(text: model.isListing ? "Finding photos…" : "Opening photo…")
            } else if !model.hasImage && !model.showingStandIn {
                Text(model.status).foregroundStyle(.secondary)
            }
        }
        .overlay(alignment: .topTrailing) {
            // Switching photos: the last one stays up until the next is ready.
            if model.isLoadingPhoto && (model.hasImage || model.showingStandIn) {
                ProgressView().controlSize(.small).padding(10).help("Opening photo…")
            }
        }
        .overlay(alignment: .top) {
            if let reason = model.cantEdit, model.showingStandIn {
                CantEditBadge(reason: reason)
            } else if model.hasImage {
                switch model.viewMode {
                case .edited: EmptyView()
                case .before: ViewBadge(text: "Before")
                case .sideBySide:
                    HStack(spacing: 0) {
                        ViewBadge(text: "Before").frame(maxWidth: .infinity)
                        ViewBadge(text: "After").frame(maxWidth: .infinity)
                    }
                }
            }
        }
        .overlay(alignment: .bottomTrailing) {
            PreviewControls(model: model)
                .padding(8)
                .disabled(!model.hasImage)
        }
    }
}

/// Hands over the window this view is in, once it is in one.
struct WindowReader: NSViewRepresentable {
    let found: (NSWindow) -> Void

    func makeNSView(context: Context) -> NSView { Reader(found: found) }
    func updateNSView(_ view: NSView, context: Context) {}

    final class Reader: NSView {
        let found: (NSWindow) -> Void
        init(found: @escaping (NSWindow) -> Void) {
            self.found = found
            super.init(frame: .zero)
        }
        required init?(coder: NSCoder) { nil }
        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            if let window { found(window) }
        }
    }
}

/// The loading dots with a line under it, for the preview and grid.
struct LoadingLabel: View {
    let text: String

    var body: some View {
        VStack(spacing: 10) {
            LoadingDots(size: 28)
            Text(text).font(.callout).foregroundStyle(.secondary)
        }
    }
}

/// Zoom, before and side by side: small, in the preview's corner.
private struct PreviewControls: View {
    @Bindable var model: DevelopModel

    var body: some View {
        HStack(spacing: 2) {
            button("minus.magnifyingglass", on: false, help: "Zoom out (⌘−)") { model.zoomOut() }
                .disabled(model.zoom == nil)
            Button { model.zoomToFit() } label: {
                Text(model.zoomText)
                    .font(.system(size: 10, weight: .medium).monospacedDigit())
                    .frame(width: 34, height: 18)
                    .contentShape(Capsule())
            }
            .buttonStyle(.plain)
            .help("Zoom to fit (⌘0)")
            button("plus.magnifyingglass", on: false, help: "Zoom in (⌘+)") { model.zoomIn() }
                .disabled(model.zoom == DevelopModel.zoomLevels.last)
            Divider().frame(height: 12).padding(.horizontal, 2)
            button("circle.lefthalf.filled", on: model.viewMode == .before,
                   help: "Show the photo without edits (U)") { model.toggleBefore() }
            button("rectangle.split.2x1", on: model.viewMode == .sideBySide,
                   help: "Before and after, side by side (Y)") { model.toggleCompare() }
        }
        .padding(2)
        .background(.ultraThinMaterial, in: Capsule())
    }

    private func button(_ symbol: String, on: Bool, help: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(Color.primary)
                .frame(width: 24, height: 18)
                .background(on ? Monochrome.selectedFill : .clear, in: Capsule())
                .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .help(help)
    }
}

/// White balance presets as a row of small icons. The ellipsis lights up
/// when the sliders hold values of your own; it is not a button.
private struct WhiteBalancePresets: View {
    @Binding var selection: String
    /// A JPEG's: as shot and custom only, since its light is already balanced.
    var imageOnly = false

    static let icons: [(name: String, symbol: String)] = [
        ("As shot", "camera"), ("Daylight", "sun.max"), ("Cloudy", "cloud"), ("Shade", "tree"),
        ("Tungsten", "lightbulb"), ("Fluorescent", "light.max"), ("Flash", "bolt"),
    ]

    var body: some View {
        HStack(spacing: 2) {
            ForEach(imageOnly ? Array(Self.icons.prefix(1)) : Self.icons, id: \.name) { preset in
                Button { selection = preset.name } label: {
                    icon(preset.symbol, on: selection == preset.name)
                }
                .buttonStyle(.plain)
                .help(preset.name)
            }
            icon("ellipsis", on: selection == DevelopModel.customPreset)
                .help(selection == DevelopModel.customPreset ? "Custom" : "Custom: move Temp or Tint")
        }
        .frame(maxWidth: .infinity)
    }

    private func icon(_ symbol: String, on: Bool) -> some View {
        Image(systemName: symbol)
            .font(.system(size: 11, weight: .medium))
            .foregroundStyle(on ? Color.primary : Color.secondary)
            .frame(maxWidth: .infinity, minHeight: 20)
            .background(on ? Monochrome.selectedFill : .clear, in: RoundedRectangle(cornerRadius: 5))
            .contentShape(Rectangle())
    }
}

/// The white balance picker (click a neutral area of the photo) and Auto,
/// as a row of buttons under the sliders. The picker stays pressed while
/// it waits for the click.
private struct WhiteBalanceTools: View {
    @Bindable var model: DevelopModel

    var body: some View {
        HStack {
            Toggle(isOn: $model.pickingWhiteBalance) {
                Label("Neutral", systemImage: "eyedropper").frame(maxWidth: .infinity)
            }
            .toggleStyle(.button)
            .help(model.pickingWhiteBalance ? "Click something white or grey in the photo; Esc to stop"
                  : "Click something white or grey in the photo to set white balance from it")
            Button { model.autoWhiteBalance() } label: {
                Label("Auto", systemImage: "wand.and.stars").frame(maxWidth: .infinity)
            }
            .disabled(model.autoAdjusting)
            .help("White balance from the photo, near the camera's own reading unless the photo says otherwise")
            Button { model.whiteBalancePreset = "As shot" } label: {
                Label("Reset", systemImage: "arrow.uturn.backward").frame(maxWidth: .infinity)
            }
            .disabled(model.whiteBalancePreset == "As shot")
            .help("Back to the white balance as shot")
        }
        .labelStyle(.titleAndIcon)
        .disabled(model.selection == nil)
    }
}

/// One choice of several, as a toggle button: on when chosen; clicking the
/// chosen one leaves it chosen.
private struct ChoiceToggle<Value: Equatable>: View {
    let title: String
    let symbol: String
    let value: Value
    @Binding var selection: Value

    var body: some View {
        Toggle(isOn: Binding(get: { selection == value }, set: { if $0 { selection = value } })) {
            Label(title, systemImage: symbol)
        }
        .toggleStyle(.button)
    }
}

/// The crop ratios, as a row of buttons; the chosen one is filled.
private struct CropAspectButtons: View {
    let model: DevelopModel

    var body: some View {
        HStack(spacing: 2) {
            ForEach(CropAspect.allCases) { aspect in
                Button { model.chooseCropAspect(aspect) } label: {
                    Text(aspect.title)
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(model.cropAspect == aspect ? Color.primary : Color.secondary)
                        .frame(maxWidth: .infinity, minHeight: 20)
                        .background(model.cropAspect == aspect ? Monochrome.selectedFill : .clear,
                                    in: RoundedRectangle(cornerRadius: 5))
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .help(aspect == .original ? "The photo's own shape" : aspect == .xpan ? "XPan panorama, 65:24" : aspect.title)
            }
        }
        .frame(maxWidth: .infinity)
        .disabled(model.photoSize == nil)
    }
}

/// Landscape or vertical, for the chosen ratio.
private struct CropOrientationButtons: View {
    let model: DevelopModel

    var body: some View {
        HStack(spacing: 2) {
            button("rectangle", portrait: false, help: "Landscape")
            button("rectangle.portrait", portrait: true, help: "Vertical")
        }
        .disabled(model.photoSize == nil)
    }

    private func button(_ symbol: String, portrait: Bool, help: String) -> some View {
        let on = model.cropIsPortrait == portrait
        return Button {
            if !on { model.toggleCropOrientation() }
        } label: {
            Image(systemName: symbol)
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(on ? Color.primary : Color.secondary)
                .frame(width: 30, height: 20)
                .background(on ? Monochrome.selectedFill : .clear, in: RoundedRectangle(cornerRadius: 5))
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help(help)
    }
}

/// A quarter turn left or right, crop and all; ⌘L and ⌘R do the same.
private struct RotateButtons: View {
    let model: DevelopModel

    var body: some View {
        HStack(spacing: 2) {
            button("rotate.left", clockwise: false, help: "Rotate 90° left (⌘L)")
            button("rotate.right", clockwise: true, help: "Rotate 90° right (⌘R)")
        }
    }

    private func button(_ symbol: String, clockwise: Bool, help: String) -> some View {
        Button {
            model.rotateSelected(clockwise: clockwise)
        } label: {
            Image(systemName: symbol)
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(Color.primary)
                .frame(width: 30, height: 20)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help(help)
    }
}

/// Pick and reject, as toggles.
struct FlagButtons: View {
    let flag: PhotoRating.Flag
    let set: (PhotoRating.Flag) -> Void

    var body: some View {
        HStack(spacing: 4) {
            Button { set(.pick) } label: {
                Image(systemName: flag == .pick ? "flag.fill" : "flag")
                    .foregroundStyle(flag == .pick ? Color.white : Color.primary)
            }
            .help("Pick (P)")
            Button { set(.reject) } label: {
                Image(systemName: flag == .reject ? "xmark.circle.fill" : "xmark.circle")
                    .foregroundStyle(flag == .reject ? Color.red : Color.primary)
            }
            .help("Reject (X)")
        }
        .buttonStyle(.borderless)
    }
}

/// A small label over the preview naming what it shows.
/// Over the camera's preview of a raw that can't be decoded: why it can't
/// be edited.
struct CantEditBadge: View {
    let reason: String

    var body: some View {
        VStack(spacing: 2) {
            Text("This photo can't be edited").font(.caption.weight(.semibold))
            Text(reason + " Showing the camera's preview.").font(.caption)
                .multilineTextAlignment(.center)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 6)
        .background(.black.opacity(0.65), in: RoundedRectangle(cornerRadius: 8))
        .foregroundStyle(.white)
        .padding(.top, 22)
        .padding(.horizontal, 20)
    }
}

struct ViewBadge: View {
    let text: String

    var body: some View {
        Text(text)
            .font(.caption.weight(.semibold))
            .padding(.horizontal, 8)
            .padding(.vertical, 3)
            .background(.black.opacity(0.55), in: Capsule())
            .foregroundStyle(.white)
            .padding(.top, 22)
    }
}

/// What the right-hand panel shows: the edit sliders or the photo's details.
enum PanelMode: String { case edit, crop, info, export }

struct DevelopPanel: View {
    @Bindable var model: DevelopModel
    var mode = PanelMode.edit
    /// Highlights, Shadows, Whites and Blacks, folded away by default.
    @AppStorage("toneDetailsShown") private var toneDetailsShown = false
    /// The other sections, open by default: the ones folded, by title.
    @AppStorage("foldedSections") private var foldedSections = ""
    /// The Selective Color band and tone curve channel on show.
    @AppStorage("colorBand") private var colorBand = 0
    @AppStorage("curveChannel") private var curveChannel = 0

    private func isOpen(_ title: String) -> Binding<Bool> {
        Binding {
            !foldedSections.split(separator: "|").contains(Substring(title))
        } set: { open in
            var folded = Set(foldedSections.split(separator: "|").map(String.init))
            if open { folded.remove(title) } else { folded.insert(title) }
            foldedSections = folded.sorted().joined(separator: "|")
        }
    }

    /// A section that folds from a click anywhere on its heading.
    /// `edited`: the section holds changes; folded, its heading says so.
    /// The lens the photo was taken with, what's known of it, and switches
    /// for its corrections; greyed out where nothing is known.
    @ViewBuilder private var lensCorrectionControls: some View {
        let profile = model.session?.lens
        VStack(alignment: .leading, spacing: 2) {
            Text(profile?.lensName.isEmpty == false ? profile!.lensName : (model.metadata?.lens.trimmingCharacters(in: .whitespaces) ?? ""))
                .font(.callout)
                .lineLimit(1)
                .truncationMode(.middle)
            Text(profile.map { $0.summary.prefix(1).uppercased() + $0.summary.dropFirst() } ?? "No correction data for this lens")
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .help("Distortion comes from the camera's own record of the lens where the raw has one, otherwise from Lensfun's database, which also gives colour fringing and vignetting")
        // Shown off where the lens has no data, whatever the photo asks for.
        Toggle("Distortion and fringing", isOn: Binding(get: { model.lens.profile && profile?.hasProfile == true },
                                                         set: { model.lens.profile = $0 }))
            .disabled(profile?.hasProfile != true)
            .help("Straightens the lens's barrel or pincushion distortion and lines up its colour fringes, as the camera does for its own JPEGs")
        Toggle("Vignetting", isOn: Binding(get: { model.lens.vignette && profile?.hasVignetting == true },
                                           set: { model.lens.vignette = $0 }))
            .disabled(profile?.hasVignetting != true)
            .help("Brightens the corners the lens darkens")
        slider("Amount", value: $model.lens.vignetteAmount, in: LensCorrectionOptions.amountRange, step: 1, format: "%.0f",
               // Dimmed only while vignetting is off: at its starting amount it's on, not idle.
               unchanged: !(model.lens.vignette && profile?.hasVignetting == true),
               reset: { model.lens.vignetteAmount = LensCorrectionOptions.defaultVignetteAmount })
            .disabled(!model.lens.vignette || profile?.hasVignetting != true)
            .help("How much of the vignetting to take out: it starts at 50, and 100 removes it all")
    }

    @ViewBuilder private func folding<Content: View>(
        _ title: String, open: Binding<Bool>? = nil, edited: Bool = false,
        @ViewBuilder content: () -> Content
    ) -> some View {
        let open = open ?? isOpen(title)
        Section {
            if open.wrappedValue { content() }
        } header: {
            FoldingHeader(title: title, open: open, edited: edited)
        }
    }

    private var toneDetailsAdjusted: Bool {
        model.highlights != 0 || model.shadows != 0 || model.whites != 0 || model.blacks != 0
    }

    /// A look other than the one the photo starts with, or not at full strength.
    private var profileEdited: Bool {
        model.missingLook != nil || model.look != model.defaultLook(for: model.selection)
            || (model.look != nil && model.lookAmount != 1) || model.blackAndWhite
    }

    private var whiteBalanceEdited: Bool {
        if model.isDisplayImage { return abs(model.temperature) >= 0.5 || abs(model.tint) >= 0.5 }
        guard let a = model.asShot else { return model.whiteBalancePreset != "As shot" }
        return abs(model.temperature - a.kelvin) >= 0.5 || abs(model.tint - a.tint) >= 0.5
    }

    private var basicEdited: Bool {
        model.exposure != 0 || model.contrast != 0
            || (!model.isDisplayImage && !model.recovery)
    }

    var body: some View {
        // Rating and flag are under the loupe's photo and in the grid.
        Form {
            switch mode {
            case .edit: editSections
            case .crop: cropSections
            case .info: PhotoInfo(model: model)
            case .export: ExportSettings(model: model)
            }
        }
        // A raw that can't be decoded has nothing to edit or crop.
        .disabled(model.cantEdit != nil && (mode == .edit || mode == .crop))
        .formStyle(.grouped)
        // Dense, as photo apps' panels are: many controls, little room.
        .font(.system(size: 11))
        .controlSize(.small)
    }

    @ViewBuilder private var editSections: some View {
            if !model.extraSelection.isEmpty, let open = model.selection {
                Section {
                    VStack(alignment: .leading, spacing: 6) {
                        Text("\(model.selectedCount) photos selected. The sliders edit \(open.deletingPathExtension().lastPathComponent).")
                            .font(.callout)
                            .foregroundStyle(.secondary)
                        Button("Sync Edits to \(model.extraSelection.count) Other\(model.extraSelection.count == 1 ? "" : "s")") {
                            model.syncEdits()
                        }
                        .help("Give the other selected photos this photo's edits (⇧⌘S)")
                    }
                }
            }
            if model.selection != nil {
                folding("Histogram") {
                    HistogramView(histogram: model.histogram)
                }
            }

            folding("Presets") {
                PresetMenu(model: model)
            }

            folding("Profile", edited: model.selection != nil && profileEdited) {
                LookMenu(model: model)
                if let look = model.look, look.cameraProfile == nil {
                    slider("Amount", value: $model.lookAmount, in: 0...2, format: "%.2f",
                           round: Self.quarters, unchanged: model.lookAmount == 1, reset: { model.lookAmount = 1 })
                        .help("Moves in quarters; hold Shift to adjust freely")
                }
                Toggle("Black & White", isOn: Binding(get: { model.isBlackAndWhite },
                                                      set: { model.setBlackAndWhite($0) }))
                    .help("Shows the photo in black and white; a black and white profile turns this on. "
                          + "Selective Color's Luminance sliders then act as colour filters.")
            }

            folding("White balance", edited: model.selection != nil && whiteBalanceEdited) {
                if model.isDisplayImage {
                    // A JPEG is balanced already: its sliders move from there.
                    WhiteBalancePresets(selection: $model.whiteBalancePreset, imageOnly: true)
                    slider("Temp", value: $model.temperature, in: WhiteBalanceSetting.shiftRange, step: 1, format: "%+.0f",
                           unchanged: abs(model.temperature) < 0.5, reset: model.resetTemperature)
                        .help("Warmer to the right, cooler to the left; 0 is the JPEG as it is")
                    slider("Tint", value: $model.tint, in: WhiteBalanceSetting.shiftRange, step: 1, format: "%+.0f",
                           unchanged: abs(model.tint) < 0.5, reset: model.resetTint)
                        .help("More magenta to the right, greener to the left; 0 is the JPEG as it is")
                    WhiteBalanceTools(model: model)
                } else {
                WhiteBalancePresets(selection: $model.whiteBalancePreset)
                slider("Temp", value: $model.temperature, in: 2000...12000, format: "%.0f K",
                       round: Self.hundredKelvin,
                       unchanged: model.asShot.map { abs(model.temperature - $0.kelvin) < 0.5 } ?? true,
                       reset: model.resetTemperature)
                    .help("Moves in steps of 100 K; hold Shift to adjust freely")
                slider("Tint", value: $model.tint, in: -150...150, step: 1, format: "%+.0f",
                       unchanged: model.asShot.map { abs(model.tint - $0.tint) < 0.5 } ?? true,
                       reset: model.resetTint)
                if let a = model.asShot {
                    Text(String(format: "As shot: %.0f K, tint %+.0f", a.kelvin, a.tint))
                        .font(.caption).foregroundStyle(.secondary)
                }
                WhiteBalanceTools(model: model)
                }
            }

            folding("Basic", edited: basicEdited) {
                slider("Exposure", value: $model.exposure, in: -5...5, format: "%+.2f EV",
                       round: Self.thirdStops, unchanged: model.exposure == 0, reset: { model.exposure = 0 })
                    .help("Moves in thirds of a stop; hold Shift to adjust freely")
                HStack {
                    Button { model.autoExposure() } label: {
                        Label("Auto", systemImage: "wand.and.stars").frame(maxWidth: .infinity)
                    }
                    .disabled(model.autoAdjusting)
                    .help("Sets Exposure from the photo's overall brightness, keeping the brightest parts in hand")
                    Button { model.exposure = 0 } label: {
                        Label("Reset", systemImage: "arrow.uturn.backward").frame(maxWidth: .infinity)
                    }
                    .disabled(model.exposure == 0)
                    .help("Back to no exposure change")
                }
                .labelStyle(.titleAndIcon)
                .disabled(model.selection == nil)
                slider("Contrast", value: $model.contrast, in: -100...100, step: 1, format: "%+.0f",
                       unchanged: model.contrast == 0, reset: { model.contrast = 0 })
                if !model.isDisplayImage {
                    Toggle("Highlight recovery", isOn: $model.recovery)
                }
            }

            folding("Color", edited: model.vibrance != 0 || model.saturation != 0) {
                slider("Vibrance", value: $model.vibrance, in: -100...100, step: 1, format: "%+.0f",
                       unchanged: model.vibrance == 0, reset: { model.vibrance = 0 })
                    .help("Strengthens muted colours most and vivid ones hardly at all, going easy on skin; "
                          + "down, mutes the most vivid colours first")
                slider("Saturation", value: $model.saturation, in: -100...100, step: 1, format: "%+.0f",
                       unchanged: model.saturation == 0, reset: { model.saturation = 0 })
                    .help("Strengthens or mutes every colour alike, keeping hue and brightness; -100 is grey")
            }

            // Folded away until opened; the heading says so when it hides edits.
            folding("Highlights & Shadows", open: $toneDetailsShown,
                    edited: toneDetailsAdjusted) {
                slider("Highlights", value: $model.highlights, in: -100...100, step: 1, format: "%+.0f",
                       unchanged: model.highlights == 0, reset: { model.highlights = 0 })
                    .help("Brightens or darkens the tones between middle grey and white")
                slider("Shadows", value: $model.shadows, in: -100...100, step: 1, format: "%+.0f",
                       unchanged: model.shadows == 0, reset: { model.shadows = 0 })
                    .help("Brightens or darkens the tones between black and middle grey")
                slider("Whites", value: $model.whites, in: -100...100, step: 1, format: "%+.0f",
                       unchanged: model.whites == 0, reset: { model.whites = 0 })
                    .help("Moves the white point: up clips more, down keeps the brightest tones below white")
                slider("Blacks", value: $model.blacks, in: -100...100, step: 1, format: "%+.0f",
                       unchanged: model.blacks == 0, reset: { model.blacks = 0 })
                    .help("Moves the black point: up lifts black, down crushes more to black")
            }

            folding("Tone Curve", edited: !model.toneCurve.isIdentity) {
                CurveChannelButtons(model: model, channel: $curveChannel)
                ToneCurveEditor(model: model, channel: ToneCurve.Channel(rawValue: curveChannel) ?? .master)
                    .help("Click to add a point and drag to move it; drag a point off the box to remove it")
            }

            folding("Selective Color", edited: !model.colorMixer.isNeutral) {
                ColorBandButtons(model: model, band: $colorBand)
                let band = ColorMixer.Band(rawValue: colorBand) ?? .red
                slider("Hue", value: $model.colorMixer.hue[colorBand], in: -100...100, step: 1, format: "%+.0f",
                       unchanged: model.colorMixer.hue[colorBand] == 0,
                       reset: { model.colorMixer.hue[colorBand] = 0 })
                    .help("Turns \(band.title.lowercased()) toward its neighbouring colors")
                slider("Saturation", value: $model.colorMixer.saturation[colorBand], in: -100...100, step: 1,
                       format: "%+.0f", unchanged: model.colorMixer.saturation[colorBand] == 0,
                       reset: { model.colorMixer.saturation[colorBand] = 0 })
                slider("Luminance", value: $model.colorMixer.luminance[colorBand], in: -100...100, step: 1,
                       format: "%+.0f", unchanged: model.colorMixer.luminance[colorBand] == 0,
                       reset: { model.colorMixer.luminance[colorBand] = 0 })
            }

            folding("Split Toning", edited: !model.splitToning.isNeutral) {
                splitToneControls(title: "Highlights", hue: $model.splitToning.highlightHue,
                                  saturation: $model.splitToning.highlightSaturation, defaultHue: SplitToning().highlightHue)
                splitToneControls(title: "Shadows", hue: $model.splitToning.shadowHue,
                                  saturation: $model.splitToning.shadowSaturation, defaultHue: SplitToning().shadowHue)
                slider("Balance", value: $model.splitToning.balance, in: -100...100, step: 1, format: "%+.0f",
                       unchanged: model.splitToning.balance == 0, reset: { model.splitToning.balance = 0 })
                    .disabled(model.splitToning.isNeutral)
                    .help("Moves where shadows hand over to highlights: right gives more of the picture the highlight color")
            }

            folding("Sharpening", edited: model.sharpening.isOn) {
                slider("Amount", value: $model.sharpening.amount, in: Sharpening.amountRange, step: 1, format: "%.0f",
                       unchanged: model.sharpening.amount == 0, reset: { model.sharpening.amount = 0 })
                    .help("Crisper edges and fine detail; zoom to 100% to judge it")
                slider("Radius", value: $model.sharpening.radius, in: Sharpening.radiusRange, step: 0.1, format: "%.1f",
                       unchanged: model.sharpening.radius == Sharpening.defaultRadius,
                       reset: { model.sharpening.radius = Sharpening.defaultRadius })
                    .disabled(!model.sharpening.isOn)
                    .help("The size of the detail sharpened, in pixels: small for fine detail, larger for broad edges")
            }

            if !model.isDisplayImage {
                folding("Noise Reduction", edited: model.noiseReduction != model.rawDefaultNoise) {
                    slider("Luminance", value: $model.noiseReduction.luminance, in: NoiseReduction.range, step: 1,
                           format: "%.0f", unchanged: model.noiseReduction.luminance == model.rawDefaultNoise.luminance,
                           reset: { model.noiseReduction.luminance = model.rawDefaultNoise.luminance })
                        .help("Smooths the fine grain of high-ISO photos; edges are kept. Zoom to 100% to judge it")
                    slider("Color", value: $model.noiseReduction.color, in: NoiseReduction.range, step: 1,
                           format: "%.0f", unchanged: model.noiseReduction.color == model.rawDefaultNoise.color,
                           reset: { model.noiseReduction.color = model.rawDefaultNoise.color })
                        .help("Removes speckles and blotches of false colour, mostly in the shadows")
                }
            }

            if !model.isDisplayImage {
                folding("Lens Corrections", edited: model.lens != model.defaultLens(for: model.selection)) {
                    lensCorrectionControls
                }
            }

            folding("Grain", edited: model.grainAmount > 0) {
                slider("Amount", value: $model.grainAmount, in: 0...100, step: 1, format: "%.0f",
                       unchanged: model.grainAmount == 0, reset: { model.grainAmount = 0 })
                grainSizeSlider
                    .disabled(model.grainAmount == 0)
                    .help("The grain of a film this fast, in whole stops; hold Shift to adjust freely")
            }

    }

    @ViewBuilder private var cropSections: some View {
        if model.selection == nil {
            Text("Select a photo to crop it.").foregroundStyle(.secondary)
        } else {
            folding("Aspect ratio", edited: model.cropAspect != .original) {
                CropAspectButtons(model: model)
                LabeledContent("Orientation") {
                    CropOrientationButtons(model: model)
                }
            }
            folding("Rotate & Straighten", edited: model.cropAngle != 0 || model.rotation != 0) {
                LabeledContent("Rotate") {
                    RotateButtons(model: model)
                }
                slider("Angle", value: $model.cropAngle, in: DevelopModel.straightenRange, step: 0.1,
                       format: "%+.1f°", unchanged: model.cropAngle == 0, reset: { model.cropAngle = 0 })
                    .help("Turns the photo; the crop shrinks to stay on it")
            }
            Section {
                Text("Drag inside the frame to move the crop, or drag a corner to resize it.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            Section {
                Button {
                    model.resetCrop()
                } label: {
                    Label("Reset Crop", systemImage: "arrow.counterclockwise")
                        .frame(maxWidth: .infinity)
                }
                .disabled(!model.canResetCrop)
                .help("Back to the whole photo, unturned; color and tone stay as they are")
            }
        }
    }

    /// Grain size as a film ISO, on a slider measured in stops (a straight
    /// one would crowd the fine end). It snaps to the standard film speeds,
    /// 50 to 6400, a stop apart; with Shift held, it moves freely.
    private var grainSizeSlider: some View {
        let range = Self.grainSpeeds
        let stops = log2(range.lowerBound)...log2(range.upperBound)
        let position = Binding(get: { log2(model.grainSize) },
                               set: { model.grainSize = Self.grainSpeed(atStop: $0) })
        let unchanged = model.grainSize == Double(Grain.defaultSize)
        return VStack(alignment: .leading, spacing: 0) {
            HStack {
                Text("Size")
                Spacer()
                Text("ISO \(Int(model.grainSize))").monospacedDigit().foregroundStyle(.secondary)
                    .opacity(unchanged ? Self.unchangedOpacity : 1)
            }
            ResettableSlider(value: position, range: stops, reset: { model.grainSize = Double(Grain.defaultSize) })
                .opacity(unchanged ? Self.unchangedOpacity : 1)
        }
        .animation(.easeOut(duration: 0.15), value: unchanged)
    }

    /// The Size slider's film speeds: 50, 100, 200 … 6400.
    static let grainSpeeds: ClosedRange<Double> = 50...6400

    /// The film speed at a slider position in stops: the nearest whole stop
    /// above 50; with Shift held, the nearest whole ISO.
    static func grainSpeed(atStop stop: Double) -> Double {
        let speed = NSEvent.modifierFlags.contains(.shift)
            ? exp2(stop).rounded()
            : 50 * exp2((stop - log2(50)).rounded())
        return min(max(speed, grainSpeeds.lowerBound), grainSpeeds.upperBound)
    }

    /// Steps of 100 K; with Shift held, single kelvins.
    static func hundredKelvin(_ kelvin: Double) -> Double {
        NSEvent.modifierFlags.contains(.shift) ? kelvin.rounded() : (kelvin / 100).rounded() * 100
    }

    /// Quarters; with Shift held, hundredths.
    static func quarters(_ amount: Double) -> Double {
        NSEvent.modifierFlags.contains(.shift) ? (amount * 100).rounded() / 100 : (amount * 4).rounded() / 4
    }

    /// Thirds of a stop, as on a camera; with Shift held, hundredths.
    static func thirdStops(_ ev: Double) -> Double {
        NSEvent.modifierFlags.contains(.shift) ? (ev * 100).rounded() / 100 : (ev * 3).rounded() / 3
    }

    private func slider(_ title: String, value: Binding<Double>, in range: ClosedRange<Double>,
                        step: Double = 0, format: String,
                        round: ((Double) -> Double)? = nil,
                        track: [NSColor]? = nil,
                        unchanged: Bool,
                        reset: @escaping () -> Void) -> some View {
        // The slider is continuous and the value is rounded as it is set: a
        // stepped Slider on macOS draws a tick mark for every step.
        let snap = round ?? { v in step > 0 ? (v / step).rounded() * step : v }
        let snapped = Binding(get: { value.wrappedValue },
                              set: { value.wrappedValue = min(max(snap($0), range.lowerBound), range.upperBound) })
        return VStack(alignment: .leading, spacing: 0) {
            HStack {
                Text(title)
                Spacer()
                Text(String(format: format, value.wrappedValue)).monospacedDigit().foregroundStyle(.secondary)
                    .opacity(unchanged ? Self.unchangedOpacity : 1)
            }
            ResettableSlider(value: snapped, range: range, reset: reset, track: track)
                .opacity(unchanged ? Self.unchangedOpacity : 1)
        }
        .animation(.easeOut(duration: 0.15), value: unchanged)
    }

    /// One side of Split Toning: a heading with the color it tints toward,
    /// then hue (over a strip of the colors) and saturation. The hue does
    /// nothing until the saturation is raised, so it stays dimmed till then.
    @ViewBuilder
    private func splitToneControls(title: String, hue: Binding<Double>, saturation: Binding<Double>,
                                   defaultHue: Double) -> some View {
        HStack(spacing: 6) {
            Text(title).font(.callout.weight(.medium))
            SplitToneSwatch(hue: hue.wrappedValue, saturation: saturation.wrappedValue)
            Spacer()
        }
        .padding(.top, 4)
        slider("Hue", value: hue, in: 0...360, step: 1, format: "%.0f°", track: Self.hueTrack,
               unchanged: saturation.wrappedValue == 0, reset: { hue.wrappedValue = defaultHue })
        slider("Saturation", value: saturation, in: 0...100, step: 1, format: "%.0f",
               unchanged: saturation.wrappedValue == 0, reset: { saturation.wrappedValue = 0 })
    }

    /// The colour wheel laid along a hue slider, 0° to 360°: the hues split
    /// toning gives, made vivid (its own tints are pale on a thin track).
    static let hueTrack: [NSColor] = stride(from: 0.0, through: 360, by: 15).map { h in
        let c = SplitToning.swatch(hue: h, saturation: 100)
        let grey = (c.x + c.y + c.z) / 3
        let v = (grey + (c - grey) * 3).clamped(lowerBound: .zero, upperBound: .one)
        return NSColor(displayP3Red: CGFloat(v.x), green: CGFloat(v.y), blue: CGFloat(v.z), alpha: 1)
    }

    /// A slider still at its starting value is dimmed, so the ones that
    /// were moved stand out.
    static let unchangedOpacity = 0.4
}

/// A slider that goes back to its default on a double-click, as in other
/// photo apps. SwiftUI's Slider tracks the mouse itself and never sees the
/// second click, so this is the AppKit slider it is drawn with.
struct ResettableSlider: NSViewRepresentable {
    @Binding var value: Double
    let range: ClosedRange<Double>
    let reset: () -> Void
    /// Colours for the whole track, low end to high, in place of the
    /// fill: a hue slider's colour wheel.
    var track: [NSColor]? = nil

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeNSView(context: Context) -> Control {
        let slider = Control(value: value, minValue: range.lowerBound, maxValue: range.upperBound,
                             target: context.coordinator, action: #selector(Coordinator.moved(_:)))
        slider.isContinuous = true
        return slider
    }

    /// As wide as it is offered, at the slider's own height.
    func sizeThatFits(_ proposal: ProposedViewSize, nsView slider: Control, context: Context) -> CGSize? {
        CGSize(width: proposal.width ?? slider.intrinsicContentSize.width, height: slider.intrinsicContentSize.height)
    }

    func updateNSView(_ slider: Control, context: Context) {
        context.coordinator.parent = self
        slider.minValue = range.lowerBound
        slider.maxValue = range.upperBound
        if slider.doubleValue != value { slider.doubleValue = value }
        if let cell = slider.cell as? RoundKnobCell, cell.trackColors != track {
            cell.trackColors = track
            slider.needsDisplay = true
        }
        slider.onDoubleClick = { [coordinator = context.coordinator] in coordinator.parent.reset() }
        var size: NSControl.ControlSize = switch context.environment.controlSize {
        case .mini: .mini
        case .small: .small
        case .large: .large
        default: .regular
        }
        if #available(macOS 26, *), context.environment.controlSize == .extraLarge { size = .extraLarge }
        if slider.controlSize != size { slider.controlSize = size }
    }

    @MainActor final class Coordinator: NSObject {
        var parent: ResettableSlider
        init(_ parent: ResettableSlider) { self.parent = parent }
        @objc func moved(_ slider: NSSlider) {
            parent.value = slider.doubleValue
            // The value may have been rounded (thirds of a stop, steps).
            if slider.doubleValue != parent.value { slider.doubleValue = parent.value }
        }
    }

    final class Control: NSSlider {
        override class var cellClass: AnyClass? {
            get { RoundKnobCell.self }
            set {}
        }
        var onDoubleClick: (() -> Void)?
        override func mouseDown(with event: NSEvent) {
            if event.clickCount == 2, let onDoubleClick {
                onDoubleClick()
            } else {
                super.mouseDown(with: event)
            }
        }
    }
}

/// An edit panel section's heading: the whole row opens and closes the
/// section, with the arrow on the right. Folded, it can say the section
/// holds edits.
private struct FoldingHeader: View {
    let title: String
    @Binding var open: Bool
    var edited = false

    /// oklch(76.9% 0.188 70.08): just outside sRGB, so given in Display P3.
    static let editedColor = Color(.displayP3, red: 0.94, green: 0.6205, blue: 0.0574)

    var body: some View {
        Button {
            withAnimation(.easeOut(duration: 0.15)) { open.toggle() }
        } label: {
            HStack(spacing: 6) {
                Text(title)
                // As a coloured folder is marked: a dot after the name, here
                // for edits a folded section hides.
                if !open && edited {
                    Circle().fill(Self.editedColor).frame(width: 7, height: 7)
                        .padding(.leading, -1)
                        .accessibilityLabel("Edited")
                }
                Spacer()
                Image(systemName: "chevron.right")
                    .font(.system(size: 9, weight: .semibold))
                    .foregroundStyle(.secondary)
                    .rotationEffect(.degrees(open ? 90 : 0))
            }
            .contentShape(Rectangle())
            // A closed section has no card under it: keep it off the next heading.
            .padding(.bottom, open ? 0 : 10)
        }
        .buttonStyle(.plain)
        .classicSectionHeader()
        .help(open ? "Hide \(title)" : "Show \(title)\(edited ? " (edited)" : "")")
    }
}

/// A slider cell with a round handle in place of the system's pill, and its
/// own track: filled from where the value starts to the handle. A slider
/// with zero inside its range (exposure, contrast, tint…) fills from zero,
/// marked with a line, so the fill shows which way and how far it was moved.
final class RoundKnobCell: NSSliderCell {
    /// Colours along the whole track (Display P3), shown in place of the fill.
    var trackColors: [NSColor]?
    /// Zero for a slider that runs both ways, else the low end.
    private var origin: Double { minValue < 0 && maxValue > 0 ? 0 : minValue }
    private var centered: Bool { origin > minValue }

    override func drawBar(inside rect: NSRect, flipped: Bool) {
        let height: CGFloat = controlSize == .small || controlSize == .mini ? 3 : 4
        let track = NSRect(x: rect.minX, y: rect.midY - height / 2, width: rect.width, height: height)
        let alpha: CGFloat = isEnabled ? 1 : 0.5

        // Where a value sits: the handle's centre travels the track less a
        // handle's width, as the system lays it out.
        let pill = super.knobRect(flipped: flipped)
        let travel = trackRect.width - pill.width
        func x(_ v: Double) -> CGFloat {
            guard maxValue > minValue else { return trackRect.midX }
            return trackRect.minX + pill.width / 2 + CGFloat((v - minValue) / (maxValue - minValue)) * travel
        }

        // A colour track: each value's colour under the handle's centre
        // when it's there, the end colours carried on past the ends.
        if let colors = trackColors, colors.count > 1,
           let gradient = NSGradient(colors: colors.map { $0.withAlphaComponent(alpha) },
                                     atLocations: (0..<colors.count).map { CGFloat($0) / CGFloat(colors.count - 1) },
                                     colorSpace: .displayP3) {
            NSGraphicsContext.saveGraphicsState()
            NSBezierPath(roundedRect: track, xRadius: height / 2, yRadius: height / 2).addClip()
            gradient.draw(from: NSPoint(x: x(minValue), y: track.midY), to: NSPoint(x: x(maxValue), y: track.midY),
                          options: [.drawsBeforeStartingLocation, .drawsAfterEndingLocation])
            NSGraphicsContext.restoreGraphicsState()
            return
        }

        NSColor.white.withAlphaComponent(0.14 * alpha).setFill()
        NSBezierPath(roundedRect: track, xRadius: height / 2, yRadius: height / 2).fill()
        // From the very end of the track for one that runs one way.
        let from = centered ? x(origin) : track.minX, to = x(min(max(doubleValue, minValue), maxValue))
        if abs(to - from) > 0.5 {
            let fill = NSRect(x: min(from, to), y: track.minY, width: abs(to - from), height: height)
            NSColor.controlAccentColor.withAlphaComponent(alpha).setFill()
            NSBezierPath(roundedRect: fill, xRadius: height / 2, yRadius: height / 2).fill()
        }
        if centered {
            let mark = NSRect(x: (from - 0.5).rounded(), y: rect.midY - 5, width: 1, height: 10)
            NSColor.white.withAlphaComponent(0.4 * alpha).setFill()
            mark.fill()
        }
    }

    /// A circle as tall as the slider's own handle, on its center.
    override func knobRect(flipped: Bool) -> NSRect {
        let pill = super.knobRect(flipped: flipped)
        let d = min(pill.height, pill.width, controlSize == .small || controlSize == .mini ? 14 : 18)
        return NSRect(x: pill.midX - d / 2, y: pill.midY - d / 2, width: d, height: d)
    }

    override func drawKnob(_ knobRect: NSRect) {
        let dark = controlView?.effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
        let circle = NSBezierPath(ovalIn: knobRect.insetBy(dx: 1, dy: 1))
        NSGraphicsContext.saveGraphicsState()
        let shadow = NSShadow()
        shadow.shadowColor = NSColor.black.withAlphaComponent(dark ? 0.5 : 0.3)
        shadow.shadowBlurRadius = 1.5
        shadow.shadowOffset = NSSize(width: 0, height: -0.5)
        shadow.set()
        NSColor(white: dark ? 0.86 : 1, alpha: isEnabled ? 1 : 0.6).setFill()
        circle.fill()
        NSGraphicsContext.restoreGraphicsState()
        NSColor.black.withAlphaComponent(dark ? 0.35 : 0.15).setStroke()
        circle.lineWidth = 0.5
        circle.stroke()
    }
}

/// The look on the selected photo, as a pop-up menu of the looks saved in
/// the app; adding and removing looks are its last items.
private struct LookMenu: View {
    @Bindable var model: DevelopModel
    @State private var removing: Look?

    var body: some View {
        Menu {
            item("None", selected: model.look == nil && model.missingLook == nil) { model.clearLook() }
            let all = groups
            Divider()
            Section("Color") {
                ForEach(Look.builtIns.filter { !$0.monochrome }, id: \.folder) { look in
                    item(look.name, selected: isCurrent(look)) { model.use(look) }
                }
                menuItems(all.filter { !$0.monochrome })
            }
            let profiles = model.cameraProfiles
            if !profiles.isEmpty {
                Divider()
                Section("Camera Matching") {
                    ForEach(profiles) { entry in
                        item(entry.name, selected: model.look?.folder?.path == entry.url.path) {
                            model.useCameraProfile(entry)
                        }
                    }
                }
            }
            Divider()
            Section("Black & White") {
                ForEach(Look.builtIns.filter(\.monochrome), id: \.folder) { look in
                    item(look.name, selected: isCurrent(look)) { model.use(look) }
                }
                menuItems(all.filter(\.monochrome))
            }
            // On this photo but not saved in the app: from an older edit,
            // or given at launch.
            if model.missingLook == nil, let look = model.look, !isSaved(look), look.cameraProfile == nil {
                item("\(look.name) (not saved)", selected: true) {}
            }
            if let missing = model.missingLook {
                item("\(missing.name) (missing)" + (model.look.map { ", showing \($0.name)" } ?? ""), selected: true) {}
            }
            Divider()
            // After the menu closes: the open panel is modal.
            Button("Add Looks…") { DispatchQueue.main.async { model.addLook() } }
            if model.missingLook == nil, let look = model.look, isSaved(look), !look.isBuiltIn {
                Button("Remove \u{201C}\(look.name)\u{201D}…") { removing = look }
            }
            Button("Show Looks in Finder") { model.showLooksInFinder() }
        } label: {
            // Drawn here, not by the system, so it spans the panel's full
            // width with the name at the left, whatever the name's length.
            HStack(spacing: 6) {
                Text(title).lineLimit(1).truncationMode(.middle)
                Spacer(minLength: 0)
                Image(systemName: "chevron.down")
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(.secondary)
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 6)
            .frame(maxWidth: .infinity)
            .background(.quaternary.opacity(0.7), in: RoundedRectangle(cornerRadius: 8))
            .contentShape(RoundedRectangle(cornerRadius: 8))
        }
        .menuStyle(.button)
        .buttonStyle(.plain)
        .menuIndicator(.hidden)
        .help("The look on this photo; add looks to save them in Cross Process")
        .confirmationDialog("Remove \u{201C}\(removing?.name ?? "")\u{201D}?",
                            isPresented: Binding(get: { removing != nil }, set: { if !$0 { removing = nil } })) {
            Button("Move to Trash", role: .destructive) {
                if let removing { model.removeLook(removing) }
                removing = nil
            }
        } message: {
            Text("Its saved copy goes to the Trash. Photos that use it show without it until it is added again.")
        }
    }

    private struct Group {
        var title: String
        var family: String?
        var looks: [Look]
        var monochrome: Bool { looks.first?.monochrome ?? false }
    }

    /// Looks named "Stock +1EV Lab" share a submenu per stock.
    @ViewBuilder private func menuItems(_ groups: [Group]) -> some View {
        ForEach(groups, id: \.title) { group in
            if group.looks.count > 1, let family = group.family {
                Menu(family) {
                    ForEach(group.looks, id: \.folder) { look in
                        item(LookLibrary.family(of: look.name)?.variant ?? look.name, selected: isCurrent(look)) {
                            model.use(look)
                        }
                    }
                }
            } else {
                ForEach(group.looks, id: \.folder) { look in
                    item(look.name, selected: isCurrent(look)) { model.use(look) }
                }
            }
        }
    }

    /// Saved looks in name order, those of one stock together.
    private var groups: [Group] {
        var out: [Group] = []
        var index: [String: Int] = [:]
        for look in model.lookLibrary {
            let family = LookLibrary.family(of: look.name)?.family
            // "ColorPlus" and "Colorplus" are one stock.
            let key = (family ?? look.name).lowercased()
            if let i = index[key] { out[i].looks.append(look) } else {
                index[key] = out.count
                out.append(Group(title: key, family: family, looks: [look]))
            }
        }
        return out
    }

    private func item(_ title: String, selected: Bool, action: @escaping () -> Void) -> some View {
        Toggle(title, isOn: Binding(get: { selected }, set: { _ in action() }))
    }

    /// The default standing in for a missing look isn't ticked: the missing one is.
    private func isCurrent(_ look: Look) -> Bool { model.missingLook == nil && model.look?.folder == look.folder }

    private var title: String {
        if let missing = model.missingLook { return "\(missing.name) (missing)" }
        if let look = model.look { return look.name }
        return "None"
    }

    private func isSaved(_ look: Look) -> Bool {
        look.isBuiltIn || model.lookLibrary.contains { $0.folder == look.folder }
    }
}

/// Space between groups of toolbar buttons: macOS 26's spacer, fixed or
/// flexible. Before macOS 26 toolbars have none, and the groups sit together.
struct ToolbarGap: ToolbarContent {
    let flexible: Bool

    var body: some ToolbarContent {
        if #available(macOS 26, *) {
            ToolbarSpacer(flexible ? .flexible : .fixed, placement: .primaryAction)
        }
    }
}
