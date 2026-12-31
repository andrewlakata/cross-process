import Foundation
import Sidecar

/// The selected photos' titles, captions and keywords, as the Info panel
/// shows them: one value where they all agree, nil where they differ.
struct DescriptionSummary: Equatable {
    var title: String?
    var caption: String?
    /// On every selected photo.
    var keywords: [String] = []
    /// On some of them only.
    var partialKeywords: [String] = []
    /// All of them read: editing waits until then, so nothing is written over unseen.
    var ready = false

    static let none = DescriptionSummary(title: "", caption: "", ready: false)
}

/// Titles, captions and keywords: read from each photo's XMP sidecar when
/// the Info panel shows it, saved there off the main thread in order with
/// ratings, one undo step per change across every photo it touched.
extension DevelopModel {
    func description(of url: URL) -> PhotoDescription? { descriptions[url] }

    /// Reads the photos' descriptions in the background, again each time,
    /// so a change made in another app shows.
    func loadDescriptions(for urls: [URL]) {
        descriptionsGeneration += 1
        let generation = descriptionsGeneration
        guard !urls.isEmpty else { descriptionsPending = []; return }
        descriptionsPending = Set(urls.filter { descriptions[$0] == nil })
        describedDuringRead = []
        Task.detached(priority: .userInitiated) {
            var read: [URL: PhotoDescription] = [:]
            for (i, url) in urls.enumerated() {
                read[url] = XMPSidecar.readDescription(for: url)
                // Show the first (the open photo) without waiting for a long selection.
                let done = i + 1
                if done == 1 || done % 200 == 0 || done == urls.count {
                    let batch = read
                    read = [:]
                    let stop = await MainActor.run { () -> Bool in
                        guard generation == self.descriptionsGeneration else { return true }
                        for (url, d) in batch where !self.describedDuringRead.contains(url) {
                            if self.descriptions[url] != d { self.descriptions[url] = d }
                            self.descriptionsPending.remove(url)
                        }
                        return false
                    }
                    if stop { return }
                }
            }
        }
    }

    func describing(_ urls: [URL]) -> DescriptionSummary {
        guard !urls.isEmpty else { return .none }
        let known = urls.compactMap { descriptions[$0] }
        guard known.count == urls.count, let first = known.first else { return .none }
        var s = DescriptionSummary(ready: true)
        s.title = known.allSatisfy { $0.title == first.title } ? first.title : nil
        s.caption = known.allSatisfy { $0.caption == first.caption } ? first.caption : nil
        var counts: [String: Int] = [:]
        var order: [String] = []
        var spelling: [String: String] = [:]
        for d in known {
            for k in d.keywords {
                let key = k.lowercased()
                if counts[key] == nil { order.append(key); spelling[key] = k }
                counts[key, default: 0] += 1
            }
        }
        s.keywords = order.filter { counts[$0] == known.count }.compactMap { spelling[$0] }
        s.partialKeywords = order.filter { counts[$0] != known.count }.compactMap { spelling[$0] }
        return s
    }

    /// Every keyword read so far, for completing one being typed.
    var knownKeywords: [String] {
        PhotoDescription.unique(descriptions.values.flatMap(\.keywords)).sorted {
            $0.localizedCaseInsensitiveCompare($1) == .orderedAscending
        }
    }

    /// Saves the Info panel's changes to these photos as one undo step:
    /// a title or caption to set (nil leaves each as it is), keywords to
    /// add and to remove.
    func changeDescriptions(of urls: [URL], title: String?, caption: String?,
                            adding added: [String], removing removed: [String]) {
        let title = title?.trimmingCharacters(in: .whitespacesAndNewlines)
        let caption = caption?.trimmingCharacters(in: .whitespacesAndNewlines)
        let changes = [title.map { _ in "Title" }, caption.map { _ in "Caption" },
                       added.isEmpty && removed.isEmpty ? nil : "Keywords"].compactMap { $0 }
        guard !changes.isEmpty else { return }
        changeDescriptions(changes.count == 1 ? changes[0] : "Description", of: urls) { d in
            var d = d.changingKeywords(adding: added, removing: removed)
            if let title { d.title = title }
            if let caption { d.caption = caption }
            return d
        }
    }

    /// One undo step. Only photos already read change: the panel waits for them.
    private func changeDescriptions(_ name: String, of urls: [URL],
                                    _ change: @escaping @Sendable (PhotoDescription) -> PhotoDescription) {
        let ready = urls.filter { descriptions[$0] != nil }
        guard ready.contains(where: { change(descriptions[$0]!) != descriptions[$0] }) else { return }
        undoable(name, photos: ready) {
            for url in ready where change(descriptions[url]!) != descriptions[url] {
                applyDescription(to: url, change)
            }
        }
    }

    /// Changes one photo's description here at once and in its sidecar
    /// after, reading the sidecar again first, so a field another app
    /// changed meanwhile stays.
    func applyDescription(to url: URL, _ change: @escaping @Sendable (PhotoDescription) -> PhotoDescription) {
        descriptions[url] = change(descriptions[url] ?? .empty)
        describedDuringRead.insert(url)
        guard !savingDisabled else { return }
        Self.sidecarQueue.async {
            let result = Result { try XMPSidecar.updateDescription(for: url, change) }
            Task { @MainActor in
                switch result {
                case .success:
                    if self.sidecarNotice != nil { self.sidecarNotice = nil }
                case .failure(let error):
                    self.sidecarNotice = "Could not save the description of \(url.lastPathComponent): \(error)"
                }
            }
        }
    }
}
