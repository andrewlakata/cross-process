import CoreGraphics
import Foundation
import ImageIO
import Sidecar
import SwiftUI

/// The open folder's photos across the bottom of the window. Thumbnails are
/// the camera's embedded previews (fast, even over a network), loaded as
/// cells scroll into view. Shows what the grid's filter lets through.
struct Filmstrip: View {
    @Bindable var model: DevelopModel

    static let height: CGFloat = 112

    var body: some View {
        let files = model.visibleFiles
        ScrollViewReader { proxy in
            ScrollView(.horizontal) {
                LazyHStack(spacing: 6) {
                    ForEach(files, id: \.self) { url in
                        ThumbnailCell(url: url, width: 112, selected: url == model.selection,
                                      alsoSelected: model.extraSelection.contains(url),
                                      edited: model.isEdited(url), rating: model.rating(of: url),
                                      version: model.thumbnailVersion(url),
                                      onShow: { model.ensureThumbnail(url) },
                                      onVisible: { model.thumbnail(url, isVisible: $0) },
                                      unavailable: model.unavailability(of: url))
                            .id(url)
                            .onTapGesture { model.click(url) }
                            .contextMenu { PhotoMenu(model: model, url: url, canOpen: false) }
                            .photoDrag(model: model, url: url)
                    }
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 8)
            }
            .scrollIndicators(.automatic)
            .onChange(of: model.selection) { _, url in
                guard let url else { return }
                withAnimation(.easeOut(duration: 0.2)) { proxy.scrollTo(url, anchor: .center) }
            }
            .task {
                // Coming from the grid: start with the selected photo in the
                // middle (or as near as the ends allow), with no animation.
                // Again once laid out, as the lazy row may not have placed
                // the first time.
                guard let url = model.selection else { return }
                proxy.scrollTo(url, anchor: .center)
                try? await Task.sleep(for: .milliseconds(30))
                guard let now = model.selection else { return }
                proxy.scrollTo(now, anchor: .center)
            }
        }
        .frame(height: Self.height)
        .background(Surface.filmstrip.color)
        .overlay {
            if model.isListing && files.isEmpty {
                ProgressView().controlSize(.small)
            } else if files.isEmpty {
                Text(model.collection != nil && model.files.isEmpty ? (model.collection?.emptyText ?? "")
                     : model.folder == nil && model.collection == nil ? "No folder open"
                     : model.files.isEmpty ? "No raw files here" : "No photos match the filter")
                    .font(.callout).foregroundStyle(.secondary)
            }
        }
    }
}

/// A photo's thumbnail with its name under it, for the film strip and grid:
/// a flag badge, stars, and an edited mark. With `onRate`, the stars under
/// the name can be clicked.
struct ThumbnailCell: View {
    let url: URL
    var width: CGFloat = 112
    let selected: Bool
    /// Selected with the open photo, by ⌘- or Shift-click.
    var alsoSelected = false
    let edited: Bool
    var rating = PhotoRating.unrated
    var onRate: ((Int) -> Void)?
    /// Changes when the photo's thumbnail is rendered again.
    var version = 0
    /// Asked once the cell shows, so an edited photo gets its render.
    var onShow: (() -> Void)?
    /// Told when the cell comes into view (true) and leaves it.
    var onVisible: ((Bool) -> Void)?
    /// Why the photo can't be read now, if it can't: the last thumbnail
    /// cached shows, dimmed and marked.
    var unavailable: Unavailable?
    @State private var thumbnail: CGImage?

    private var rejected: Bool { rating.flag == .reject }

