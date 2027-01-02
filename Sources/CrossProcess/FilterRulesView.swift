import Sidecar
import SwiftUI

/// The filter's rows above the grid, as Finder's search shows them: each a
/// field, a test and a value, with − and + to take it away or add one after
/// it. They narrow down the open folder or collection along with the
/// rating and flag filter in the bar below.
struct FilterRulesView: View {
    @Bindable var model: DevelopModel

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 6) {
                Text("Show photos that match")
                Picker("Match", selection: $model.filterRules.matchAll) {
                    Text("all").tag(true)
                    Text("any").tag(false)
                }
                .labelsHidden()
                .fixedSize()
                Text("of these rules")
                Spacer()
                if let progress = model.detailsProgress, model.filterRules.wantsDetails {
                    ProgressView(value: Double(progress.done), total: Double(max(progress.total, 1)))
                        .frame(width: 80)
                        .controlSize(.small)
                    Text("Reading photo details… \(progress.done.formatted()) of \(progress.total.formatted())")
                        .font(.caption).foregroundStyle(.secondary)
                        .monospacedDigit()
                }
                if model.filterRules.isActive {
                    Button("Clear") { model.filterRules.rules = [FilterRules.blankRow] }
                }
                Button("Done") { model.showsFilterRules = false }
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 8)
            // Each row under a line across, as Finder's search rows are.
            ForEach($model.filterRules.rules) { $rule in
                VStack(spacing: 0) {
                    Divider()
                    FilterRuleRow(rule: $rule, model: model,
                                  onAdd: { add(after: rule.id) },
                                  onRemove: { remove(rule.id) })
                        .padding(.horizontal, 14)
                        .padding(.vertical, 6)
                }
                // A row's suggestions hang over the rows below it.
                .zIndex(Double(model.filterRules.rules.count - index(of: rule.id)))
            }
        }
        .controlSize(.small)
        .background(Surface.canvas.color)
        .onAppear { if model.filterRules.rules.isEmpty { model.filterRules.rules = [FilterRules.blankRow] } }
    }

    private func index(of id: UUID) -> Int {
        model.filterRules.rules.firstIndex { $0.id == id } ?? 0
    }

    private func add(after id: UUID) {
        let i = model.filterRules.rules.firstIndex { $0.id == id }.map { $0 + 1 } ?? model.filterRules.rules.count
        // Lets everything through until it's set, as a new row in Finder does.
        model.filterRules.rules.insert(FilterRules.blankRow, at: i)
    }

    private func remove(_ id: UUID) {
        model.filterRules.rules.removeAll { $0.id == id }
        if model.filterRules.rules.isEmpty { model.showsFilterRules = false }
    }
}

private struct FilterRuleRow: View {
    @Binding var rule: FilterRule
    let model: DevelopModel
    let onAdd: () -> Void
    let onRemove: () -> Void

    var body: some View {
        HStack(spacing: 6) {
            Picker("Field", selection: Binding(get: { rule.field }, set: { rule = rule.switched(to: $0) })) {
                ForEach(FilterRule.Field.allCases, id: \.self) { field in
                    Text(field.title).tag(field)
                    if field == .look || field == .added { Divider() }
                }
            }
            .labelsHidden()
            // As wide as its longest item, the same in every row; a wider
            // frame would centre it, out of line with the header on macOS 26.
            .fixedSize()
            Picker("Test", selection: $rule.test) {
                ForEach(rule.field.tests, id: \.self) { Text($0.title).tag($0) }
            }
            .labelsHidden()
            .fixedSize()
            value
            Spacer(minLength: 8)
            // The same box for both: a bare minus is a thin line, and its
            // button would otherwise come out shorter than the plus's.
            Button(action: onRemove) { RowSymbol(name: "minus") }
                .help("Remove this rule")
            Button(action: onAdd) { RowSymbol(name: "plus") }
                .help("Add a rule")
        }
    }

