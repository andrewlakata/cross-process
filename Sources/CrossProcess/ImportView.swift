import Import
import SwiftUI

/// The import sheet: sources on the left, the photos found (grouped by the
/// folder each will go to) in the middle, where and how to file them on the
/// right, and the copy at the bottom.
struct ImportView: View {
    @Bindable var importer: ImportModel
    /// Called after a copy with the newest folder that received photos.
    let finished: @MainActor (URL?, [URL]) -> Void
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 0) {
                SourceList(importer: importer)
                    .frame(width: 210)
                Divider()
                PhotoPicker(importer: importer)
                Divider()
                ImportOptions(importer: importer)
                    .frame(width: 330)
            }
            Divider()
            footer
        }
        .frame(minWidth: 1100, idealWidth: 1240, minHeight: 680, idealHeight: 780)
        .onAppear { importer.sheetOpened() }
        .onDisappear { importer.sheetClosed() }
    }

    private var footer: some View {
        HStack(spacing: 14) {
            if let p = importer.progress {
                ProgressView(value: Double(p.bytesDone), total: Double(max(p.byteCount, 1)))
                    .frame(width: 220)
                Text("Copying \(min(p.filesDone + 1, p.fileCount)) of \(p.fileCount) · \(p.current)")
                    .font(.callout.monospacedDigit())
                    .lineLimit(1)
            } else if let summary = importer.summary {
                Label(summary, systemImage: "checkmark.circle").lineLimit(2)
            } else {
                Text(totals).foregroundStyle(.secondary)
            }
            Spacer()
            if importer.importing {
                Button("Stop After This File") { importer.cancelImport() }
            } else {
                Button(importer.summary == nil ? "Cancel" : "Done") { dismiss() }
                    .keyboardShortcut(.cancelAction)
            }
            Button(importButtonTitle) { importer.start(done: finished) }
                .prominentButton()
                .keyboardShortcut(.defaultAction)
                .disabled(!importer.canImport)
        }
        .padding(14)
    }

    private var importButtonTitle: String {
        let n = importer.selected.count
        return n == 0 ? "Import" : "Import \(n) Photo\(n == 1 ? "" : "s")"
    }

    private var totals: String {
        if importer.libraryRoot == nil { return "Choose a library folder to import into." }
        let n = importer.selected.count
        guard n > 0 else { return importer.plan.isEmpty ? "" : "No new photos checked." }
        let folders = Set(importer.selected.map(\.folder)).count
        return "\(n) photos · \(ByteCountFormatter.string(fromByteCount: importer.selectedBytes, countStyle: .file))"
            + " into \(folders) folder\(folders == 1 ? "" : "s")"
            + (importer.backupEnabled ? ", plus a backup copy" : "")
    }
}

// MARK: - Sources

private struct SourceList: View {
    @Bindable var importer: ImportModel

    var body: some View {
        List(selection: $importer.source) {
            Section("Cards") {
                if importer.cards.isEmpty {
                    Text("Insert a card").foregroundStyle(.secondary)
                }
                ForEach(importer.cards) { card in
                    Label(card.name, systemImage: "sdcard").tag(card)
                }
            }
            Section("Cameras") {
                if importer.cameras.isEmpty {
                    Text("Connect a camera by USB").foregroundStyle(.secondary)
                }
                ForEach(importer.cameras) { camera in
                    Label(camera.name, systemImage: "camera").tag(camera)
                }
            }
            Section("Folders") {
                ForEach(importer.folders) { folder in
                    Label(folder.name, systemImage: "folder").tag(folder)
                        .help(folder.url.path)
                }
                Button("Choose Folder…", systemImage: "plus") { importer.chooseSourceFolder() }
                    .buttonStyle(.borderless)
            }
        }
        .listStyle(.sidebar)
    }
}

// MARK: - Photos found

