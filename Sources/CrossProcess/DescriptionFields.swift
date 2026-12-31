import Sidecar
import SwiftUI

/// Title, caption and keywords of the selected photos, at the foot of the
/// Info panel. Changes are a draft until Save Changes, so typing or a
/// stray click never touches photos by itself; a large selection asks
/// before saving. Moving to other photos drops an unsaved draft. With
/// several selected, a field they differ in reads "Mixed" (left blank, it
/// stays as each photo has it); keywords on only some show dimmed.
struct DescriptionFields: View {
    let model: DevelopModel
    let urls: [URL]

    /// More photos than this, and saving asks first.
    static let confirmAbove = 25

    @State private var title = ""
    @State private var caption = ""
    @State private var added: [String] = []
    @State private var removed: Set<String> = []
    @State private var newKeyword = ""
    @State private var confirming = false

    private var summary: DescriptionSummary { model.describing(urls) }

    /// The title to write, nil to leave each photo's as it is.
    private func titleChange(_ s: DescriptionSummary) -> String? {
        let t = title.trimmingCharacters(in: .whitespacesAndNewlines)
        if let current = s.title { return t == current ? nil : t }
        return t.isEmpty ? nil : t
    }

    private func captionChange(_ s: DescriptionSummary) -> String? {
        let c = caption.trimmingCharacters(in: .whitespacesAndNewlines)
        if let current = s.caption { return c == current ? nil : c }
        return c.isEmpty ? nil : c
    }

    private func hasChanges(_ s: DescriptionSummary) -> Bool {
        titleChange(s) != nil || captionChange(s) != nil || !added.isEmpty || !removed.isEmpty
    }

    var body: some View {
        let s = summary
        let shownKeywords = PhotoDescription.unique(s.keywords.filter { !removed.contains($0.lowercased()) } + added)
        let addedSet = Set(added.map { $0.lowercased() })
        let shownPartial = s.partialKeywords.filter {
            !removed.contains($0.lowercased()) && !addedSet.contains($0.lowercased())
        }
        TitledSection(urls.count > 1 ? "Description · \(urls.count) photos" : "Description") {
            TextField("Title", text: $title, prompt: Text(s.title == nil ? "Mixed" : ""))
            TextField("Caption", text: $caption, prompt: Text(s.caption == nil ? "Mixed" : ""), axis: .vertical)
                .lineLimit(2...6)
            LabeledContent("Keywords") {
                VStack(alignment: .trailing, spacing: 6) {
                    if !shownKeywords.isEmpty || !shownPartial.isEmpty {
                        TrailingFlowLayout(spacing: 4) {
                            ForEach(shownKeywords, id: \.self) { k in
                                KeywordChip(text: k, partial: false, remove: { remove(k) })
                            }
                            ForEach(shownPartial, id: \.self) { k in
                                KeywordChip(text: k, partial: true, add: { add([k]) }, remove: { remove(k) })
                            }
                        }
                    }
                    TextField("Add keyword", text: $newKeyword, prompt: Text("Add keyword"))
                        .labelsHidden()
                        .onSubmit { addTyped() }
                        .help("Return adds it; commas separate several")
                    let matches = suggestions(for: newKeyword, excluding: shownKeywords)
                    if !matches.isEmpty {
                        TrailingFlowLayout(spacing: 4) {
                            ForEach(matches, id: \.self) { k in
                                Button(k) { add([k]); newKeyword = "" }
                                    .buttonStyle(.link)
                                    .font(.system(size: 11))
                            }
                        }
                    }
                }
            }
            HStack {
                Spacer()
                Button("Revert") { show(s) }
                    .disabled(!hasChanges(s))
                Button(urls.count > 1 ? "Save Changes to \(urls.count.formatted()) Photos" : "Save Changes") {
                    if urls.count > Self.confirmAbove { confirming = true } else { save() }
                }
                .disabled(!hasChanges(s))
            }
        }
        .disabled(!s.ready)
        .confirmationDialog("Change the description of \(urls.count.formatted()) photos?", isPresented: $confirming) {
            Button("Save Changes to \(urls.count.formatted()) Photos") { save() }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text(changeList(s))
        }
        .task(id: urls) { model.loadDescriptions(for: urls) }
        .onAppear { show(s) }
        // Other photos, or theirs read in: the fields show them afresh.
        .onChange(of: urls) { _, _ in show(summary) }
        .onChange(of: s) { old, new in
            if !hasChanges(old) { show(new) }
        }
    }

    private func show(_ s: DescriptionSummary) {
        title = s.title ?? ""
        caption = s.caption ?? ""
        added = []
        removed = []
        newKeyword = ""
    }

    private func add(_ words: [String]) {
        for w in words {
            removed.remove(w.lowercased())
            if !added.contains(where: { $0.lowercased() == w.lowercased() }) { added.append(w) }
        }
    }

