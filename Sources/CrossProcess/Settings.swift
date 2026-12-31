import AppKit
import ColorPipeline
import Lenses
import SwiftUI

/// Settings: tabs in the title bar for General (the cache), Editor (what
/// raw photos start with), Shortcuts and Updates, each page a column of
/// rounded cards, after Compositor's settings (MIT licence).
struct SettingsView: View {
    enum Page: String, CaseIterable {
        case general, editor, shortcuts, updates

        var title: String {
            switch self {
            case .general: "General"
            case .editor: "Editor"
            case .shortcuts: "Shortcuts"
            case .updates: "Updates"
            }
        }

        var symbol: String {
            switch self {
            case .general: "gearshape"
            case .editor: "slider.horizontal.3"
            case .shortcuts: "keyboard"
            case .updates: "arrow.down.circle"
            }
        }
    }

    let model: DevelopModel
    /// Opens where it was left.
    @AppStorage("settingsPage") private var page = Page.general

    var body: some View {
        // In a Settings scene, a TabView becomes the standard preferences
        // toolbar: the tabs sit in the title bar and the window takes the
        // chosen tab's name.
        TabView(selection: $page) {
            ForEach(Page.allCases, id: \.self) { tab in
                Group {
                    switch tab {
                    case .general: GeneralSettings()
                    case .editor: EditorSettings(model: model)
                    case .shortcuts: ShortcutSettings()
                    case .updates: UpdateSettings(updater: AppUpdater.shared)
                    }
                }
                .frame(width: 560, height: 500, alignment: .top)
                // The title bar and tabs on a lighter gray all the time, not
                // only while the pointer is over them.
                .persistentToolbarBackground(Color(white: 0.17))
                .tabItem { Label(tab.title, systemImage: tab.symbol) }
                .tag(tab)
            }
        }
    }
}

// MARK: - General

private struct GeneralSettings: View {
    @AppStorage(DiskCache.limitKey) private var cacheLimit = DiskCache.defaultLimit
    /// Nil while counting.
    @State private var cacheSize: Int?
    @State private var purging = false

    var body: some View {
        SettingsPage(title: "General") {
            SettingsCard {
                SettingsHeading(title: "Thumbnail cache",
                                note: "Thumbnails, made again as needed. Purging never touches your photos or edits.")
                Divider()
                HStack {
                    Text("Size").font(SettingsText.name)
                    Spacer()
                    if let cacheSize {
                        Text("\(Self.bytes(cacheSize)) of \(Self.bytes(cacheLimit))").monospacedDigit()
                        Text("(\(Self.percent(cacheSize, of: cacheLimit)))")
                            .monospacedDigit()
                            .foregroundStyle(.secondary)
                    } else {
                        ProgressView().controlSize(.small)
                        Text("Counting…").foregroundStyle(.secondary)
                    }
                }
                HStack {
                    Text("Limit").font(SettingsText.name)
                    Spacer()
                    Picker("Limit", selection: $cacheLimit) {
                        ForEach(DiskCache.limitChoices, id: \.self) { Text(Self.bytes($0)).tag($0) }
                    }
                    .labelsHidden()
                    .fixedSize()
                }
                HStack(spacing: 8) {
                    Button("Purge Cache") { purge() }
                        .disabled(purging || cacheSize == 0)
                    Button("Show in Finder") {
                        try? FileManager.default.createDirectory(at: DiskCache.shared.folder,
                                                                 withIntermediateDirectories: true)
                        NSWorkspace.shared.activateFileViewerSelecting([DiskCache.shared.folder])
                    }
                }
            }
        }
        .onChange(of: cacheLimit) { _, new in
            DiskCache.shared.limit = new
            Task { try? await Task.sleep(for: .seconds(1)); await count() }
        }
        .task { await count() }
    }

    private func count() async {
        cacheSize = await DiskCache.shared.size()
    }

    private func purge() {
        purging = true
        Task {
            await DiskCache.shared.purge()
            await count()
            purging = false
        }
    }

    /// How full the cache is: a tenth of a percent below 10%, so a small
    /// cache does not read as empty.
    static func percent(_ size: Int, of limit: Int) -> String {
        guard limit > 0 else { return "–" }
        let p = Double(size) / Double(limit) * 100
        if size > 0 && p < 0.1 { return "<0.1%" }
        return p < 10 ? String(format: "%.1f%%", p) : String(format: "%.0f%%", p)
    }

    static func bytes(_ count: Int) -> String {
        let formatter = ByteCountFormatter()
        formatter.countStyle = .file
        formatter.allowsNonnumericFormatting = false   // "0 bytes", not "Zero KB"
        return formatter.string(fromByteCount: Int64(count))
    }
}

