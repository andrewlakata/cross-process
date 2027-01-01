import Foundation
import Testing
@testable import Sidecar

@Suite struct PresetTests {
    private func folder() throws -> URL {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("cp-presets-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    @Test func savesAndReadsBackWithoutTheCrop() throws {
        let dir = try folder()
        defer { try? FileManager.default.removeItem(at: dir) }
        var settings = EditSettings(exposureEV: 0.5, contrast: 20)
        settings.crop = Crop(x: 0.1, y: 0.1, width: 0.5, height: 0.5, angleDegrees: 2)
        let library = PresetLibrary(folder: dir)
        let url = try library.save(Preset(groups: [.basic, .color], settings: settings), named: "Warm Evening")
        #expect(url.lastPathComponent == "Warm Evening.json")
        let back = try Preset.read(url)
        #expect(back.groups == [.basic, .color])
        #expect(back.settings.exposureEV == 0.5 && back.settings.contrast == 20)
        #expect(back.settings.crop == nil)
    }

    @Test func groupsAreKeptInOrderAndUnknownOnesSkipped() throws {
        #expect(Preset(groups: [.lensCorrections, .basic, .profile], settings: EditSettings()).groups
            == [.profile, .basic, .lensCorrections])
        let json = #"{"format": "cross-process.preset/2", "groups": ["basic", "someday"], "settings": {}}"#
        let dir = try folder()
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appendingPathComponent("Later.json")
        try Data(json.utf8).write(to: url)
        #expect(try Preset.read(url).groups == [.basic])
    }

    /// Saved before the groups matched the panel's sections.
    @Test func firstFormatGroupsBecomeThePanelsSections() throws {
        let json = #"{"format": "cross-process.preset/1", "groups": ["tone", "color", "detail", "lens"], "settings": {}}"#
        let dir = try folder()
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appendingPathComponent("Old.json")
        try Data(json.utf8).write(to: url)
        #expect(try Preset.read(url).groups == [.basic, .color, .highlightsShadows, .selectiveColor, .splitToning,
                                               .sharpening, .noiseReduction, .lensCorrections])
    }

    @Test func listsTopLevelPresetsFirstThenEachFolder() throws {
        let dir = try folder()
        defer { try? FileManager.default.removeItem(at: dir) }
        let library = PresetLibrary(folder: dir)
        let preset = Preset(groups: [.basic], settings: EditSettings())
        for name in ["Preset 10", "Preset 9", "Alpha"] { try library.save(preset, named: name) }
        let travel = dir.appendingPathComponent("Travel/Night", isDirectory: true)
        try FileManager.default.createDirectory(at: travel, withIntermediateDirectories: true)
        try preset.data().write(to: travel.appendingPathComponent("Neon.json"))
        try Data().write(to: dir.appendingPathComponent(".hidden.json"))
        try Data().write(to: dir.appendingPathComponent("notes.txt"))
        let entries = library.entries()
        #expect(entries.map(\.name) == ["Alpha", "Preset 9", "Preset 10", "Neon"])
        #expect(entries.last?.section == "Travel / Night")
        #expect(entries.first?.section == nil)
    }

    @Test func importGivesEachANewNameAndSkipsWhatIsntAPreset() throws {
        let dir = try folder(), from = try folder()
        defer { try? FileManager.default.removeItem(at: dir); try? FileManager.default.removeItem(at: from) }
        let library = PresetLibrary(folder: dir)
        let preset = Preset(groups: [.color], settings: EditSettings(saturation: 10))
        try library.save(preset, named: "Warm")
        let incoming = from.appendingPathComponent("Warm.json")
        try preset.data().write(to: incoming)
        let other = from.appendingPathComponent("Other.json")
        try Data(#"{"format": "something-else/1", "groups": [], "settings": {}}"#.utf8).write(to: other)
        let broken = from.appendingPathComponent("Broken.json")
        try Data("not json".utf8).write(to: broken)
        let result = library.importPresets([incoming, other, broken])
        #expect(result.added.map(\.lastPathComponent) == ["Warm 2.json"])
        #expect(result.failed.map(\.name) == ["Other.json", "Broken.json"])
        #expect(result.failed.first?.reason == "It isn't a Cross Process preset.")
        #expect(library.entries().map(\.name) == ["Warm", "Warm 2"])
    }

    @Test func savingTheSameNameReplacesIt() throws {
        let dir = try folder()
        defer { try? FileManager.default.removeItem(at: dir) }
        let library = PresetLibrary(folder: dir)
        try library.save(Preset(groups: [.basic], settings: EditSettings(exposureEV: 1)), named: "Bright")
        let url = try library.save(Preset(groups: [.basic], settings: EditSettings(exposureEV: 2)), named: " Bright ")
        #expect(library.entries().count == 1)
        #expect(try Preset.read(url).settings.exposureEV == 2)
    }

    @Test func namesAreMadeSafeForFiles() {
        #expect(PresetLibrary.fileName("Day/Night: v2") == "Day-Night- v2")
        #expect(PresetLibrary.fileName("..hidden") == "hidden")
        #expect(PresetLibrary.fileName("   ") == "")
        #expect(throws: PresetError.self) { try PresetLibrary(folder: URL(fileURLWithPath: "/tmp")).url(named: " ") }
    }

    @Test func aPresetNeverCarriesARotation() {
        var s = EditSettings(exposureEV: 0.5)
        s.rotation = 1
        let preset = Preset(groups: PresetGroup.allCases, settings: s)
        #expect(preset.settings.rotation == nil)
        #expect(preset.settings.exposureEV == 0.5)
    }
}