    @ViewBuilder private var value: some View {
        switch rule.field {
        case .rating:
            Picker("Stars", selection: $rule.number) {
                Text("No stars").tag(0.0)
                ForEach(1...5, id: \.self) { Text(String(repeating: "★", count: $0)).tag(Double($0)) }
            }
            .labelsHidden().fixedSize()
        case .flag:
            Picker("Flag", selection: $rule.text) {
                Text("Pick").tag("pick")
                Text("Reject").tag("reject")
                Text("No flag").tag("none")
            }
            .labelsHidden().fixedSize()
        case .kind:
            Picker("Kind", selection: $rule.text) {
                Text("Raw").tag(PhotoFacts.Kind.raw.rawValue)
                Text("JPEG").tag(PhotoFacts.Kind.jpeg.rawValue)
                Text("Virtual copy").tag("copy")
            }
            .labelsHidden().fixedSize()
        case .edited:
            Text("edited").foregroundStyle(.secondary)
        case .look:
            Picker("Look", selection: $rule.text) {
                Text("None").tag("")
                Divider()
                ForEach(model.filterLookNames, id: \.self) { Text($0).tag($0) }
            }
            .labelsHidden().fixedSize()
        case .name:
            TextField("Text", text: $rule.text).frame(maxWidth: 260)
        case .camera, .lens:
            SuggestingField(prompt: rule.field == .camera ? "Camera" : "Lens", text: $rule.text,
                            found: model.foundDetails(rule.field))
        case .iso, .focalLength:
            HStack(spacing: 4) {
                TextField("", value: $rule.number, format: .number.precision(.fractionLength(0)))
                    .frame(width: 70)
                Text(rule.field == .iso ? "ISO" : "mm").foregroundStyle(.secondary)
            }
        case .taken, .added:
            switch rule.test {
            case .withinLast, .notWithinLast:
                HStack(spacing: 4) {
                    TextField("", value: $rule.number, format: .number.precision(.fractionLength(0)))
                        .frame(width: 50)
                    Picker("Unit", selection: $rule.unit) {
                        ForEach(FilterRule.Unit.allCases, id: \.self) { Text($0.title).tag($0) }
                    }
                    .labelsHidden().fixedSize()
                }
            default:
                DatePicker("Date", selection: $rule.date, displayedComponents: .date)
                    .labelsHidden()
                    .datePickerStyle(.field)
                    .fixedSize()
            }
        }
    }
}

/// A row button's symbol, in a fixed square so − and + match.
private struct RowSymbol: View {
    let name: String
    var body: some View {
        Image(systemName: name)
            .fontWeight(.medium)
            .frame(width: 12, height: 12)
    }
}

/// A text field that lists, under it, the values found in the open photos
/// that what's typed could be the start of, narrowing at each key: "N"
/// lists the Nikon cameras and not the Fujifilm ones. ↓ and ↑ move through
/// the list, Return takes the one chosen (or keeps what's typed, if none
/// is), Esc closes it; a click takes one. The chevron lists them all.
///
/// Drawn in the window, not a menu or popover, which would take the
/// typing away from the field; it works the same on every macOS the app
/// runs on.
struct SuggestingField: View {
    let prompt: String
    @Binding var text: String
    let found: [FoundDetail]
    /// How many to show before the list scrolls.
    var rows = 8

    @FocusState private var focused: Bool
    /// The list is up: typing or the chevron opened it, and nothing has
    /// closed it since.
    @State private var open = false
    @State private var showAll = false
    /// The row ↓ and ↑ have reached; nil while none is chosen.
    @State private var chosen: Int?
    /// The field's height (it differs between macOS versions), to hang the list under it.
    @State private var fieldHeight: CGFloat = 22

    private var matches: [FoundDetail] {
        let typed = showAll ? "" : text
        let byValue = Dictionary(found.map { ($0.value, $0) }, uniquingKeysWith: { a, _ in a })
        return FilterSuggestions.matching(found.map(\.value), typed: typed).compactMap { byValue[$0] }
    }

    private var showing: Bool {
        guard open else { return false }
        let list = matches
        // Nothing to add when the one left is what's typed already.
        return !list.isEmpty && !(list.count == 1 && list[0].value.caseInsensitiveCompare(text) == .orderedSame)
    }