// MARK: - Editor

private struct EditorSettings: View {
    let model: DevelopModel
    @AppStorage(RawStartLook.key) private var rawStartLook = RawStartLook.standard
    @AppStorage(RawStartLens.key) private var rawStartLens = RawStartLens.defaults.enabled
    @AppStorage(RawStartLens.distortionKey) private var rawStartDistortion = RawStartLens.defaults.distortion
    @AppStorage(RawStartLens.vignettingKey) private var rawStartVignetting = RawStartLens.defaults.vignetting
    private var rawStartLensOptions: LensCorrectionOptions {
        RawStartLens.options(enabled: rawStartLens, distortion: rawStartDistortion, vignetting: rawStartVignetting)
    }
    @AppStorage(RawStartNoise.luminanceKey) private var rawNoiseLuminance = NoiseReduction.standard.luminance
    @AppStorage(RawStartNoise.colorKey) private var rawNoiseColor = NoiseReduction.standard.color
    /// While a slider is held: photos follow when it's let go, not at
    /// every step.
    @State private var draggingNoise = false
    private var rawNoise: NoiseReduction { NoiseReduction(luminance: rawNoiseLuminance, color: rawNoiseColor) }

    var body: some View {
        SettingsPage(title: "Editor") {
            SettingsCard {
                HStack {
                    SettingsHeading(title: "Default look",
                                    note: "For raw photos: Standard is close to the camera's picture, None is neutral. JPEGs start with none.")
                    Spacer(minLength: 16)
                    Picker("Default look", selection: $rawStartLook) {
                        ForEach(RawStartLook.allCases) { Text($0.title).tag($0) }
                    }
                    .pickerStyle(.segmented)
                    .labelsHidden()
                    .fixedSize()
                }
            }
            SettingsCard {
                SettingsSwitch(title: "Lens corrections",
                               note: "For raw photos whose lens is known. Photos already edited keep their own.",
                               isOn: $rawStartLens, bold: true)
                Divider()
                Group {
                    SettingsSwitch(title: "Distortion and fringing", isOn: $rawStartDistortion)
                    SettingsSwitch(title: "Vignetting",
                                   note: "Off by default: taken out in full, the corners can look too bright.",
                                   isOn: $rawStartVignetting)
                }
                .disabled(!rawStartLens)
                .opacity(rawStartLens ? 1 : 0.5)
            }
            SettingsCard {
                HStack(alignment: .top) {
                    SettingsHeading(title: "Noise reduction",
                                    note: "For raw photos. Photos you've set noise reduction on keep their own. Other editors start raws at Color 25.")
                    Spacer(minLength: 16)
                    Button("Reset") {
                        rawNoiseLuminance = NoiseReduction.standard.luminance
                        rawNoiseColor = NoiseReduction.standard.color
                    }
                    .disabled(rawNoise == .standard)
                }
                Divider()
                SettingsSlider(title: "Luminance", value: $rawNoiseLuminance, dragging: $draggingNoise)
                    .help("Smooths the fine grain of high-ISO photos")
                SettingsSlider(title: "Color", value: $rawNoiseColor, dragging: $draggingNoise)
                    .help("Removes speckles of false colour, mostly in the shadows")
            }
        }
        .onChange(of: rawStartLook) { _, new in model.changeRawDefaultLook(to: new.look) }
        .onChange(of: rawStartLensOptions) { _, new in model.changeRawDefaultLens(to: new) }
        .onChange(of: rawNoise) { _, new in if !draggingNoise { model.changeRawDefaultNoise(to: new) } }
        .onChange(of: draggingNoise) { _, held in if !held { model.changeRawDefaultNoise(to: rawNoise) } }
    }
}

// MARK: - Shortcuts

/// The keyboard shortcuts, as the menus and DevelopModel's key monitor
/// have them (CrossProcessApp's commands, DevelopModel+Keys). Listed only:
/// they can't be changed yet. Keep this in step when a shortcut changes.
private struct ShortcutSettings: View {
    struct Shortcut: Identifiable {
        let name: String
        let keys: String
        var note: String?
        var id: String { name + keys }
    }