private struct PhotoPicker: View {
    @Bindable var importer: ImportModel

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Text(header).font(.callout)
                Spacer()
                Button("Check All") { importer.checkAll() }.disabled(importer.newCount == 0)
                Button("Uncheck All") { importer.uncheckAll() }.disabled(importer.checked.isEmpty)
                Button("Rescan", systemImage: "arrow.clockwise") { importer.rescan() }
                    .labelStyle(.iconOnly)
                    .disabled(importer.source == nil)
            }
            .controlSize(.small)
            .padding(.horizontal, 12)
            .padding(.vertical, 8)
            Divider()
            ZStack {
                Surface.canvas.color
                if importer.scanning || importer.planning && importer.plan.isEmpty {
                    ProgressView("Looking for photos…")
                } else if importer.source == nil {
                    Text("Choose a card, camera or folder to import from.").foregroundStyle(.secondary)
                } else if let problem = importer.cameraProblem {
                    Text(problem).foregroundStyle(.secondary).multilineTextAlignment(.center).padding()
                } else if importer.plan.isEmpty {
                    Text("No photos found.").foregroundStyle(.secondary)
                } else {
                    grid
                }
            }
        }
    }

    private var header: String {
        guard !importer.plan.isEmpty else { return importer.source?.name ?? "" }
        var parts = ["\(importer.newCount) new"]
        if importer.alreadyCount > 0 { parts.append("\(importer.alreadyCount) already in library") }
        parts.append("\(importer.selected.count) checked")
        return parts.joined(separator: " · ")
    }

    private var grid: some View {
        ScrollView {
            LazyVGrid(columns: [GridItem(.adaptive(minimum: 132, maximum: 170), spacing: 12)], spacing: 14,
                      pinnedViews: [.sectionHeaders]) {
                ForEach(importer.groups, id: \.folder) { group in
                    Section {
                        ForEach(group.files) { file in
                            ImportCell(file: file, checked: importer.checked.contains(file.id),
                                       thumbnail: importer.thumbnail(for:))
                                .onTapGesture { importer.toggle(file) }
                        }
                    } header: {
                        HStack {
                            Image(systemName: "folder")
                            let shown = importer.displayFolder(group.folder)
                            Text(shown.isEmpty ? "Library folder" : shown)
                                .font(.callout.monospaced())
                            Spacer()
                            Text("\(group.files.count)").foregroundStyle(.secondary).font(.caption.monospacedDigit())
                        }
                        .padding(.horizontal, 10)
                        .padding(.vertical, 5)
                        .background(.bar)
                    }
                }
            }
            .padding(14)
        }
    }
}

private struct ImportCell: View {
    let file: PlannedFile
    let checked: Bool
    /// Reads the photo's thumbnail: from the disk, or from the camera.
    let thumbnail: (URL) async -> CGImage?
    @State private var image: CGImage?

    private var inLibrary: Bool { file.status == .alreadyImported }

    var body: some View {
        VStack(spacing: 3) {
            ZStack {
                Surface.well.color
                if let image {
                    Image(decorative: image, scale: 1).resizable().scaledToFit()
                } else {
                    ProgressView().controlSize(.small)
                }
            }
            .frame(width: 132, height: 88)
            .clipShape(RoundedRectangle(cornerRadius: 3))
            .opacity(inLibrary ? 0.4 : 1)
            .overlay(alignment: .topLeading) {
                if !inLibrary {
                    Image(systemName: checked ? "checkmark.circle.fill" : "circle")
                        .font(.system(size: 15))
                        .foregroundStyle(.white)
                        .shadow(radius: 2)
                        .padding(5)
                }
            }
            .overlay(alignment: .bottom) {
                if inLibrary {
                    Text("In library")
                        .font(.caption2.weight(.semibold))
                        .padding(.horizontal, 6).padding(.vertical, 2)
                        .background(.black.opacity(0.6), in: Capsule())
                        .padding(5)
                }
            }
            Text(file.name)
                .font(.caption2.monospaced())
                .lineLimit(1)
                .truncationMode(.middle)
                .foregroundStyle(inLibrary ? .tertiary : .secondary)
                .frame(width: 132)
        }
        .contentShape(Rectangle())
        .help(inLibrary ? "\(file.candidate.source.lastPathComponent) is already in the library: \(file.relativePath)"
                       : "\(file.candidate.source.lastPathComponent) → \(file.relativePath)")
        .task(id: file.candidate.source) { image = await thumbnail(file.candidate.source) }
    }
}