    var body: some View {
        VStack(spacing: 3) {
            ZStack {
                Surface.well.color
                if let thumbnail {
                    Image(decorative: thumbnail, scale: 1)
                        .resizable()
                        .scaledToFit()
                        .opacity(rejected ? 0.35 : unavailable != nil ? 0.55 : 1)
                } else if let unavailable {
                    Image(systemName: unavailable.symbol)
                        .font(.system(size: max(14, width / 7)))
                        .foregroundStyle(.tertiary)
                } else {
                    LoadingDots(size: max(12, width / 9))
                }
            }
            .frame(width: width, height: (width / 1.5).rounded())
            .clipShape(RoundedRectangle(cornerRadius: 3))
            .overlay(alignment: .topLeading) { FlagBadge(flag: rating.flag).padding(4) }
            .overlay(alignment: .topTrailing) {
                HStack(spacing: 0) {
                    if let unavailable, thumbnail != nil {
                        Image(systemName: unavailable.symbol)
                            .font(.system(size: 9, weight: .semibold))
                            .padding(3)
                            .background(.black.opacity(0.6), in: RoundedRectangle(cornerRadius: 3))
                            .padding(3)
                    }
                    if let number = url.virtualCopy {
                        // As the edited mark: same size, same backing.
                        Image(systemName: "square.on.square")
                            .font(.system(size: 9, weight: .semibold))
                            .padding(3)
                            .background(.black.opacity(0.6), in: RoundedRectangle(cornerRadius: 3))
                            .padding(3)
                            .help("Virtual copy \(number)")
                    }
                }
            }
            .help(unavailable?.explain(url.lastPathComponent) ?? "")
            .overlay(alignment: .bottomLeading) {
                if onRate == nil, rating.stars > 0 {
                    Text(String(repeating: "★", count: rating.stars))
                        .font(.system(size: 9))
                        .foregroundStyle(.white)
                        .padding(.horizontal, 3).padding(.vertical, 1)
                        .background(.black.opacity(0.6), in: RoundedRectangle(cornerRadius: 3))
                        .padding(3)
                }
            }
            .overlay(alignment: .bottomTrailing) {
                if edited {
                    Image(systemName: "slider.horizontal.3")
                        .font(.system(size: 9, weight: .semibold))
                        .padding(3)
                        .background(.black.opacity(0.6), in: RoundedRectangle(cornerRadius: 3))
                        .padding(3)
                        .help("Edited")
                }
            }
            .overlay {
                RoundedRectangle(cornerRadius: 4)
                    .strokeBorder(selected ? Monochrome.selectedBorder
                                  : alsoSelected ? Monochrome.alsoSelectedBorder : .clear, lineWidth: 2)
                    .padding(-3)
            }
            Text(url.deletingPathExtension().lastPathComponent)
                .font(.caption2.monospaced())
                .foregroundStyle(selected || alsoSelected ? .primary : .secondary)
                .lineLimit(1)
                .truncationMode(.middle)
                .frame(width: width)
            if let onRate {
                StarRating(stars: rating.stars, size: 10, set: onRate)
                    .opacity(rejected ? 0.3 : 1)
            }
        }
        .padding(.horizontal, 3)
        .contentShape(Rectangle())
        .onAppear { onVisible?(true) }
        .onDisappear { onVisible?(false) }
        // The old image stays up while a new one loads: no flash on refresh.
        .task(id: "\(url.path)#\(version)#\(edited)#\(unavailable == nil)") {
            if unavailable != nil {
                thumbnail = await Thumbnails.shared.offline(for: url, edited: edited)
                return
            }
            thumbnail = await Thumbnails.shared.image(for: url)
            if edited { onShow?() }
        }
    }
}

/// Three dots: a thumbnail not read yet. Still, not animated: a SwiftUI
/// animation redraws the whole window every frame, and over a network a
/// big library has thumbnails waiting for minutes, which kept the main
/// thread busy enough to hang the app.
struct LoadingDots: View {
    var size: CGFloat = 16

    var body: some View {
        Image(systemName: "ellipsis")
            .font(.system(size: size, weight: .bold))
            .foregroundStyle(.tertiary)
            .accessibilityLabel("Loading")
    }
}

/// A pick flag or reject mark over a thumbnail.
struct FlagBadge: View {
    let flag: PhotoRating.Flag

    /// Both badges are this wide, whatever the symbol.
    private static let diameter: CGFloat = 16

    var body: some View {
        switch flag {
        case .none: EmptyView()
        case .pick:
            badge("flag.fill", weight: .semibold, color: .white).help("Pick")
        case .reject:
            // The one colour in the chrome: a reject should stand out.
            badge("xmark", weight: .bold, color: .red).help("Rejected")
        }
    }

    private func badge(_ symbol: String, weight: Font.Weight, color: Color) -> some View {
        Image(systemName: symbol)
            .font(.system(size: 8, weight: weight))
            .foregroundStyle(color)
            .frame(width: Self.diameter, height: Self.diameter)
            .background(.black.opacity(0.6), in: Circle())
            .overlay(Circle().strokeBorder(color, lineWidth: 1.25))
    }
}

/// Five clickable stars. Clicking the current rating clears it.
struct StarRating: View {
    let stars: Int
    var size: CGFloat = 12
    let set: (Int) -> Void

    var body: some View {
        HStack(spacing: size * 0.25) {
            ForEach(1...5, id: \.self) { n in
                Image(systemName: n <= stars ? "star.fill" : "star")
                    .font(.system(size: size))
                    .foregroundStyle(n <= stars ? Color.primary : Color.secondary.opacity(0.5))
                    .contentShape(Rectangle())
                    .onTapGesture { set(n == stars ? 0 : n) }
                    .help(n == stars ? "Clear rating" : "\(n) star\(n == 1 ? "" : "s")")
            }
        }
    }
}

