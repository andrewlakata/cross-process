import AppKit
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
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = true
        panel.allowedContentTypes = [.json]
        panel.prompt = "Import"
        panel.message = "Choose presets saved by Cross Process. A copy of each is kept in its Presets folder."
        guard panel.runModal() == .OK else { return }
        let result = PresetLibrary.standard.importPresets(panel.urls)
        loadPresets()
        if !result.added.isEmpty {
            notify(result.added.count == 1
                ? "Imported the preset \u{201C}\(result.added[0].deletingPathExtension().lastPathComponent)\u{201D}"
                : "Imported \(result.added.count) presets", for: 4)
        }
        if let first = result.failed.first {
            sidecarNotice = result.failed.count == 1
                ? "\(first.name) wasn't imported: \(first.reason)"
                : "\(result.failed.count) files weren't imported (\(first.name): \(first.reason))"
        }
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