    private func remove(_ word: String) {
        let l = word.lowercased()
        let wasAdded = added.contains { $0.lowercased() == l }
        added.removeAll { $0.lowercased() == l }
        // One just added and not on any photo yet needs nothing removed.
        let s = summary
        if !wasAdded || (s.keywords + s.partialKeywords).contains(where: { $0.lowercased() == l }) {
            removed.insert(l)
        }
    }

    private func addTyped() {
        add(PhotoDescription.unique(newKeyword.split(separator: ",").map(String.init)))
        newKeyword = ""
    }

    private func save() {
        let s = model.describing(urls)
        guard s.ready else { return }
        if !newKeyword.trimmingCharacters(in: .whitespaces).isEmpty { addTyped() }
        model.changeDescriptions(of: urls, title: titleChange(s), caption: captionChange(s),
                                 adding: added, removing: Array(removed))
        show(model.describing(urls))
    }

    /// What saving will do, for the confirmation.
    private func changeList(_ s: DescriptionSummary) -> String {
        var parts: [String] = []
        if let t = titleChange(s) { parts.append(t.isEmpty ? "Clear the title" : "Title: \(t)") }
        if let c = captionChange(s) { parts.append(c.isEmpty ? "Clear the caption" : "Caption: \(c)") }
        if !added.isEmpty { parts.append("Add: " + added.joined(separator: ", ")) }
        if !removed.isEmpty { parts.append("Remove: " + removed.sorted().joined(separator: ", ")) }
        return parts.joined(separator: "\n")
    }

    /// Keywords used before that begin with what's typed (any word of them).
    private func suggestions(for typed: String, excluding present: [String]) -> [String] {
        let t = typed.trimmingCharacters(in: .whitespaces).lowercased()
        guard !t.isEmpty, !t.contains(",") else { return [] }
        let have = Set(present.map { $0.lowercased() })
        return model.knownKeywords.filter { k in
            let l = k.lowercased()
            return !have.contains(l) && l != t && (l.hasPrefix(t) || l.split(separator: " ").contains { $0.hasPrefix(t) })
        }
        .prefix(6).map { $0 }
    }
}

/// One keyword: a removable chip; dimmed, with a + to add it to the rest,
/// when only some of the selected photos have it.
private struct KeywordChip: View {
    let text: String
    let partial: Bool
    var add: (() -> Void)?
    let remove: () -> Void

    var body: some View {
        HStack(spacing: 3) {
            Text(text).lineLimit(1)
            if partial, let add {
                Button(action: add) { Image(systemName: "plus") }
                    .help("Add “\(text)” to every selected photo")
            }
            Button(action: remove) { Image(systemName: "xmark") }
                .help(partial ? "Remove “\(text)” from the photos that have it" : "Remove “\(text)”")
        }
        .buttonStyle(.plain)
        .font(.system(size: 11))
        .padding(.horizontal, 6)
        .padding(.vertical, 2)
        .background(Capsule().fill(Monochrome.selectedFill))
        .overlay(Capsule().strokeBorder(Color.primary.opacity(partial ? 0.25 : 0), style: StrokeStyle(lineWidth: 1, dash: [2, 2])))
        .opacity(partial ? 0.6 : 1)
    }
}

/// Lays its views out in rows, wrapping, right-aligned as the panel's values are.
struct TrailingFlowLayout: Layout {
    var spacing: CGFloat = 4

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let rows = arrange(subviews, width: proposal.width ?? .infinity)
        let width = rows.map(\.width).max() ?? 0
        let height = rows.map(\.height).reduce(0, +) + spacing * CGFloat(max(rows.count - 1, 0))
        return CGSize(width: min(width, proposal.width ?? width), height: height)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        var y = bounds.minY
        for row in arrange(subviews, width: bounds.width) {
            var x = bounds.maxX - row.width
            for i in row.indices {
                let size = subviews[i].sizeThatFits(.unspecified)
                subviews[i].place(at: CGPoint(x: x, y: y + (row.height - size.height) / 2), proposal: ProposedViewSize(size))
                x += size.width + spacing
            }
            y += row.height + spacing
        }
    }

    private struct Row { var indices: [Int] = []; var width: CGFloat = 0; var height: CGFloat = 0 }

    private func arrange(_ subviews: Subviews, width: CGFloat) -> [Row] {
        var rows: [Row] = [Row()]
        for i in subviews.indices {
            let size = subviews[i].sizeThatFits(.unspecified)
            let needed = rows[rows.count - 1].indices.isEmpty ? size.width : rows[rows.count - 1].width + spacing + size.width
            if needed > width, !rows[rows.count - 1].indices.isEmpty {
                rows.append(Row())
            }
            var row = rows[rows.count - 1]
            row.width = row.indices.isEmpty ? size.width : row.width + spacing + size.width
            row.height = max(row.height, size.height)
            row.indices.append(i)
            rows[rows.count - 1] = row
        }
        return rows.filter { !$0.indices.isEmpty }
    }
}
