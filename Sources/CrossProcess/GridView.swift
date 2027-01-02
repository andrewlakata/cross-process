import Sidecar
import SwiftUI

/// The open folder as a grid of thumbnails. Click to select, double-click to
/// open the photo in the loupe; click the stars under a photo to rate it, or
/// use 0–5, P (pick), X (reject) and U (unflag) on the selected one. The bar
/// at the bottom filters by rating and flag. Rejects stay in place, dimmed,
/// unless the filter hides them.
struct GridView: View {
    @Bindable var model: DevelopModel

    var body: some View {
        let files = model.visibleFiles
        VStack(spacing: 0) {
            if model.showsFilterRules {
                // Above the grid, so a row's suggestions show over the photos.
                FilterRulesView(model: model).zIndex(1)
                Divider()
            }
            ScrollViewReader { proxy in
                ScrollView {
                    LazyVGrid(columns: [GridItem(.adaptive(minimum: model.gridSize, maximum: model.gridSize * 1.3),
                                                 spacing: 14)],
                              spacing: 16, pinnedViews: [.sectionHeaders]) {
                        ForEach(groups(files), id: \.folder) { group in
                        Section {
                        ForEach(group.photos, id: \.self) { url in
                            ThumbnailCell(url: url, width: model.gridSize, selected: url == model.selection,
                                          alsoSelected: model.extraSelection.contains(url),
                                          edited: model.isEdited(url), rating: model.rating(of: url),
                                          onRate: { model.setStars($0, for: url, alone: true) },
                                          version: model.thumbnailVersion(url),
                                          onShow: { model.ensureThumbnail(url) },
                                          onVisible: { model.thumbnail(url, isVisible: $0) },
                                          unavailable: model.unavailability(of: url))
                                .id(url)
                                // Select on the first click. A double-tap gesture beside a single
                                // one would hold every click for the double-click interval.
                                // ⌘- and Shift-click select several (DevelopModel+Selection).
                                .onTapGesture { model.click(url) }
                                .simultaneousGesture(TapGesture(count: 2).onEnded { model.open(url) })
                                .contextMenu { PhotoMenu(model: model, url: url, canOpen: true) }
                                .photoDrag(model: model, url: url)
                        }
                        } header: {
                            if let title = group.title { FolderHeader(title: title, count: group.photos.count) }
                        }
                        }
                    }
                    .padding(.horizontal, 18)
                    .padding(.vertical, 18)
                }
                .onAppear {
                    if let selection = model.selection { proxy.scrollTo(selection, anchor: .center) }
                }
                .onChange(of: model.selection) { _, url in
                    if let url { withAnimation(.easeOut(duration: 0.2)) { proxy.scrollTo(url) } }
                }
            }
            .background(Surface.canvas.color)
            .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { model.gridWidth = $0 }
            .overlay {
                if model.isListing && files.isEmpty {
                    LoadingLabel(text: "Finding photos…")
                } else if model.isListing {
                    EmptyView()
                } else if files.isEmpty {
                    if model.files.isEmpty {
                        Text(model.collection?.emptyText
                             ?? (model.folder == nil ? "No folder open"
                             : model.includeSubfolders ? "No raw files in this folder or its subfolders"
                             : "No raw files in this folder"))
                            .foregroundStyle(.secondary)
                    } else {
                        VStack(spacing: 8) {
                            Text("No photos match the filter").foregroundStyle(.secondary)
                            Button("Show All") { model.clearFilters() }
                        }
                    }
                }
            }
            Divider()
            HStack(spacing: 12) {
                Text(summary).font(.caption).foregroundStyle(.secondary)
                if model.isListing && !files.isEmpty {
                    ProgressView().controlSize(.mini)
                    Text("Finding more…").font(.caption).foregroundStyle(.secondary)
                }
                if let notice = model.sidecarNotice {
                    Label(notice, systemImage: "exclamationmark.triangle")
                        .font(.caption).foregroundStyle(.orange).lineLimit(1)
                }
                Spacer()
                SortMenu(model: model)
                Divider().frame(height: 14)
                FilterBar(filter: $model.filter)
                Button { model.showsFilterRules.toggle() } label: {
                    Image(systemName: model.filterRules.isActive ? "line.3.horizontal.decrease.circle.fill"
                          : "line.3.horizontal.decrease.circle")
                        .foregroundStyle(model.filterRules.isActive ? Color.accentColor : .secondary)
                }
                .buttonStyle(.borderless)
                .help(model.showsFilterRules ? "Hide the filter rules (⌘F)"
                      : "Filter by date, camera, lens, look, name and more (⌘F)")
                .accessibilityLabel("Filter rules")
                Divider().frame(height: 14)
                Image(systemName: "square.grid.3x3").font(.caption).foregroundStyle(.secondary)
                ResettableSlider(value: Binding(get: { Double(model.gridSize) }, set: { model.gridSize = CGFloat($0) }),
                                 range: 110...320, reset: { model.gridSize = DevelopModel.defaultGridSize })
                    .frame(width: 140)
                    .controlSize(.small)
                    .help("Thumbnail size; double-click for the standard size")
                Image(systemName: "square.grid.2x2").font(.caption).foregroundStyle(.secondary)
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 6)
        }
    }

