import AppKit
import UniformTypeIdentifiers
import ColorPipeline
import Sidecar

/// Presets: saved groups of settings, applied to the selected photos as one
/// undo step. Kept as files in `PresetLibrary.standard`'s folder, which is
/// renamed and organised in Finder; the list is read again on coming back.
extension DevelopModel {
    func loadPresets() {
        let found = PresetLibrary.standard.entries()
        if found != presets { presets = found }
    }

    /// Gives the selected photos (or `target` and those selected with it)
    /// the preset's groups; everything else on each stays as it was.
    func usePreset(_ entry: PresetEntry, on target: URL? = nil) {
        let preset: Preset
        do {
            preset = try Preset.read(entry.url)
        } catch {
            sidecarNotice = "Couldn't use \u{201C}\(entry.name)\u{201D}: "
                + ((error as? PresetError)?.errorDescription ?? "it couldn't be read.")
            loadPresets()
            return
        }
        let urls = targets(for: target)
        guard !urls.isEmpty else { return NSSound.beep() }
        let from = presetEdits(preset.settings)
        let groups = preset.groups
        undoable("Preset \u{201C}\(entry.name)\u{201D}", photos: urls) {
            for url in urls {
                var e = editsOf(url)
                e.take(groups, from: from)
                put(e, onto: [url])
            }
        }
        if groups.contains(.profile), let missing = from.missingLook {
            sidecarNotice = "\u{201C}\(entry.name)\u{201D} uses the look \u{201C}\(missing.name)\u{201D}, "
                + "which isn't on this Mac. Add it in the Profile menu."
        }
    }

    /// The preset's settings as edits, with its look found on this Mac.
    private func presetEdits(_ settings: EditSettings) -> PhotoEdits {
        var looks = lookCache
        for look in Look.builtIns { looks[look.folder!.path] = look }
        if let reference = settings.look, !reference.isNone, looks[reference.path] == nil,
           let look = try? Look.load(folder: URL(fileURLWithPath: reference.path, isDirectory: true)) {
            looks[reference.path] = look
            lookCache[reference.path] = look
        }
        return PhotoEdits(sidecar: settings, looks: looks, defaultLook: nil)
    }

    /// The open photo's settings in `groups`, as a preset.
    func presetFromOpenPhoto(_ groups: [PresetGroup]) -> Preset? {
        guard let url = selection else { return nil }
        // No look written as none, not left to each photo's default.
        let settings = currentEdits.sidecarSettings(for: url, defaultLook: nil)
        return Preset(groups: groups, settings: settings)
    }

    /// The Edit panel's sections changed on the open photo, as each
    /// section marks itself edited: what Save Preset ticks to start with.
    func editedPresetGroups() -> Set<PresetGroup> {
        guard let url = selection else { return [] }
        let e = currentEdits, plain = startingEdits(for: url)
        var groups = Set<PresetGroup>()
        if e.missingLook != nil || e.look != plain.look || (e.look != nil && e.lookAmount != 1) || e.blackAndWhite {
            groups.insert(.profile)
        }
        let whiteBalanceEdited: Bool
        if isDisplayImage {
            whiteBalanceEdited = abs(e.temperature) >= 0.5 || abs(e.tint) >= 0.5
        } else if let a = asShot {
            whiteBalanceEdited = abs(e.temperature - a.kelvin) >= 0.5 || abs(e.tint - a.tint) >= 0.5
        } else {
            whiteBalanceEdited = e.whiteBalancePreset != "As shot"
        }
        if whiteBalanceEdited { groups.insert(.whiteBalance) }
        if e.exposure != 0 || e.contrast != 0 || (!isDisplayImage && !e.recovery) { groups.insert(.basic) }
        if e.saturation != 0 || e.vibrance != 0 { groups.insert(.color) }
        if e.highlights != 0 || e.shadows != 0 || e.whites != 0 || e.blacks != 0 { groups.insert(.highlightsShadows) }
        if !e.toneCurve.isIdentity { groups.insert(.toneCurve) }
        if !e.colorMixer.isNeutral { groups.insert(.selectiveColor) }
        if !e.splitToning.isNeutral { groups.insert(.splitToning) }
        if e.sharpening.isOn { groups.insert(.sharpening) }
        if e.noiseReduction != rawDefaultNoise { groups.insert(.noiseReduction) }
        if e.lens != plain.lens { groups.insert(.lensCorrections) }
        if e.grainAmount > 0 { groups.insert(.grain) }
        return groups
    }