// MARK: - Destination and naming

private struct ImportOptions: View {
    @Bindable var importer: ImportModel

    private static let dayStarts = [0, 1, 2, 3, 4, 5, 6]

    var body: some View {
        Form {
            TitledSection("Library") {
                FolderField(url: importer.libraryRoot, placeholder: "No library folder") { importer.chooseLibrary() }
                VStack(alignment: .leading, spacing: 4) {
                    Text("Folders")
                    templateField("Folders", text: $importer.settings.folderPattern)
                }
                let exampleFolder = importer.displayFolder(importer.example.folder)
                exampleRow(exampleFolder.isEmpty ? "the library folder itself" : exampleFolder)
            }

            TitledSection("File names") {
                Toggle("Rename files", isOn: $importer.settings.renames)
                if importer.settings.renames {
                    HStack(alignment: .firstTextBaseline) {
                        templateField("Name", text: $importer.settings.nameTemplate)
                        Menu("Insert") {
                            ForEach(NameTemplate.tokens, id: \.self) { token in
                                Button(token) { importer.settings.nameTemplate += token }
                            }
                        }
                        .fixedSize()
                    }
                }
                exampleRow("\(importer.example.from) → \(importer.example.to)")
                Text("Names that clash get -2, -3 before the extension.")
                    .font(.caption).foregroundStyle(.secondary)
            }

            TitledSection("Dates") {
                Picker("New day starts at", selection: $importer.settings.dayStartHour) {
                    ForEach(Self.dayStarts, id: \.self) { hour in
                        Text(hour == 0 ? "Midnight" : "\(hour) AM").tag(hour)
                    }
                }
                Stepper(value: $importer.settings.clockOffsetHours, in: -14...14) {
                    LabeledContent("Camera clock offset",
                                   value: importer.settings.clockOffsetHours == 0 ? "None"
                                       : String(format: "%+d h", importer.settings.clockOffsetHours))
                }
                Text("Folders use the date the camera recorded; shoots after midnight can stay with the day they began.")
                    .font(.caption).foregroundStyle(.secondary)
            }

            TitledSection("Files") {
                Toggle("Import JPEGs too", isOn: $importer.settings.includeJPEGs)
                Text("Photos already in the library are skipped. Nothing on the card is changed or deleted, and every copy is checked against the original.")
                    .font(.caption).foregroundStyle(.secondary)
            }

            TitledSection("Backup") {
                Toggle("Second copy to another drive", isOn: $importer.backupEnabled)
                if importer.backupEnabled {
                    FolderField(url: importer.backupRoot, placeholder: "No backup folder") { importer.chooseBackup() }
                }
            }
        }
        .formStyle(.grouped)
        .disabled(importer.importing)
    }

    private func exampleRow(_ text: String) -> some View {
        Text(text)
            .font(.caption.monospaced())
            .foregroundStyle(.secondary)
            .lineLimit(3)
            .truncationMode(.middle)
            .fixedSize(horizontal: false, vertical: true)
    }

    /// A pattern with short codes, across the row and wrapping, so a long
    /// one can be read whole. A line break typed into it is dropped.
    private func templateField(_ title: String, text: Binding<String>) -> some View {
        TextField(title, text: Binding(get: { text.wrappedValue },
                                       set: { text.wrappedValue = $0.filter { !$0.isNewline } }),
                  axis: .vertical)
            .labelsHidden()
            .font(.callout.monospaced())
            .multilineTextAlignment(.leading)
            .lineLimit(1...4)
            .frame(maxWidth: .infinity, alignment: .leading)
    }
}

/// A folder path, shortened with ~, and a Choose button.
private struct FolderField: View {
    let url: URL?
    let placeholder: String
    let choose: () -> Void

    var body: some View {
        HStack {
            Image(systemName: "externaldrive")
                .foregroundStyle(.secondary)
            Text(url.map { ($0.path as NSString).abbreviatingWithTildeInPath } ?? placeholder)
                .lineLimit(1)
                .truncationMode(.head)
                .foregroundStyle(url == nil ? .secondary : .primary)
                .help(url?.path ?? "")
            Spacer()
            Button("Choose…", action: choose)
        }
    }
}