    static let groups: [(title: String, shortcuts: [Shortcut])] = [
        ("File", [
            Shortcut(name: "Import Photos…", keys: "⇧⌘I"),
            Shortcut(name: "Add Folder…", keys: "⌘O"),
            Shortcut(name: "New Collection", keys: "⌘N"),
            Shortcut(name: "New Collection with Photo", keys: "⇧⌘N"),
            Shortcut(name: "Export Photo…", keys: "⌘E"),
        ]),
        ("Edit", [
            Shortcut(name: "Undo", keys: "⌘Z"),
            Shortcut(name: "Redo", keys: "⇧⌘Z"),
            Shortcut(name: "Copy Edits", keys: "⌘C"),
            Shortcut(name: "Paste Edits", keys: "⌘V"),
            Shortcut(name: "Select All", keys: "⌘A"),
            Shortcut(name: "Deselect Others", keys: "⌘D"),
        ]),
        ("Photo", [
            Shortcut(name: "Previous Photo", keys: "←"),
            Shortcut(name: "Next Photo", keys: "→"),
            Shortcut(name: "Photo Above or Below", keys: "↑ ↓", note: "In the grid"),
            Shortcut(name: "Extend Selection", keys: "⇧ ← → ↑ ↓"),
            Shortcut(name: "No Stars to 5 Stars", keys: "0 – 5"),
            Shortcut(name: "Pick", keys: "P"),
            Shortcut(name: "Reject", keys: "X"),
            Shortcut(name: "Unflag", keys: "U", note: "In the grid"),
            Shortcut(name: "Create Virtual Copy", keys: "⌘'"),
            Shortcut(name: "Sync Edits to Selected", keys: "⇧⌘S"),
            Shortcut(name: "Reset Edits", keys: "⇧⌘R"),
            Shortcut(name: "Move to Trash", keys: "⌫"),
            Shortcut(name: "Move to Trash Without Asking", keys: "⇧⌫", note: "Asks if the volume has no Trash"),
        ]),
        ("View", [
            Shortcut(name: "Grid", keys: "G"),
            Shortcut(name: "Loupe", keys: "E"),
            Shortcut(name: "Edit Sliders", keys: "⌘1"),
            Shortcut(name: "Crop & Straighten", keys: "⌘2"),
            Shortcut(name: "Photo Info", keys: "⌘3"),
            Shortcut(name: "Export Settings", keys: "⌘4"),
            Shortcut(name: "Show Status Bar", keys: "⌘/"),
            Shortcut(name: "Show Before Edits", keys: "U", note: "In the loupe"),
            Shortcut(name: "Before and After Side by Side", keys: "Y", note: "In the loupe"),
            Shortcut(name: "Zoom In", keys: "⌘+"),
            Shortcut(name: "Zoom Out", keys: "⌘−"),
            Shortcut(name: "Zoom to Fit", keys: "⌘0"),
            Shortcut(name: "Fit or 100%", keys: "Space", note: "In the loupe"),
            Shortcut(name: "Full Screen Preview", keys: "F"),
            Shortcut(name: "Leave Full Screen Preview", keys: "esc"),
        ]),
    ]

    @State private var search = ""

    private var filtered: [(title: String, shortcuts: [Shortcut])] {
        let query = search.trimmingCharacters(in: .whitespaces)
        guard !query.isEmpty else { return Self.groups }
        return Self.groups.compactMap { group in
            let found = group.shortcuts.filter { $0.name.localizedCaseInsensitiveContains(query) || $0.keys == query.uppercased() }
            return found.isEmpty ? nil : (group.title, found)
        }
    }

    var body: some View {
        SettingsPage(title: "Shortcuts") {
            Text("Single-key shortcuts work when no text field has the keyboard.")
                .font(.callout)
                .foregroundStyle(.secondary)
            TextField("Search shortcuts", text: $search)
                .textFieldStyle(.roundedBorder)
                .controlSize(.large)
            if filtered.isEmpty {
                Text("No shortcuts match.").foregroundStyle(.secondary).padding(.top, 8)
            }
            ForEach(filtered, id: \.title) { group in
                SettingsCard(spacing: 8) {
                    Text(group.title).font(SettingsText.title).accessibilityAddTraits(.isHeader)
                    Divider()
                    ForEach(group.shortcuts) { shortcut in
                        HStack(alignment: .firstTextBaseline) {
                            Text(shortcut.name).font(SettingsText.name)
                            if let note = shortcut.note {
                                Text(note).font(SettingsText.note).foregroundStyle(.secondary)
                            }
                            Spacer()
                            Text(shortcut.keys)
                                .font(.system(size: 13, weight: .medium))
                                .monospacedDigit()
                                .frame(width: 110, height: 24)
                                .background(Color.primary.opacity(0.08), in: .rect(cornerRadius: 6))
                        }
                        .accessibilityElement(children: .combine)
                    }
                }
            }
        }
    }
}