    /// Whether a preset of this name is already at the top of the folder.
    func presetExists(named name: String) -> Bool {
        guard let url = try? PresetLibrary.standard.url(named: name) else { return false }
        return FileManager.default.fileExists(atPath: url.path)
    }

    func savePreset(named name: String, groups: [PresetGroup]) {
        guard let preset = presetFromOpenPhoto(groups) else { return NSSound.beep() }
        do {
            try PresetLibrary.standard.save(preset, named: name)
            loadPresets()
            notify("Saved the preset \u{201C}\(name.trimmingCharacters(in: .whitespaces))\u{201D}", for: 4)
        } catch {
            sidecarNotice = "Couldn't save the preset: \(error.localizedDescription)"
        }
    }

    func importPresets() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = true
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = true
        panel.allowedContentTypes = [.json, .folder]
            + PresetConversion.fileExtensions.sorted().compactMap { UTType(filenameExtension: $0) }
        panel.prompt = "Import"
        panel.message = "Choose presets, or folders of them. Presets from other editors (.xmp, .lrtemplate, "
            + ".costyle) are converted, and their profiles added as looks; a folder becomes a section of the Presets menu."
        guard panel.runModal() == .OK else { return }
        let picked = panel.urls
        begin("import-presets", "Importing presets\u{2026}")
        Task.detached(priority: .userInitiated) {
            // Profiles become looks; the rest, presets.
            let result = PresetLibrary.standard.importPresets(picked, setAside: ProfileConversion.isProfile)
            let profiles = Self.addProfiles(result.setAside)
            let signature = LookLibrary.standard.signature()
            let looks = profiles.added.isEmpty ? nil : LookLibrary.standard.looks()
            await MainActor.run {
                self.end("import-presets")
                self.loadPresets()
                if let looks { self.setLookLibrary(looks, signature: signature) }
                self.reportImport(presets: result, profiles: profiles)
            }
        }
    }

    /// Profiles converted and saved as looks, with what each left out.
    struct ProfilesAdded: Sendable {
        var added: [Look] = []
        var notes: [(name: String, notes: [String])] = []
        var failed: [(name: String, reason: String)] = []
    }

    nonisolated static func addProfiles(_ files: [URL]) -> ProfilesAdded {
        var out = ProfilesAdded()
        for file in files {
            do {
                let (look, notes) = try LookLibrary.standard.addProfile(file)
                out.added.append(look)
                if !notes.isEmpty { out.notes.append((look.name, notes)) }
            } catch {
                out.failed.append((file.lastPathComponent,
                                   (error as? LocalizedError)?.errorDescription ?? "It couldn't be read."))
            }
        }
        return out
    }

    /// A confirmation when all went across; otherwise an alert saying what didn't.
    func reportImport(presets result: PresetLibrary.ImportResult, profiles: ProfilesAdded) {
        var done: [String] = []
        if result.added.count == 1 {
            done.append("Imported the preset \u{201C}\(result.added[0].deletingPathExtension().lastPathComponent)\u{201D}")
        } else if !result.added.isEmpty {
            done.append("Imported \(result.added.count) presets")
        }
        if profiles.added.count == 1 {
            done.append("added the look \u{201C}\(profiles.added[0].name)\u{201D}")
        } else if !profiles.added.isEmpty {
            done.append("added \(profiles.added.count) looks")
        }
        var title = done.joined(separator: " and ")
        if let first = title.first { title = first.uppercased() + title.dropFirst() }

        var notes: [String] = []
        if let note = Self.leftOutNote(result.leftOut, of: result.added.count) { notes.append(note) }
        if !profiles.notes.isEmpty {
            let listed = profiles.notes.prefix(4).map { "\($0.name): \($0.notes.joined(separator: "; "))" }
            let more = profiles.notes.count > 4 ? ["and \(profiles.notes.count - 4) more."] : []
            notes.append("Profiles added as looks, which may not match as made:\n"
                + (listed + more).joined(separator: "\n"))
        }
        let failed = result.failed + profiles.failed
        if !failed.isEmpty {
            let listed = failed.prefix(5).map { "\($0.name): \($0.reason)" }
            let more = failed.count > 5 ? ["and \(failed.count - 5) more."] : []
            notes.append((failed.count == 1 ? "This file wasn't imported:" : "These files weren't imported:")
                + "\n" + (listed + more).joined(separator: "\n"))
        }
        guard !notes.isEmpty else {
            if !title.isEmpty {
                notify(profiles.added.isEmpty ? title : title + " (in the Look menu)", for: 4)
            }
            return
        }
        let alert = NSAlert()
        alert.messageText = title.isEmpty ? "Nothing was imported" : title
        if !profiles.added.isEmpty { notes.insert("Profiles are added as looks, in the Look menu.", at: 0) }
        alert.informativeText = notes.joined(separator: "\n\n")
        alert.runModal()
    }

    /// What converting left out, most common first: "Left out, having no
    /// match here: Clarity (in 4 presets), Vignette."
    nonisolated static func leftOutNote(_ leftOut: [(name: String, settings: [String])], of count: Int) -> String? {
        guard !leftOut.isEmpty else { return nil }
        var tally: [String: Int] = [:], order: [String] = []
        for (_, settings) in leftOut {
            for setting in settings {
                if tally[setting] == nil { order.append(setting) }
                tally[setting, default: 0] += 1
            }
        }
        let names = order.enumerated().sorted {
            (tally[$0.element]!, -$0.offset) > (tally[$1.element]!, -$1.offset)
        }.map(\.element)
        let shown = names.prefix(6).map { name in
            count > 1 && tally[name]! < count ? "\(name) (in \(tally[name]!))" : name
        }
        let more = names.count > 6 ? ", and \(names.count - 6) more" : ""
        let whose = leftOut.count == 1 && count <= 1 ? "" : " from \(leftOut.count) of the presets"
        return "Converted from another editor. Left out\(whose), having no match in Cross Process: "
            + "\(shown.joined(separator: ", "))\(more)."
    }

    func removePreset(_ entry: PresetEntry) {
        do {
            try PresetLibrary.standard.remove(entry)
        } catch {
            sidecarNotice = "Couldn't remove the preset: \(error.localizedDescription)"
        }
        loadPresets()
    }

    func showPresetsInFinder() {
        let folder = PresetLibrary.standard.folder
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        NSWorkspace.shared.open(folder)
    }
}

extension PhotoEdits {
    /// Takes these groups' settings from `other`, keeping the rest.
    mutating func take(_ groups: [PresetGroup], from other: PhotoEdits) {
        for group in groups {
            switch group {
            case .profile:
                look = other.look
                missingLook = other.missingLook
                lookAmount = other.lookAmount
                blackAndWhite = other.blackAndWhite
            case .whiteBalance:
                whiteBalancePreset = other.whiteBalancePreset
                temperature = other.temperature
                tint = other.tint
            case .basic:
                exposure = other.exposure
                contrast = other.contrast
                recovery = other.recovery
            case .color:
                saturation = other.saturation
                vibrance = other.vibrance
            case .highlightsShadows:
                highlights = other.highlights
                shadows = other.shadows
                whites = other.whites
                blacks = other.blacks
            case .toneCurve: toneCurve = other.toneCurve
            case .selectiveColor: colorMixer = other.colorMixer
            case .splitToning: splitToning = other.splitToning
            case .sharpening: sharpening = other.sharpening
            case .noiseReduction: noiseReduction = other.noiseReduction
            case .lensCorrections: lens = other.lens
            case .grain:
                grainAmount = other.grainAmount
                grainSize = other.grainSize
            }
        }
    }
}
