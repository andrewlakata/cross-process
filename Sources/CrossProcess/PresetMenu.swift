import Sidecar
import SwiftUI

/// The Presets drop-down: apply a preset to the selected photos, save the
/// open photo's settings as one, import, remove, or open the folder they're
/// kept in (to rename and group them in Finder).
struct PresetMenu: View {
    @Bindable var model: DevelopModel
    @State private var saving = false
    @State private var removing: PresetEntry?

    var body: some View {
        let entries = model.presets
        let count = model.selectedCount
        let canApply = model.selection != nil && model.cantEdit == nil
        Menu {
            if entries.isEmpty {
                Text("No presets yet")
            } else {
                if count > 1 {
                    Section("Apply to \(count) Photos") { items(entries.filter { $0.section == nil }, canApply) }
                } else {
                    items(entries.filter { $0.section == nil }, canApply)
                }
                ForEach(sections(entries), id: \.self) { section in
                    Section(section) { items(entries.filter { $0.section == section }, canApply) }
                }
            }
            Divider()
            Button("Save Preset…") { saving = true }
                .disabled(!canApply)
            // After the menu closes: the open panel is modal.
            Button("Import Presets…") { DispatchQueue.main.async { model.importPresets() } }
            Menu("Remove Preset") {
                ForEach(entries) { entry in
                    Button(entry.section.map { "\($0) / \(entry.name)" } ?? entry.name) { removing = entry }
                }
            }
            .disabled(entries.isEmpty)
            Button("Show Presets in Finder") { model.showPresetsInFinder() }
        } label: {
            HStack(spacing: 6) {
                Text(entries.isEmpty ? "No Presets" : "Choose a Preset")
                    .lineLimit(1)
                    .foregroundStyle(entries.isEmpty ? .secondary : .primary)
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
        .help(count > 1 ? "Apply a preset to the \(count) selected photos, or save this photo's settings as one"
              : "Apply a preset to this photo, or save its settings as one")
        .sheet(isPresented: $saving) {
            SavePresetSheet(model: model)
        }
        .confirmationDialog("Remove the preset \u{201C}\(removing?.name ?? "")\u{201D}?",
                            isPresented: Binding(get: { removing != nil }, set: { if !$0 { removing = nil } })) {
            Button("Move to Trash", role: .destructive) {
                if let removing { model.removePreset(removing) }
                removing = nil
            }
        } message: {
            Text("Photos it was applied to keep their settings.")
        }
    }

    private func items(_ entries: [PresetEntry], _ canApply: Bool) -> some View {
        ForEach(entries) { entry in
            Button(entry.name) { model.usePreset(entry) }.disabled(!canApply)
        }
    }

    private func sections(_ entries: [PresetEntry]) -> [String] {
        var seen: [String] = []
        for entry in entries { if let s = entry.section, !seen.contains(s) { seen.append(s) } }
        return seen
    }
}

/// Names a new preset and chooses which of the Edit panel's sections go
/// in it; the ones changed on the open photo start ticked.
private struct SavePresetSheet: View {
    let model: DevelopModel
    @Environment(\.dismiss) private var dismiss
    @State private var name = ""
    @State private var groups: Set<PresetGroup> = []
    @State private var replacing = false
    @State private var nothingEdited = false

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("Save Preset").font(.headline)
            TextField("Name", text: $name, prompt: Text("Preset name"))
                .textFieldStyle(.roundedBorder)
            VStack(alignment: .leading, spacing: 6) {
                Text("Include").font(.subheadline).foregroundStyle(.secondary)
                ForEach(PresetGroup.allCases) { group in
                    Toggle(group.title, isOn: Binding(
                        get: { groups.contains(group) },
                        set: { if $0 { groups.insert(group) } else { groups.remove(group) } }))
                }
                Text(nothingEdited ? "Nothing on this photo has been changed yet."
                     : "Ticked: the sections changed on this photo. Sections left out stay as they are on each photo. "
                        + "The crop is never included.")
                    .font(.caption).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            HStack {
                Button("Select All") { groups = Set(PresetGroup.allCases) }
                Spacer()
                Button("Cancel", role: .cancel) { dismiss() }
                    .keyboardShortcut(.cancelAction)
                Button("Save") { save() }
                    .keyboardShortcut(.defaultAction)
                    .disabled(trimmed.isEmpty || groups.isEmpty)
            }
        }
        .padding(20)
        .frame(width: 340)
        .font(.body)
        .controlSize(.regular)
        .onAppear {
            groups = model.editedPresetGroups()
            nothingEdited = groups.isEmpty
        }
        .alert("Replace \u{201C}\(trimmed)\u{201D}?", isPresented: $replacing) {
            Button("Replace", role: .destructive) { finish() }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("A preset with this name already exists.")
        }
    }

    private var trimmed: String { name.trimmingCharacters(in: .whitespacesAndNewlines) }

    private func save() {
        if model.presetExists(named: trimmed) { replacing = true } else { finish() }
    }

    private func finish() {
        let chosen = PresetGroup.allCases.filter(groups.contains)
        model.savePreset(named: trimmed, groups: chosen)
        dismiss()
    }
}
