import Foundation
import Testing
@testable import Sidecar

/// Presets made in other editors, converted on import.
@Suite struct PresetConversionTests {
    private func folder() throws -> URL {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("cp-convert-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    private func write(_ text: String, _ name: String, in dir: URL) throws -> URL {
        let url = dir.appendingPathComponent(name)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(text.utf8).write(to: url)
        return url
    }

    /// Develop settings in XMP, as a preset file holds them: attributes on
    /// the description, a curve and the name as elements.
    let developXMP = """
        <x:xmpmeta xmlns:x="adobe:ns:meta/">
         <rdf:RDF xmlns:rdf="http://www.w3.org/1999/02/22-rdf-syntax-ns#">
          <rdf:Description rdf:about=""
            xmlns:crs="http://ns.adobe.com/camera-raw-settings/1.0/"
           crs:PresetType="Normal"
           crs:Version="15.0"
           crs:ProcessVersion="11.0"
           crs:Exposure2012="+0.35"
           crs:Contrast2012="+18"
           crs:Highlights2012="-42"
           crs:Shadows2012="+25"
           crs:Whites2012="+5"
           crs:Blacks2012="-12"
           crs:Vibrance="+10"
           crs:Saturation="-8"
           crs:Clarity2012="+15"
           crs:Dehaze="0"
           crs:WhiteBalance="Custom"
           crs:Temperature="5600"
           crs:Tint="+7"
           crs:HueAdjustmentOrange="-5"
           crs:SaturationAdjustmentBlue="-20"
           crs:LuminanceAdjustmentGreen="+12"
           crs:SplitToningShadowHue="210"
           crs:SplitToningShadowSaturation="15"
           crs:SplitToningHighlightHue="45"
           crs:SplitToningHighlightSaturation="20"
           crs:SplitToningBalance="+10"
           crs:GrainAmount="20"
           crs:GrainSize="25"
           crs:PostCropVignetteAmount="-14"
           crs:Sharpness="40"
           crs:SharpenRadius="+1.0"
           crs:CameraProfile="Camera Standard"
           crs:HasSettings="True">
           <crs:Name>
            <rdf:Alt>
             <rdf:li xml:lang="x-default">Soft Matte</rdf:li>
            </rdf:Alt>
           </crs:Name>
           <crs:ToneCurvePV2012>
            <rdf:Seq>
             <rdf:li>0, 20</rdf:li>
             <rdf:li>128, 128</rdf:li>
             <rdf:li>255, 240</rdf:li>
            </rdf:Seq>
           </crs:ToneCurvePV2012>
           <crs:ToneCurvePV2012Red>
            <rdf:Seq>
             <rdf:li>0, 0</rdf:li>
             <rdf:li>255, 255</rdf:li>
            </rdf:Seq>
           </crs:ToneCurvePV2012Red>
          </rdf:Description>
         </rdf:RDF>
        </x:xmpmeta>
        """

    @Test func developSettingsInXMPCarryAcross() throws {
        let dir = try folder()
        defer { try? FileManager.default.removeItem(at: dir) }
        let converted = try PresetConversion.convert(try write(developXMP, "matte.xmp", in: dir))
        let s = converted.preset.settings
        #expect(converted.name == "Soft Matte")
        #expect(s.exposureEV == 0.35 && s.contrast == 18)
        #expect(s.highlights == -42 && s.shadows == 25 && s.whites == 5 && s.blacks == -12)
        #expect(s.vibrance == 10 && s.saturation == -8)
        #expect(s.whiteBalance == .custom(temperatureKelvin: 5600, tint: 7))
        #expect(s.colorMixer?.hue == [0, -5, 0, 0, 0, 0, 0, 0])
        #expect(s.colorMixer?.saturation[5] == -20 && s.colorMixer?.luminance[3] == 12)
        #expect(s.splitToning == SplitToningSettings(highlightHue: 45, highlightSaturation: 20, shadowHue: 210,
                                                     shadowSaturation: 15, balance: 10))
        #expect(s.grainAmount == 20 && s.grainSize == 1600)
        #expect(s.sharpening == SharpeningSettings(amount: 40, radius: 1))
        // The master curve as 0...1; a straight channel is none.
        #expect(s.toneCurve?.master?.first == [0, 20.0 / 255])
        #expect(s.toneCurve?.master?.count == 3)
        #expect(s.toneCurve?.red == nil)
        #expect(converted.preset.groups == [.whiteBalance, .basic, .color, .highlightsShadows, .toneCurve,
                                            .selectiveColor, .splitToning, .sharpening, .grain])
        // Set but with no match: named; at zero (Dehaze) or plain (the profile): not.
        #expect(converted.leftOut == ["Clarity", "Vignette"])
    }

    @Test func theNamespaceIsFoundWhateverItsPrefix() throws {
        let xmp = """
            <x:xmpmeta xmlns:x="adobe:ns:meta/"><rdf:RDF xmlns:rdf="http://www.w3.org/1999/02/22-rdf-syntax-ns#">
            <rdf:Description xmlns:dev="http://ns.example.com/camera-raw-settings/1.0/"
              dev:Exposure2012="-1" dev:ConvertToGrayscale="True" dev:IncrementalTemperature="+12"
              dev:IncrementalTint="-3"/></rdf:RDF></x:xmpmeta>
            """
        let read = try XMPDevelopReader.read(Data(xmp.utf8))
        let converted = try DevelopVocabulary.convert(read.values, name: "Mono", isProfile: false)
        #expect(converted.preset.settings.exposureEV == -1)
        #expect(converted.preset.settings.blackAndWhite == true)
        #expect(converted.preset.settings.whiteBalance == .shift(temperature: 12, tint: -3))
        #expect(converted.preset.groups == [.profile, .whiteBalance, .basic])
    }

    @Test func aLooksPartsAreNotThePresets() throws {
        let xmp = """
            <x:xmpmeta xmlns:x="adobe:ns:meta/"><rdf:RDF xmlns:rdf="http://www.w3.org/1999/02/22-rdf-syntax-ns#">
            <rdf:Description xmlns:crs="http://ns.adobe.com/camera-raw-settings/1.0/" crs:Contrast2012="+10">
             <crs:Look crs:Name="Some Look" crs:Amount="0.5">
              <crs:Parameters crs:Contrast2012="+60" crs:Saturation="+40"/>
             </crs:Look>
            </rdf:Description></rdf:RDF></x:xmpmeta>
            """
        let read = try XMPDevelopReader.read(Data(xmp.utf8))
        let converted = try DevelopVocabulary.convert(read.values, name: "x", isProfile: false)
        #expect(converted.preset.settings.contrast == 10)
        #expect(converted.preset.settings.saturation == nil)
        #expect(converted.leftOut == ["The look or profile it uses"])
    }

    @Test func aProfileMadeOfTablesIsTurnedAwayWithAReason() throws {
        let xmp = """
            <x:xmpmeta xmlns:x="adobe:ns:meta/"><rdf:RDF xmlns:rdf="http://www.w3.org/1999/02/22-rdf-syntax-ns#">
            <rdf:Description xmlns:crs="http://ns.adobe.com/camera-raw-settings/1.0/" crs:PresetType="Look"
              crs:ConvertToGrayscale="False" crs:LookTable="E1095149" crs:Table_E1095149="abc">
             <crs:ToneCurvePV2012><rdf:Seq><rdf:li>0, 0</rdf:li><rdf:li>255, 255</rdf:li></rdf:Seq></crs:ToneCurvePV2012>
            </rdf:Description></rdf:RDF></x:xmpmeta>
            """
        let dir = try folder()
        defer { try? FileManager.default.removeItem(at: dir) }
        #expect(throws: ConversionError.profileTable) { try PresetConversion.convert(try write(xmp, "film.xmp", in: dir)) }
    }

    @Test func anXMPWithNoDevelopSettingsIsNotAPreset() throws {
        let xmp = """
            <x:xmpmeta xmlns:x="adobe:ns:meta/"><rdf:RDF xmlns:rdf="http://www.w3.org/1999/02/22-rdf-syntax-ns#">
            <rdf:Description xmlns:dc="http://purl.org/dc/elements/1.1/" dc:format="image/jpeg"/></rdf:RDF></x:xmpmeta>
            """
        let dir = try folder()
        defer { try? FileManager.default.removeItem(at: dir) }
        #expect(throws: ConversionError.noSettings) { try PresetConversion.convert(try write(xmp, "photo.xmp", in: dir)) }
    }

    @Test func masksAreNamedAsLeftOut() throws {
        let values: [String: DevelopValue] = ["Exposure2012": .text("0.5"), "MaskGroupBasedCorrections": .text("")]
        #expect(try DevelopVocabulary.convert(values, name: "x", isProfile: false).leftOut == ["Masks and local adjustments"])
    }

    @Test func colorGradingStandsInForSplitToning() throws {
        let values: [String: DevelopValue] = [
            "ColorGradeShadowHue": .text("200"), "ColorGradeShadowSat": .text("30"),
            "ColorGradeHighlightHue": .text("40"), "ColorGradeHighlightSat": .text("10"),
            "ColorGradeMidtoneSat": .text("12"),
        ]
        let converted = try DevelopVocabulary.convert(values, name: "x", isProfile: false)
        #expect(converted.preset.settings.splitToning == SplitToningSettings(
            highlightHue: 40, highlightSaturation: 10, shadowHue: 200, shadowSaturation: 30, balance: 0))
        #expect(converted.leftOut == ["Color grading midtones and lightness"])
    }

    // MARK: Lua table

    let template = """
        s = {
        \tid = "8F0E5E2B-0000-4000-8000-000000000000",
        \tinternalName = "Faded Film",
        \ttitle = ZSTR "Faded Film",
        \ttype = "Develop",
        \tvalue = {
        \t\tsettings = {
        \t\t\t-- tone
        \t\t\tExposure2012 = -0.25,
        \t\t\tContrast2012 = -20,
        \t\t\tConvertToGrayscale = false,
        \t\t\tLensProfileEnable = 1,
        \t\t\tParametricShadows = 0,
        \t\t\tTexture = -10,
        \t\t\tToneCurvePV2012 = {
        \t\t\t\t0,
        \t\t\t\t30,
        \t\t\t\t255,
        \t\t\t\t235,
        \t\t\t},
        \t\t\tWhiteBalance = "As Shot",
        \t\t},
        \t\tuuid = "8F0E5E2B-0000-4000-8000-000000000001",
        \t},
        \tversion = 0,
        }
        """

    @Test func aLuaTemplateCarriesAcross() throws {
        let dir = try folder()
        defer { try? FileManager.default.removeItem(at: dir) }
        let converted = try PresetConversion.convert(try write(template, "faded.lrtemplate", in: dir))
        let s = converted.preset.settings
        #expect(converted.name == "Faded Film")
        #expect(s.exposureEV == -0.25 && s.contrast == -20)
        #expect(s.blackAndWhite == nil)
        #expect(s.whiteBalance == .asShot)
        #expect(s.lensCorrection == LensCorrectionSettings(profile: true, vignette: true, vignetteAmount: 100))
        #expect(s.toneCurve?.master == [[0, 30.0 / 255], [1, 235.0 / 255]])
        #expect(converted.preset.groups == [.whiteBalance, .basic, .toneCurve, .lensCorrections])
        #expect(converted.leftOut == ["Texture"])
    }

    @Test func aTemplateWithoutSettingsIsNotAPreset() {
        #expect(throws: ConversionError.noSettings) {
            try LuaTemplateReader.read(#"s = { title = "Metadata", value = { caption = "x" } }"#)
        }
    }

    // MARK: Style sheet

    let styleSheet = """
        <?xml version="1.0"?>
        <SL Engine="1300">
         <E K="Name" V="Warm Punch" />
         <E K="Exposure" V="0.3" />
         <E K="Contrast" V="12" />
         <E K="Saturation" V="15" />
         <E K="HighlightRecovery" V="40" />
         <E K="ShadowRecovery" V="20" />
         <E K="GradationCurve" V="0,0.05;0.5,0.55;1,1" />
         <E K="ColorBalance" V="1;1;1" />
         <E K="ClarityAmount" V="10" />
         <E K="FilmGrainAmount" V="30" />
         <E K="FilmGrainGranularity" V="50" />
        </SL>
        """

    @Test func aStyleSheetIsBroughtToThisAppsScales() throws {
        let dir = try folder()
        defer { try? FileManager.default.removeItem(at: dir) }
        let converted = try PresetConversion.convert(try write(styleSheet, "warm.costyle", in: dir))
        let s = converted.preset.settings
        #expect(converted.name == "Warm Punch")
        #expect(s.exposureEV == 0.3 && s.contrast == 24 && s.saturation == 15)
        #expect(s.highlights == -40 && s.shadows == 20)
        #expect(s.toneCurve?.master == [[0, 0.05], [0.5, 0.55], [1, 1]])
        #expect(s.grainAmount == 30 && s.grainSize == 400)
        // A colour balance left neutral isn't named; clarity is.
        #expect(converted.leftOut == ["Clarity and structure"])
    }

    // MARK: Importing

    @Test func importingAFolderMakesASectionAndSaysWhatWasLeftOut() throws {
        let dir = try folder(), from = try folder()
        defer { try? FileManager.default.removeItem(at: dir); try? FileManager.default.removeItem(at: from) }
        let pack = from.appendingPathComponent("Film Pack", isDirectory: true)
        _ = try write(developXMP, "Film Pack/Matte.xmp", in: from)
        _ = try write(template, "Film Pack/Colour/Faded.lrtemplate", in: from)
        _ = try write("not a preset", "Film Pack/readme.txt", in: from)
        let lone = try write(styleSheet, "warm.costyle", in: from)
        let library = PresetLibrary(folder: dir)
        let result = library.importPresets([pack, lone])
        #expect(result.failed.isEmpty)
        let entries = library.entries()
        // Alone, a preset takes the name inside it; in a pack, its file's.
        #expect(entries.map(\.name) == ["Warm Punch", "Matte", "Faded"])
        #expect(entries.map(\.section) == [nil, "Film Pack", "Film Pack / Colour"])
        #expect(result.leftOut.map(\.name) == ["Faded", "Matte", "Warm Punch"])
        // Saved as this app's own presets, read back as any other.
        let back = try Preset.read(entries[1].url)
        #expect(back.settings.highlights == -42)
        #expect(back.groups.contains(.toneCurve))
    }

    @Test func aProfileInAPackIsListedAsNotImported() throws {
        let dir = try folder(), from = try folder()
        defer { try? FileManager.default.removeItem(at: dir); try? FileManager.default.removeItem(at: from) }
        let profile = """
            <x:xmpmeta xmlns:x="adobe:ns:meta/"><rdf:RDF xmlns:rdf="http://www.w3.org/1999/02/22-rdf-syntax-ns#">
            <rdf:Description xmlns:crs="http://ns.adobe.com/camera-raw-settings/1.0/" crs:PresetType="Look"
              crs:RGBTable="0ACE"/></rdf:RDF></x:xmpmeta>
            """
        let url = try write(profile, "Film.xmp", in: from)
        let result = PresetLibrary(folder: dir).importPresets([url])
        #expect(result.added.isEmpty)
        #expect(result.failed.first?.reason == ConversionError.profileTable.errorDescription)
    }
}

@Suite struct PresetImportSetAsideTests {
    @Test func filesPickedOutAreLeftForTheCaller() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("cp-aside-\(UUID().uuidString)")
        let from = dir.appendingPathComponent("in"), library = PresetLibrary(folder: dir.appendingPathComponent("lib"))
        defer { try? FileManager.default.removeItem(at: dir) }
        try FileManager.default.createDirectory(at: from, withIntermediateDirectories: true)
        let profile = from.appendingPathComponent("Film.xmp")
        try Data("<x/>".utf8).write(to: profile)
        let preset = from.appendingPathComponent("Warm.json")
        try Preset(groups: [.color], settings: EditSettings(saturation: 5)).data().write(to: preset)
        let result = library.importPresets([from], setAside: { $0.lastPathComponent == "Film.xmp" })
        #expect(result.setAside.map(\.lastPathComponent) == [profile.lastPathComponent])
        #expect(result.failed.isEmpty)
        #expect(library.entries().map(\.name) == ["Warm"])
    }
}