    var body: some View {
        let list = showing ? matches : []
        HStack(spacing: 4) {
            TextField(prompt, text: $text)
                .focused($focused)
                .frame(minWidth: 180, maxWidth: 260)
                .onChange(of: text) { _, _ in
                    guard focused else { return }
                    showAll = false
                    chosen = nil
                    open = !text.isEmpty
                }
                .onChange(of: focused) { _, isFocused in
                    if isFocused { return }
                    // Long enough for a click on the list to land first.
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) {
                        if !focused { close() }
                    }
                }
                .onSubmit { if open { close() } }
                .background(GeometryReader { geo in
                    Color.clear
                        .onAppear { fieldHeight = geo.size.height }
                        .onChange(of: geo.size.height) { _, h in fieldHeight = h }
                })
                .overlay(alignment: .topLeading) {
                    if !list.isEmpty {
                        suggestionList(list).offset(y: fieldHeight + 3)
                    }
                }
            if !found.isEmpty {
                Button {
                    if open && showAll { close() } else {
                        showAll = true
                        chosen = nil
                        open = true
                        focused = true
                    }
                } label: {
                    Image(systemName: "chevron.down").frame(width: 12, height: 12)
                }
                .buttonStyle(.borderless)
                .help("Show those in these photos")
            }
        }
        .onChange(of: showing) { _, isShowing in
            TextSuggestionKeys.handler = isShowing ? { code in key(code) } : nil
        }
        .onDisappear { if open { TextSuggestionKeys.handler = nil } }
    }

    private func suggestionList(_ list: [FoundDetail]) -> some View {
        ScrollViewReader { proxy in
            ScrollView {
                VStack(alignment: .leading, spacing: 0) {
                    ForEach(Array(list.enumerated()), id: \.element.value) { i, item in
                        SuggestionRow(item: item, chosen: chosen == i)
                            .id(i)
                            .contentShape(Rectangle())
                            // On the press, before the click ends the field's editing.
                            .gesture(DragGesture(minimumDistance: 0).onChanged { _ in take(item.value) })
                            .onHover { if $0 { chosen = i } }
                    }
                }
                .padding(4)
            }
            .frame(height: min(CGFloat(list.count), CGFloat(rows)) * 22 + 8)
            .onChange(of: chosen) { _, i in if let i { proxy.scrollTo(i) } }
        }
        .frame(minWidth: 220)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 7))
        .overlay(RoundedRectangle(cornerRadius: 7).strokeBorder(.separator))
        .shadow(color: .black.opacity(0.18), radius: 8, y: 3)
        .fixedSize(horizontal: true, vertical: false)
    }

    /// A key while the list shows; true when the list used it.
    private func key(_ code: UInt16) -> Bool {
        let list = matches
        switch code {
        case 125:   // ↓
            chosen = min((chosen ?? -1) + 1, list.count - 1)
        case 126:   // ↑
            chosen = chosen.map { $0 > 0 ? $0 - 1 : nil } ?? nil
        case 36, 76:    // Return, Enter
            guard let chosen, chosen < list.count else { close(); return false }
            take(list[chosen].value)
        case 53:    // Esc
            close()
        default:
            return false
        }
        return true
    }

    private func take(_ value: String) {
        text = value
        close()
    }

    private func close() {
        open = false
        showAll = false
        chosen = nil
    }
}

private struct SuggestionRow: View {
    let item: FoundDetail
    let chosen: Bool

    var body: some View {
        HStack(spacing: 12) {
            Text(item.value)
                .foregroundStyle(chosen ? Color.white : .primary)
            Spacer(minLength: 0)
            Text(item.count.formatted())
                .monospacedDigit()
                .foregroundStyle(chosen ? Color.white.opacity(0.8) : .secondary)
        }
        .lineLimit(1)
        .padding(.horizontal, 8)
        .frame(height: 22)
        .background(chosen ? Color.accentColor : .clear, in: RoundedRectangle(cornerRadius: 4))
    }
}
