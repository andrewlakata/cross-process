import Import
import SwiftUI

/// Background work under way, for the status bar.
struct Activity: Identifiable, Equatable {
    let id: String
    var text: String
}

extension DevelopModel {
    /// Work that takes this long or more shows in the status bar; anything
    /// quicker would only flicker.
    static let activityDelay = Duration.milliseconds(250)

    /// Starts (or updates the text of) a piece of work shown in the status
    /// bar until `end(_:)` with the same id.
    func begin(_ id: String, _ text: String) {
        if let i = activities.firstIndex(where: { $0.id == id }) {
            if activities[i].text != text { activities[i].text = text }
            return
        }
        let starting = activityTexts[id] == nil
        activityTexts[id] = text
        guard starting else { return }
        Self.log("activity: \(text)")
        activityStarts[id] = Date()
        activityDelays[id] = Task { @MainActor in
            try? await Task.sleep(for: Self.activityDelay)
            guard !Task.isCancelled, let text = self.activityTexts[id] else { return }
            self.activityDelays[id] = nil
            self.activities.append(Activity(id: id, text: text))
        }
    }

    func end(_ id: String) {
        guard activityTexts[id] != nil else { return }
        activityDelays[id]?.cancel()
        activityDelays[id] = nil
        activityTexts[id] = nil
        if let started = activityStarts.removeValue(forKey: id) {
            Self.log("activity done: \(id), \(Int(Date().timeIntervalSince(started) * 1000)) ms")
        }
        activities.removeAll { $0.id == id }
    }
}

/// A thin bar along the bottom of the window: what's going on at the left
/// (folders being checked or listed, a photo opening, thumbnails, exports,
/// imports), or what's shown when nothing is; the loupe's render details at
/// the right.
struct StatusBar: View {
    let model: DevelopModel
    let importer: ImportModel

    static let height: CGFloat = 20

    var body: some View {
        HStack(spacing: 8) {
            if let warning = model.sidecarNotice {
                Label(warning, systemImage: "exclamationmark.triangle")
                    .foregroundStyle(.orange)
                    .lineLimit(1)
                    .help(warning)
            }
            let work = self.work
            if let last = work.last {
                ProgressView()
                    .controlSize(.mini)
                    .scaleEffect(0.7)
                    .frame(width: 10, height: 10)
                Text(last.text).lineLimit(1)
                if work.count > 1 {
                    Text("· \(work.count - 1) more")
                        .foregroundStyle(.quaternary)
                        .help(work.all.map(\.text).joined(separator: "\n"))
                }
            } else if let notice = model.albumNotice {
                Text(notice).lineLimit(1)
            } else {
                Text(summary).lineLimit(1)
            }
            Spacer(minLength: 16)
            if model.layout == .loupe, model.hasImage, !model.renderInfo.isEmpty {
                Text(model.renderInfo)
                    .lineLimit(1)
                    .truncationMode(.head)
                    .monospacedDigit()
            }
        }
        .font(.system(size: 10))
        .foregroundStyle(.tertiary)
        .padding(.horizontal, 12)
        .frame(height: Self.height)
        .frame(maxWidth: .infinity)
        .background(.bar)
        .overlay(alignment: .top) { Divider() }
        .animation(.easeOut(duration: 0.15), value: work.last?.id)
    }

    /// The model's work, with an export or import under way added.
    private var work: (all: [Activity], last: Activity?, count: Int) {
        var all = model.activities
        if model.exporting, let notice = model.exportNotice {
            all.append(Activity(id: "export", text: notice))
        }
        if importer.importing, let p = importer.progress {
            all.append(Activity(id: "import", text: "Importing \(min(p.filesDone + 1, p.fileCount)) of \(p.fileCount)…"))
        }
        return (all, all.last, all.count)
    }

    /// What's open: where from, how many photos, how many selected.
    private var summary: String {
        guard model.source != nil else { return model.roots.isEmpty ? "No folders yet" : "" }
        let count = model.visibleFiles.count
        var parts = [model.sourceTitle ?? "", "\(count.formatted()) photo\(count == 1 ? "" : "s")"]
        if model.selectedCount > 1 { parts.append("\(model.selectedCount.formatted()) selected") }
        return parts.filter { !$0.isEmpty }.joined(separator: " · ")
    }
}