    struct PhotoGroup {
        let folder: URL
        /// nil when every photo is in the open folder itself: no header then.
        let title: String?
        let photos: [URL]
    }

    /// Photos of each subfolder together, in listing order, under its path
    /// from the open folder.
    private func groups(_ files: [URL]) -> [PhotoGroup] {
        // A collection, smart or made by hand, is one run in time order
        // across folders, with no folder headings.
        if model.isCollection, let first = files.first {
            return [PhotoGroup(folder: first.photoFolder, title: nil, photos: files)]
        }
        var result: [(folder: URL, photos: [URL])] = []
        for url in files {
            let folder = url.photoFolder
            if result.last?.folder == folder { result[result.count - 1].photos.append(url) }
            else { result.append((folder, [url])) }
        }
        let root = model.folder?.standardizedFileURL.path ?? ""
        let headed = result.count > 1 || result.first.map { $0.folder.standardizedFileURL.path != root } ?? false
        return result.map { group in
            let path = group.folder.standardizedFileURL.path
            let title = path == root ? (model.folder?.lastPathComponent ?? path)
                : path.hasPrefix(root + "/") ? String(path.dropFirst(root.count + 1)) : group.folder.lastPathComponent
            return PhotoGroup(folder: group.folder, title: headed ? title : nil, photos: group.photos)
        }
    }

    private var summary: String {
        let all = model.files.count, shown = model.visibleFiles.count
        var count = "\(all) photo\(all == 1 ? "" : "s")"
        if shown != all { count = "\(shown) of " + count }
        let picks = model.files.count { model.rating(of: $0).flag == .pick }
        let rejects = model.files.count { model.rating(of: $0).flag == .reject }
        var parts = [count]
        if picks > 0 { parts.append("\(picks) picked") }
        if rejects > 0 { parts.append("\(rejects) rejected") }
        if let title = model.sourceTitle { parts.insert(title, at: 0) }
        return parts.joined(separator: " · ")
    }
}

/// A subfolder's name over its photos; stays at the top while they scroll.
private struct FolderHeader: View {
    let title: String
    let count: Int

    var body: some View {
        HStack(spacing: 6) {
            Image(systemName: "folder").foregroundStyle(.secondary)
            Text(title).fontWeight(.semibold)
            Text("\(count)").foregroundStyle(.secondary).monospacedDigit()
            Spacer()
        }
        .font(.callout)
        .padding(.vertical, 6)
        .padding(.horizontal, 4)
        .background(Surface.canvas.color.opacity(0.95))
    }
}

/// Minimum stars, picks only, and whether rejects show.
/// The order of the photos: file name (or the collection's order),
/// capture date or rating, either way round.
struct SortMenu: View {
    @Bindable var model: DevelopModel

    var body: some View {
        let inCollection = model.isCollection
        Menu {
            Picker("Sort By", selection: $model.sort) {
                ForEach(PhotoSort.allCases) { Text($0.title(inCollection: inCollection)).tag($0) }
            }
            .pickerStyle(.inline)
            Picker("Order", selection: $model.sortAscending) {
                Text(model.sort.orderTitle(ascending: true)).tag(true)
                Text(model.sort.orderTitle(ascending: false)).tag(false)
            }
            .pickerStyle(.inline)
        } label: {
            Label(model.sort.title(inCollection: inCollection), systemImage: "arrow.up.arrow.down")
        }
        .fixedSize()
        .controlSize(.small)
        .help("Sort the photos")
    }
}

struct FilterBar: View {
    @Binding var filter: PhotoFilter

    var body: some View {
        HStack(spacing: 10) {
            Picker("Rating", selection: $filter.minStars) {
                Text("Any rating").tag(0)
                ForEach(1...5, id: \.self) { n in
                    Text(String(repeating: "★", count: n) + (n < 5 ? " or more" : "")).tag(n)
                }
            }
            .labelsHidden()
            .fixedSize()
            Toggle(isOn: $filter.picksOnly) { Label("Picks", systemImage: "flag.fill") }
                .toggleStyle(.button)
                .fixedSize()
                .help("Show only picks")
            Toggle(isOn: $filter.hideRejected) { Label("Hide Rejects", systemImage: "eye.slash") }
                .toggleStyle(.button)
                .fixedSize()
                .help("Hide rejected photos")
            if filter.isActive {
                Button("Clear") { filter = PhotoFilter() }.buttonStyle(.link)
            }
        }
        .controlSize(.small)
    }
}
