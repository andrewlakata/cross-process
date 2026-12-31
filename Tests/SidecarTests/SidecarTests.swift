import Foundation
import Testing
@testable import Sidecar

@Suite struct SidecarTests {
    let folder: URL

    init() throws {
        folder = FileManager.default.temporaryDirectory
            .appendingPathComponent("cross-process-tests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    }

    var raw: URL { folder.appendingPathComponent("DSC_0001.NEF") }

    @Test func editsLiveInTheXMPSidecar() {
        #expect(SidecarStore.sidecarURL(for: raw).lastPathComponent == "DSC_0001.xmp")
        #expect(SidecarStore.legacyURL(for: raw).lastPathComponent == "DSC_0001.NEF.edit.json")
    }

    @Test func editsKeepTheRatingAndARawJPEGPairKeepsTwoSets() throws {
        try XMPSidecar.write(PhotoRating(stars: 4, flag: .pick), for: raw)
        let jpeg = folder.appendingPathComponent("DSC_0001.JPG")
        try SidecarStore.write(EditDocument(pipelineVersion: 1, settings: EditSettings(exposureEV: 1)), for: raw, expectedHash: nil)
        try SidecarStore.write(EditDocument(pipelineVersion: 1, settings: EditSettings(contrast: 30)), for: jpeg, expectedHash: nil)
        #expect(try SidecarStore.read(for: raw)?.document.settings == EditSettings(exposureEV: 1))
        #expect(try SidecarStore.read(for: jpeg)?.document.settings == EditSettings(contrast: 30))
        #expect(XMPSidecar.readRating(for: raw) == PhotoRating(stars: 4, flag: .pick))
        // And a rating written afterwards keeps the edits.
        try XMPSidecar.write(PhotoRating(stars: 2), for: raw)
        #expect(try SidecarStore.read(for: raw)?.document.settings == EditSettings(exposureEV: 1))
        let docs = try #require(SidecarStore.documents(inXMP: SidecarStore.sidecarURL(for: raw)))
        #expect(Set(docs.keys) == ["nef", "jpg"])
    }

    @Test func olderJSONEditsMoveIntoTheXMP() throws {
        let json = #"{"format": "cross-process.edit/1", "pipelineVersion": 3, "settings": {"exposureEV": 0.7}}"#
        try Data(json.utf8).write(to: SidecarStore.legacyURL(for: raw))
        try XMPSidecar.write(PhotoRating(stars: 3), for: raw)
        let loaded = try #require(try SidecarStore.read(for: raw))
        #expect(SidecarStore.hasSidecar(for: raw))
        // Saving over what was read from the JSON is not an outside change.
        var doc = loaded.document
        doc.settings.contrast = 10
        try SidecarStore.write(doc, for: raw, expectedHash: loaded.contentHash)
        #expect(!FileManager.default.fileExists(atPath: SidecarStore.legacyURL(for: raw).path))
        #expect(try SidecarStore.read(for: raw)?.document.settings == EditSettings(exposureEV: 0.7, contrast: 10))
        #expect(XMPSidecar.readRating(for: raw).stars == 3)
    }

    @Test func migrateMovesOnlyWhatIsThere() throws {
        #expect(try SidecarStore.migrate(for: raw) == false)
        try Data(#"{"format": "cross-process.edit/1", "pipelineVersion": 3, "settings": {"exposureEV": 0.7}}"#.utf8)
            .write(to: SidecarStore.legacyURL(for: raw))
        #expect(try SidecarStore.migrate(for: raw) == true)
        #expect(try SidecarStore.read(for: raw)?.document.settings == EditSettings(exposureEV: 0.7))
        #expect(!FileManager.default.fileExists(atPath: SidecarStore.legacyURL(for: raw).path))
    }

    @Test func anUnreadableXMPIsLeftAlone() throws {
        try Data("not xmp".utf8).write(to: SidecarStore.sidecarURL(for: raw))
        #expect(throws: XMPSidecarError.unreadable) {
            try SidecarStore.write(EditDocument(pipelineVersion: 1), for: raw, expectedHash: nil)
        }
        #expect(try String(contentsOf: SidecarStore.sidecarURL(for: raw), encoding: .utf8) == "not xmp")
    }

    @Test func roundTrip() throws {
        let doc = EditDocument(pipelineVersion: 1, settings: EditSettings(
            exposureEV: 0.3,
            whiteBalance: .custom(temperatureKelvin: 5600, tint: 4),
            crop: Crop(x: 0.1, y: 0.1, width: 0.8, height: 0.8, angleDegrees: 1.5)))
        try SidecarStore.write(doc, for: raw, expectedHash: nil)
        let loaded = try #require(try SidecarStore.read(for: raw))
        #expect(loaded.document == doc)
    }

    @Test func blackAndWhiteRoundTrips() throws {
        var settings = EditSettings(exposureEV: 0.3)
        settings.blackAndWhite = true
        let doc = EditDocument(pipelineVersion: 1, settings: settings)
        try SidecarStore.write(doc, for: raw, expectedHash: nil)
        let loaded = try #require(try SidecarStore.read(for: raw))
        #expect(loaded.document.settings.blackAndWhite == true)
        #expect(EditSettings().merging(settings).blackAndWhite == true)
    }

    @Test func unsetFieldsAreNotWritten() throws {
        let doc = EditDocument(pipelineVersion: 1, settings: EditSettings(exposureEV: 1))
        try SidecarStore.write(doc, for: raw, expectedHash: nil)
        let text = try String(contentsOf: SidecarStore.sidecarURL(for: raw), encoding: .utf8)
        #expect(text.contains("exposureEV"))
        #expect(!text.contains("contrast"))
    }

    @Test func noSidecarMeansNoEdits() throws {
        #expect(try SidecarStore.read(for: raw) == nil)
    }

    @Test func outsideChangeIsDetected() throws {
        let hash = try SidecarStore.write(EditDocument(pipelineVersion: 1), for: raw, expectedHash: nil)
        // Another Mac rewrites the sidecar.
        try SidecarStore.write(EditDocument(pipelineVersion: 1, settings: EditSettings(contrast: 20)),
                               for: raw, expectedHash: nil)
        #expect(throws: SidecarError.changedOnDisk(SidecarStore.sidecarURL(for: raw))) {
            try SidecarStore.write(EditDocument(pipelineVersion: 1), for: raw, expectedHash: hash)
        }
    }

    @Test func presetFieldsWinWhenMerged() {
        let base = EditSettings(exposureEV: 0.5, contrast: 10)
        let preset = EditSettings(contrast: 25, saturation: -10)
        let merged = base.merging(preset)
        #expect(merged.exposureEV == 0.5)
        #expect(merged.contrast == 25)
        #expect(merged.saturation == -10)
    }

    @Test func lookAndRecoveryRoundTrip() throws {
        let settings = EditSettings(exposureEV: -0.5, highlightRecovery: false,
                                    look: LookReference(name: "Film", path: "/Looks/Film"), lookAmount: 0.6)
        try SidecarStore.write(EditDocument(pipelineVersion: 7, settings: settings), for: raw, expectedHash: nil)
        let loaded = try #require(try SidecarStore.read(for: raw))
        #expect(loaded.document.settings == settings)
        let text = try String(contentsOf: SidecarStore.sidecarURL(for: raw), encoding: .utf8)
        #expect(text.contains("\"lookAmount\""))
        #expect(!text.contains("crop"))
    }

    @Test func selectiveColorAndCurveRoundTrip() throws {
        var settings = EditSettings(exposureEV: 0.2)
        settings.colorMixer = ColorMixerSettings(hue: [10, 0, 0, -20, 0, 0, 0, 0],
                                                 saturation: [0, 0, 0, 30, 0, -40, 0, 0],
                                                 luminance: [0, 0, 0, 0, 0, -60, 0, 0])
        settings.toneCurve = ToneCurveSettings(master: [[0, 0], [0.25, 0.2], [1, 1]], blue: [[0, 0.05], [1, 1]])
        try SidecarStore.write(EditDocument(pipelineVersion: 7, settings: settings), for: raw, expectedHash: nil)
        let loaded = try #require(try SidecarStore.read(for: raw))
        #expect(loaded.document.settings == settings)
        let text = try String(contentsOf: SidecarStore.sidecarURL(for: raw), encoding: .utf8)
        #expect(!text.contains("\"red\""))     // a straight channel isn't written

        // Pasting a preset with only a curve keeps the photo's own selective color.
        var preset = EditSettings()
        preset.toneCurve = ToneCurveSettings(master: [[0, 0.1], [1, 0.9]])
        let merged = settings.merging(preset)
        #expect(merged.colorMixer == settings.colorMixer)
        #expect(merged.toneCurve == preset.toneCurve)
    }

    /// A sidecar written before these fields existed still reads.
    @Test func olderSidecarsStillRead() throws {
        try Data("""
            {"format": "cross-process.edit/1", "pipelineVersion": 3, "settings": {"exposureEV": 0.7}}
            """.utf8).write(to: SidecarStore.legacyURL(for: raw))
        let loaded = try #require(try SidecarStore.read(for: raw))
        #expect(loaded.document.settings == EditSettings(exposureEV: 0.7))
        #expect(loaded.document.pipelineVersion == 3)
    }

    @Test func whiteBalancePresetNameRoundTrips() throws {
        let settings = EditSettings(whiteBalance: .custom(temperatureKelvin: 5500, tint: 0), whiteBalancePreset: "Flash")
        try SidecarStore.write(EditDocument(pipelineVersion: 7, settings: settings), for: raw, expectedHash: nil)
        #expect(try SidecarStore.read(for: raw)?.document.settings.whiteBalancePreset == "Flash")
    }
}

@Suite struct NoLookTests {
    @Test func anExplicitNoneIsKeptApartFromNoLook() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let raw = folder.appendingPathComponent("a.NEF")
        try Data().write(to: raw)
        let none = EditSettings(exposureEV: 0.3, look: LookReference.none)
        try SidecarStore.write(EditDocument(pipelineVersion: 7, settings: none), for: raw, expectedHash: nil)
        let loaded = try #require(try SidecarStore.read(for: raw)).document.settings
        #expect(loaded.look?.isNone == true)
        #expect(loaded != EditSettings(exposureEV: 0.3))
        #expect(EditSettings(exposureEV: 0.3).look == nil)
        #expect(LookReference(name: "None", path: "/Looks/None").isNone == false)
    }
}