// MARK: - Updates

private struct UpdateSettings: View {
    @Bindable var updater: AppUpdater

    var body: some View {
        SettingsPage(title: "Updates") {
            SettingsCard {
                Text("Software Update").font(.headline)
                detail("Installed version", value: AppUpdater.installedVersion)
                detail("Last checked", value: updater.lastChecked?.formatted(date: .abbreviated, time: .shortened) ?? "Never")
                Divider()
                Toggle("Check for updates automatically", isOn: $updater.checksAutomatically)
                    .toggleStyle(.checkbox)
                    .disabled(!updater.isAvailable)
                Button("Check for Updates…") { updater.checkForUpdates() }
                    .disabled(!updater.canCheck)
                if !updater.isAvailable {
                    Text("Updates work in the app, not when it's run from the command line.")
                        .font(SettingsText.note)
                        .foregroundStyle(.secondary)
                }
            }
        }
    }

    private func detail(_ label: String, value: String) -> some View {
        HStack(spacing: 8) {
            Text(label).foregroundStyle(.secondary)
            Text(value).monospacedDigit()
        }
    }
}

// MARK: - Parts

/// The pages' three kinds of text: a card's title, a row's name, and every
/// note in gray.
private enum SettingsText {
    static let title = Font.system(size: 13, weight: .semibold)
    static let name = Font.system(size: 13)
    static let note = Font.system(size: 11)
}

/// A page's cards, scrolling when they don't fit. The title is the
/// window's, from its tab.
private struct SettingsPage<Content: View>: View {
    let title: String
    @ViewBuilder let content: Content

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                content
            }
            .padding(24)
        }
    }
}

private struct SettingsCard<Content: View>: View {
    var spacing: CGFloat = 12
    @ViewBuilder let content: Content

    var body: some View {
        VStack(alignment: .leading, spacing: spacing) {
            content
        }
        .padding(16)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color.primary.opacity(0.05), in: .rect(cornerRadius: 12))
    }
}

/// A card's title in bold with a gray note under it.
private struct SettingsHeading: View {
    let title: String
    var note: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(title).font(SettingsText.title)
            if let note {
                Text(note).font(SettingsText.note).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
        }
    }
}

/// A row with a 0...100 slider, in whole numbers: a title at the left,
/// the value at the right.
private struct SettingsSlider: View {
    let title: String
    @Binding var value: Double
    @Binding var dragging: Bool

    /// Rounded here, not by a step: a stepped slider draws a tick for each.
    private var whole: Binding<Double> {
        Binding { value } set: { value = $0.rounded() }
    }

    var body: some View {
        HStack(spacing: 16) {
            Text(title).font(SettingsText.name)
                .accessibilityHidden(true)
            Spacer(minLength: 16)
            Slider(value: whole, in: 0...100) { Text(title) } onEditingChanged: { dragging = $0 }
                .labelsHidden()
                .controlSize(.small)
                .tint(Color(white: 0.62))
                .frame(width: 220)
            Text(value.formatted(.number.precision(.fractionLength(0))))
                .font(SettingsText.name)
                .monospacedDigit()
                .foregroundStyle(.secondary)
                .frame(width: 28, alignment: .trailing)
        }
    }
}

/// A row with a switch at its right: a title, and a note under it if any.
private struct SettingsSwitch: View {
    let title: String
    var note: String?
    @Binding var isOn: Bool
    /// A card's title, rather than a row under it.
    var bold = false

    var body: some View {
        HStack {
            VStack(alignment: .leading, spacing: 3) {
                Text(title).font(bold ? SettingsText.title : SettingsText.name)
                if let note {
                    Text(note).font(SettingsText.note).foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            .accessibilityHidden(true)
            Spacer(minLength: 16)
            Toggle(title, isOn: $isOn)
                .toggleStyle(.switch)
                .controlSize(.small)
                .labelsHidden()
                // The graphite accent draws an on switch nearly as dark as an off one.
                .tint(Color(white: 0.62))
                .accessibilityHint(note ?? "")
        }
    }
}

extension View {
    /// The window's toolbar always on this colour, by macOS 15's call where
    /// there is one, else the older one that does the same.
    @ViewBuilder func persistentToolbarBackground(_ color: Color) -> some View {
        if #available(macOS 15, *) {
            toolbarBackgroundVisibility(.visible, for: .windowToolbar)
                .toolbarBackground(color, for: .windowToolbar)
        } else {
            toolbarBackground(.visible, for: .windowToolbar)
                .toolbarBackground(color, for: .windowToolbar)
        }
    }
}
