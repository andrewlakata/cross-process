import Foundation

/// A group of settings a preset can hold: one per section of the Edit
/// panel, in its order and with its names. The rest of a photo's settings
/// stay as they are when a preset is applied; the crop is never in one.
public enum PresetGroup: String, Codable, CaseIterable, Sendable, Identifiable {
    case profile, whiteBalance, basic, color, highlightsShadows, toneCurve, selectiveColor, splitToning
    case sharpening, noiseReduction, lensCorrections, grain

    public var id: String { rawValue }

    /// As the Edit panel's section is titled.
    public var title: String {
        switch self {
        case .profile: "Profile"
        case .whiteBalance: "White balance"
        case .basic: "Basic"
        case .color: "Color"
        case .highlightsShadows: "Highlights & Shadows"
        case .toneCurve: "Tone Curve"
        case .selectiveColor: "Selective Color"
        case .splitToning: "Split Toning"
        case .sharpening: "Sharpening"
        case .noiseReduction: "Noise Reduction"
        case .lensCorrections: "Lens Corrections"
        case .grain: "Grain"
        }
    }

    /// The groups of the first format, which joined some sections.
    static func firstFormat(_ name: String) -> [PresetGroup] {
        switch name {
        case "whiteBalance": [.whiteBalance]
        case "tone": [.basic, .highlightsShadows]
        case "color": [.color, .selectiveColor, .splitToning]
        case "curves": [.toneCurve]
        case "profile": [.profile]
        case "detail": [.sharpening, .noiseReduction]
        case "effects": [.grain]
        case "lens": [.lensCorrections]
        default: []
        }
    }
}

/// Saved settings to apply to other photos: the groups chosen when it was
/// saved, as the photo they came from had them. A group's settings left
/// at their defaults are in the file as nothing, and applied as defaults.
public struct Preset: Codable, Sendable, Equatable {
    public static let currentFormat = "cross-process.preset/2"

    public var format: String
    /// Kept as written: a group a later version adds is skipped here.
    public var groupNames: [String]
    public var settings: EditSettings

    public var groups: [PresetGroup] {
        let chosen: Set<PresetGroup> = format == "cross-process.preset/1"
            ? Set(groupNames.flatMap(PresetGroup.firstFormat))
            : Set(groupNames.compactMap(PresetGroup.init(rawValue:)))
        return PresetGroup.allCases.filter(chosen.contains)
    }

    public init(groups: [PresetGroup], settings: EditSettings) {
        format = Self.currentFormat
        groupNames = PresetGroup.allCases.filter(groups.contains).map(\.rawValue)
        // The crop and rotation are never part of a preset.
        var settings = settings
        settings.crop = nil
        settings.rotation = nil
        self.settings = settings
    }

    enum CodingKeys: String, CodingKey {
        case format, groupNames = "groups", settings
    }

    public static func read(_ url: URL) throws -> Preset {
        let preset = try JSONDecoder().decode(Preset.self, from: Data(contentsOf: url))
        guard preset.format.hasPrefix("cross-process.preset/") else { throw PresetError.notAPreset }
        return preset
    }

    public func data() throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        return try encoder.encode(self)
    }
}

public enum PresetError: Error, LocalizedError {
    case notAPreset
    case noName

    public var errorDescription: String? {
        switch self {
        case .notAPreset: "It isn't a Cross Process preset."
        case .noName: "A preset needs a name."
        }
    }
}

/// A preset file in the library: its name is the file's, and its section
/// the subfolder it's in, if any.
public struct PresetEntry: Hashable, Sendable, Identifiable {
    public var url: URL
    public var name: String
    /// The subfolders it's in, as "Travel" or "Travel / Night"; nil at the top.
    public var section: String?
    public var id: URL { url }
}

/// The presets folder: one `.json` file per preset, grouped by the
/// subfolders they're in. Renamed, moved and grouped in Finder.
public struct PresetLibrary: Sendable {
    public static let fileExtension = "json"
    public let folder: URL

    public init(folder: URL) {
        self.folder = folder
    }

    public static var standard: PresetLibrary {
        PresetLibrary(folder: URL.applicationSupportDirectory
            .appendingPathComponent("cross-process/Presets", isDirectory: true))
    }

    /// Every preset, top-level ones first, then each section, each by name
    /// as Finder sorts them.
    public func entries() -> [PresetEntry] {
        let base = folder.resolvingSymlinksInPath().standardizedFileURL.path
        guard let walk = FileManager.default.enumerator(at: folder, includingPropertiesForKeys: [.isRegularFileKey],
                                                        options: [.skipsHiddenFiles, .skipsPackageDescendants])
        else { return [] }
        var found: [PresetEntry] = []
        for case let url as URL in walk where url.pathExtension.lowercased() == Self.fileExtension {
            let path = url.resolvingSymlinksInPath().standardizedFileURL.path
            guard path.hasPrefix(base + "/") else { continue }
            let folders = path.dropFirst(base.count + 1).split(separator: "/").dropLast()
            found.append(PresetEntry(url: url, name: url.deletingPathExtension().lastPathComponent,
                                     section: folders.isEmpty ? nil : folders.joined(separator: " / ")))
        }
        return found.sorted {
            switch ($0.section, $1.section) {
            case (nil, .some): return true
            case (.some, nil): return false
            case let (a?, b?) where a != b: return a.localizedStandardCompare(b) == .orderedAscending
            default: return $0.name.localizedStandardCompare($1.name) == .orderedAscending
            }
        }
    }

