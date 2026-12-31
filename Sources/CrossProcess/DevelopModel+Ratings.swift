import Foundation
import Sidecar

/// Which photos the grid and film strip show.
struct PhotoFilter: Equatable {
    /// 0 shows every rating.
    var minStars = 0
    var picksOnly = false
    /// Rejected photos show, dimmed, unless hidden here.
    var hideRejected = false

    func passes(_ r: PhotoRating) -> Bool {
        if r.flag == .reject { return !hideRejected && !picksOnly }
        if picksOnly && r.flag != .pick { return false }
        return r.stars >= minStars
    }

    var isActive: Bool { self != PhotoFilter() }
}

/// Ratings and flags: kept in memory per folder, saved to each photo's XMP
/// sidecar off the main thread, in order.
extension DevelopModel {
    nonisolated static let sidecarQueue = DispatchQueue(label: "cross-process.sidecars", qos: .utility)

    var visibleFiles: [URL] { files.filter { filter.passes(rating(of: $0)) } }

    /// A virtual copy's rating and flag are its photo's: they're the file's,
    /// in its XMP.
    func rating(of url: URL) -> PhotoRating { ratings[url.originalPhoto] ?? .unrated }

    var selectedRating: PhotoRating? { selection.map(rating(of:)) }

    /// Reads every sidecar in the folder in the background; on a NAS that is
    /// one small read per photo.
    func loadRatings() {
        ratingsGeneration += 1
        let generation = ratingsGeneration
        // Only photos the listing found an XMP for: on a NAS every read counts.
        let urls = sidecarHints.map { hints in files.filter(hints.hasXMP) } ?? files
        ratings = [:]
        sidecarNotice = nil
        // A read still going for the folder before stops here.
        ratingsCancel?.value = true
        let cancel = CancelFlag()
        ratingsCancel = cancel
        end("ratings")
        // Kept in the folder index: nothing to read.
        if let known = sidecarHints?.ratings {
            ratings = known
            return
        }
        if !urls.isEmpty { begin("ratings", "Reading ratings…") }
        Task.detached(priority: .utility) {
            var read: [URL: PhotoRating] = [:]
            for url in urls {
                if cancel.value { return }
                read[url] = XMPSidecar.readRating(for: url)
            }
            await MainActor.run {
                guard generation == self.ratingsGeneration else { return }
                self.end("ratings")
                // Keep anything rated while the read was running.
                self.ratings = read.merging(self.ratings) { _, new in new }
            }
        }
    }

    /// Ratings found changed on disk for the open photos (unrated ones left
    /// out of `known`).
    func mergeRatings(_ known: [URL: PhotoRating]) {
        for url in files where ratings[url] != known[url] { ratings[url] = known[url] }
    }

    /// Rates the selected photos, or `target` and the photos selected with
    /// it (just `target` if it is not selected, or with `alone`).
    func setStars(_ stars: Int, for target: URL? = nil, alone: Bool = false) {
        let urls = alone ? [target ?? selection].compactMap { $0 } : targets(for: target)
        undoable("Rating", photos: urls) {
            for url in urls {
                var r = rating(of: url)
                r.stars = max(0, min(5, stars))
                if r.flag == .reject { r.flag = .none }   // a reject has no stars in XMP
                applyRating(r, to: url)
            }
        }
    }

    /// Flags the selected photos, or `target` and those selected with it.
    /// The same flag again, on all of them, clears it.
    func setFlag(_ flag: PhotoRating.Flag, for target: URL? = nil) {
        let urls = targets(for: target)
        let clear = flag != .none && !urls.isEmpty && urls.allSatisfy { rating(of: $0).flag == flag }
        let name = clear || flag == .none ? "Unflag" : flag == .pick ? "Pick" : "Reject"
        undoable(name, photos: urls) {
            for url in urls {
                var r = rating(of: url)
                r.flag = clear ? .none : flag
                if r.flag == .reject { r.stars = 0 }
                applyRating(r, to: url)
            }
        }
    }

    /// Rating a photo the filter then hides moves on to the next one.
    func applyRating(_ rating: PhotoRating, to url: URL) {
        let visibleBefore = visibleFiles
        ratings[url.originalPhoto] = rating
        if !filter.passes(rating), let i = visibleBefore.firstIndex(of: url) {
            let rest = visibleBefore.filter { $0 != url }
            selection = rest.isEmpty ? nil : rest[min(i, rest.count - 1)]
        }
        guard !savingDisabled else { return }
        Self.sidecarQueue.async {
            let result = Result { try XMPSidecar.write(rating, for: url) }
            Task { @MainActor in
                switch result {
                case .success:
                    self.folderIndex.noteRating(rating, of: url)
                    if self.sidecarNotice != nil { self.sidecarNotice = nil }
                case .failure(let error):
                    self.sidecarNotice = "Could not save the rating for \(url.lastPathComponent): \(error)"
                }
            }
        }
    }
}