/// Embedded raw previews, decoded once and kept in memory for this run,
/// and on disk between runs (DiskCache).
actor Thumbnails {
    static let shared = Thumbnails()
    /// Enough for the largest grid size on a Retina display.
    static let maxPixels = 640

    private var cache: [URL: CGImage] = [:]
    /// Renders of edited photos, shown in place of the embedded preview.
    private var edited: [URL: CGImage] = [:]

    func setEdited(_ image: CGImage?, for url: URL) { edited[url] = image }

    /// What the filmstrip shows for `url`, if it is in memory: the render of
    /// the edits, or (with `edited` false) the camera's preview. Reads nothing.
    func inMemory(for url: URL, edited isEdited: Bool) -> CGImage? {
        edited[url] ?? (isEdited ? nil : cache[url])
    }

    /// At most this many reads from the photos' disk at once: a NAS serves a
    /// few at a time faster than dozens fighting over it.
    static let maxReads = 4
    private var reading = 0
    private var waiting: [CheckedContinuation<Void, Never>] = []

    func image(for url: URL) async -> CGImage? {
        if let render = edited[url] { return render }
        if let hit = cache[url] { return hit }
        // The disk cache is local and quick: no need to queue for it.
        if let cached = await Task.detached(priority: .userInitiated, operation: { Self.cached(url) }).value {
            cache[url] = cached
            return cached
        }
        // Cells ask as they come into view, so the queue runs in that order.
        if reading >= Self.maxReads {
            await withCheckedContinuation { waiting.append($0) }   // handed a slot
        } else {
            reading += 1
        }
        defer {
            // The slot goes straight to the next in line, so none jumps ahead.
            if waiting.isEmpty { reading -= 1 } else { waiting.removeFirst().resume() }
        }
        // Scrolled away while waiting: leave it for when it shows again.
        if Task.isCancelled { return nil }
        if let hit = cache[url] { return hit }
        let image = await Task.detached(priority: .utility) { Self.extractAndCache(url) }.value
        cache[url] = image
        return image
    }

    /// The camera's embedded preview, from the disk cache when it has it.
    nonisolated static func load(_ url: URL) -> CGImage? {
        cached(url) ?? extractAndCache(url)
    }

    nonisolated static func cached(_ url: URL) -> CGImage? {
        guard !SlowIO.isOn, let key = DiskCache.key(for: url, variant: "preview") else { return nil }
        let image = DiskCache.shared.image(for: key)
        if image != nil { DiskCache.shared.remember(key, for: url, variant: "preview") }
        return image
    }

    /// What can be shown for a photo that can't be read (its volume isn't
    /// connected): what's in memory, else the last thumbnail cached for its
    /// path, its edits' render if it has edits. Never reads the photo.
    func offline(for url: URL, edited isEdited: Bool) async -> CGImage? {
        if let render = edited[url] { return render }
        if !isEdited, let hit = cache[url] { return hit }
        let found = await Task.detached(priority: .userInitiated) { () -> CGImage? in
            (isEdited ? DiskCache.shared.lastImage(for: url, variant: "edited") : nil)
                ?? DiskCache.shared.lastImage(for: url, variant: "preview")
        }.value
        return found ?? cache[url]
    }

    nonisolated static func extractAndCache(_ url: URL) -> CGImage? {
        SlowIO.pause()
        let image = extract(url)
        if let image, !SlowIO.isOn, let key = DiskCache.key(for: url, variant: "preview") {
            DiskCache.shared.store(image, for: key)
            DiskCache.shared.remember(key, for: url, variant: "preview")
        }
        return image
    }

    /// The camera's largest embedded preview, upright, for a raw that can't
    /// be decoded. Never decodes the raw itself.
    nonisolated static func largestPreview(_ url: URL) -> CGImage? {
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil) else { return nil }
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageIfAbsent: false,
            kCGImageSourceThumbnailMaxPixelSize: 16384,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceShouldCacheImmediately: true,
        ]
        return CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary)
    }

    nonisolated static func extract(_ url: URL) -> CGImage? {
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil) else { return nil }
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageIfAbsent: true,
            kCGImageSourceThumbnailMaxPixelSize: maxPixels,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceShouldCacheImmediately: true,
        ]
        return CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary)
    }
}

extension Unavailable {
    /// Its mark: a disk crossed out, or a folder or photo that can't be found.
    var symbol: String {
        switch self {
        case .disconnected: "externaldrive.badge.xmark"
        case .missing: "questionmark.folder"
        }
    }
}