    /// Where a preset of this name is saved, at the top of the folder.
    public func url(named name: String) throws -> URL {
        let clean = Self.fileName(name)
        guard !clean.isEmpty else { throw PresetError.noName }
        return folder.appendingPathComponent(clean).appendingPathExtension(Self.fileExtension)
    }

    /// Saves a preset, replacing one of the same name at the top of the
    /// folder, or in the subfolders given.
    @discardableResult
    public func save(_ preset: Preset, named name: String, in folders: [String] = []) throws -> URL {
        let place = folders.reduce(folder) { $0.appendingPathComponent($1, isDirectory: true) }
        let url = place.appendingPathComponent(try url(named: name).lastPathComponent)
        try FileManager.default.createDirectory(at: place, withIntermediateDirectories: true)
        try preset.data().write(to: url, options: .atomic)
        return url
    }

    /// What importing did: the presets saved, the files that weren't, and
    /// for presets made in other editors, the settings left out of each.
    public struct ImportResult: Sendable {
        public var added: [URL] = []
        public var failed: [(name: String, reason: String)] = []
        public var leftOut: [(name: String, settings: [String])] = []
        /// Files `setAside` picked out (profiles, which become looks),
        /// left for the caller.
        public var setAside: [URL] = []
    }

    /// Every file a chosen file or folder holds that could be a preset, with
    /// the subfolders it's in below what was chosen: a chosen folder is a
    /// section of its own ("Film Pack", "Film Pack / Colour").
    public static func presetFiles(in urls: [URL]) -> [(url: URL, folders: [String])] {
        var found: [(URL, [String])] = []
        let kinds = PresetConversion.fileExtensions.union([fileExtension])
        for url in urls {
            var isFolder: ObjCBool = false
            guard FileManager.default.fileExists(atPath: url.path, isDirectory: &isFolder) else { continue }
            guard isFolder.boolValue else {
                found.append((url, []))
                continue
            }
            let base = url.standardizedFileURL.path
            guard let walk = FileManager.default.enumerator(at: url, includingPropertiesForKeys: [.isRegularFileKey],
                                                            options: [.skipsHiddenFiles, .skipsPackageDescendants])
            else { continue }
            var inFolder: [(URL, [String])] = []
            for case let file as URL in walk where kinds.contains(file.pathExtension.lowercased()) {
                let path = file.standardizedFileURL.path
                guard path.hasPrefix(base + "/") else { continue }
                let below = path.dropFirst(base.count + 1).split(separator: "/").dropLast().map(String.init)
                inFolder.append((file, [url.lastPathComponent] + below))
            }
            found += inFolder.sorted { $0.0.path.localizedStandardCompare($1.0.path) == .orderedAscending }
        }
        return found
    }

    /// Copies presets in, each under a name not yet taken in its section
    /// ("Warm 2"): this app's own, checked first, and those of other
    /// editors, converted. Folders are looked through, each a section.
    /// Files `setAside` picks out are not imported but listed in the result.
    public func importPresets(_ urls: [URL], setAside: (URL) -> Bool = { _ in false }) -> ImportResult {
        var result = ImportResult()
        var taken: [String: Set<String>] = [:]
        for entry in entries() {
            taken[entry.section ?? "", default: []].insert(entry.name.lowercased())
        }
        for (source, folders) in Self.presetFiles(in: urls) {
            if setAside(source) {
                result.setAside.append(source)
                continue
            }
            do {
                let preset: Preset
                var name = source.deletingPathExtension().lastPathComponent
                if PresetConversion.canConvert(source) {
                    let converted = try PresetConversion.convert(source)
                    preset = converted.preset
                    // Inside a pack, the file's name keeps presets apart;
                    // alone, the name the file gives itself.
                    if folders.isEmpty { name = converted.name }
                    if !converted.leftOut.isEmpty { result.leftOut.append((name, converted.leftOut)) }
                } else {
                    preset = try Preset.read(source)
                }
                let cleanFolders = folders.map(Self.fileName).filter { !$0.isEmpty }
                let section = cleanFolders.joined(separator: " / ")
                var names = taken[section, default: []]
                var candidate = Self.fileName(name).isEmpty ? "Preset" : Self.fileName(name)
                let stem = candidate
                var n = 2
                while names.contains(candidate.lowercased()) {
                    candidate = "\(stem) \(n)"
                    n += 1
                }
                names.insert(candidate.lowercased())
                taken[section] = names
                result.added.append(try save(preset, named: candidate, in: cleanFolders))
            } catch {
                result.failed.append((source.lastPathComponent,
                                      (error as? LocalizedError)?.errorDescription ?? "It couldn't be read."))
            }
        }
        return result
    }

    /// Moves a preset to the Trash.
    public func remove(_ entry: PresetEntry) throws {
        try FileManager.default.trashItem(at: entry.url, resultingItemURL: nil)
    }

    /// A name made safe as a file name: no slashes or colons, no leading dot.
    static func fileName(_ name: String) -> String {
        var clean = name.replacingOccurrences(of: "/", with: "-").replacingOccurrences(of: ":", with: "-")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        while clean.hasPrefix(".") { clean.removeFirst() }
        return clean
    }
}
