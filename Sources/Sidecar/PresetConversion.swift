import Foundation

/// Presets made in other editors, turned into this app's: the settings
/// that have a match here come across, and the rest are named so the
/// person importing knows what was left out. Three kinds of file:
///
/// - `.xmp`: develop settings in XMP, the common exchange format. A photo's
///   sidecar written by another editor reads the same way.
/// - `.lrtemplate`: the same settings as a Lua table, an older format.
/// - `.costyle`: a style sheet, `<E K="…" V="…"/>` entries.
///
/// The first two share one vocabulary of setting names, mapped by
/// `DevelopVocabulary`; the style sheet has its own, mapped by `StyleSheet`.
public enum PresetConversion {
    public static let fileExtensions: Set<String> = ["xmp", "lrtemplate", "costyle"]

    public static func canConvert(_ url: URL) -> Bool { fileExtensions.contains(url.pathExtension.lowercased()) }

    public static func convert(_ url: URL) throws -> ConvertedPreset {
        let data = try Data(contentsOf: url)
        let fileName = url.deletingPathExtension().lastPathComponent
        switch url.pathExtension.lowercased() {
        case "xmp":
            let read = try XMPDevelopReader.read(data)
            return try DevelopVocabulary.convert(read.values, name: read.name ?? fileName, isProfile: read.isProfile)
        case "lrtemplate":
            guard let text = String(data: data, encoding: .utf8) ?? String(data: data, encoding: .isoLatin1) else {
                throw ConversionError.unreadable
            }
            let read = try LuaTemplateReader.read(text)
            return try DevelopVocabulary.convert(read.values, name: read.name ?? fileName, isProfile: false)
        case "costyle":
            let values = try StyleSheet.read(data)
            return try StyleSheet.convert(values, name: fileName)
        default:
            throw ConversionError.unknownKind
        }
    }
}

/// A preset from another editor, ready to save.
public struct ConvertedPreset: Sendable {
    /// As the file names it, or the file's own name.
    public var name: String
    public var preset: Preset
    /// What the file sets that has no match here, as the Edit panel would
    /// name it ("Clarity", "Vignette"), each once.
    public var leftOut: [String]
}

public enum ConversionError: Error, LocalizedError, Equatable {
    case unreadable
    case unknownKind
    case noSettings
    /// A profile: its colour comes from a table, not from settings.
    case profileTable

    public var errorDescription: String? {
        switch self {
        case .unreadable: "It couldn't be read."
        case .unknownKind: "It isn't a kind of preset Cross Process knows."
        case .noSettings: "It has no settings Cross Process can use."
        case .profileTable: "It's a profile, whose colour comes from a table: add it as a look with Add Looks\u{2026}"
        }
    }
}

/// A setting's value as a file holds it.
public enum DevelopValue: Sendable, Equatable {
    case number(Double)
    case text(String)
    case list([String])

    var number: Double? {
        switch self {
        case .number(let v): v
        case .text(let s): Double(s.trimmingCharacters(in: .whitespaces).replacingOccurrences(of: "+", with: ""))
        case .list: nil
        }
    }

    var text: String? {
        switch self {
        case .number(let v): v == v.rounded() ? String(Int(v)) : String(v)
        case .text(let s): s
        case .list: nil
        }
    }

    var bool: Bool? {
        switch self {
        case .number(let v): v != 0
        case .text(let s): ["true", "1", "yes"].contains(s.lowercased()) ? true
            : ["false", "0", "no"].contains(s.lowercased()) ? false : nil
        case .list: nil
        }
    }

    /// A curve's points, [x, y] pairs 0...255 in the file, as 0...1.
    var curvePoints: [[Double]]? {
        let numbers: [Double]
        switch self {
        case .list(let items):
            // "x, y" per item, or one number per item in pairs.
            let parts = items.flatMap { $0.split(whereSeparator: { $0 == "," || $0 == " " }) }
            numbers = parts.compactMap { Double($0) }
        case .text(let s):
            numbers = s.split(whereSeparator: { $0 == "," || $0 == " " || $0 == ";" }).compactMap { Double($0) }
        case .number: return nil
        }
        guard numbers.count >= 4, numbers.count % 2 == 0 else { return nil }
        return stride(from: 0, to: numbers.count, by: 2).map { [numbers[$0] / 255, numbers[$0 + 1] / 255] }
    }
}

// MARK: - The shared vocabulary

/// Setting names shared by the XMP and Lua-table formats, mapped onto this
/// app's settings. The numbers mostly carry over as they are: this app's
/// sliders were made with the same ranges.
enum DevelopVocabulary {
    static let bands = ["Red", "Orange", "Yellow", "Green", "Aqua", "Blue", "Purple", "Magenta"]

    /// Settings with no match here, by what they're called in the Edit
    /// panels of editors that have them: left out when not at their default.
    static let unmatched: [(keys: [String], name: String)] = matchedNot + [(bands.map { "GrayMixer\($0)" }, "Black and white mix")]

    private static let matchedNot: [(keys: [String], name: String)] = [
        (["Clarity2012", "Clarity"], "Clarity"),
        (["Texture"], "Texture"),
        (["Dehaze"], "Dehaze"),
        (["ParametricShadows", "ParametricDarks", "ParametricLights", "ParametricHighlights"], "Tone curve regions"),
        (["PostCropVignetteAmount"], "Vignette"),
        (["ColorGradeMidtoneSat", "ColorGradeGlobalSat", "ColorGradeMidtoneLum", "ColorGradeGlobalLum",
          "ColorGradeShadowLum", "ColorGradeHighlightLum"], "Color grading midtones and lightness"),
        (["SharpenDetail", "SharpenEdgeMasking"], "Sharpening detail and masking"),
        (["LuminanceNoiseReductionDetail", "LuminanceNoiseReductionContrast", "ColorNoiseReductionDetail",
          "ColorNoiseReductionSmoothness"], "Noise reduction detail"),
        (["GrainFrequency"], "Grain roughness"),
        (["RedHue", "RedSaturation", "GreenHue", "GreenSaturation", "BlueHue", "BlueSaturation", "ShadowTint"],
         "Camera calibration"),
        (["DefringePurpleAmount", "DefringeGreenAmount"], "Defringe"),
        (["PerspectiveVertical", "PerspectiveHorizontal", "PerspectiveRotate", "PerspectiveScale"], "Transform"),
        (["LensManualDistortionAmount", "VignetteAmount"], "Manual lens corrections"),
    ]

    static func convert(_ values: [String: DevelopValue], name: String, isProfile: Bool) throws -> ConvertedPreset {
        var s = EditSettings()
        var groups = Set<PresetGroup>()
        var leftOut: [String] = []
        func number(_ keys: String...) -> Double? {
            for key in keys { if let v = values[key]?.number { return v } }
            return nil
        }
        func clamp(_ v: Double, _ range: ClosedRange<Double>) -> Double { min(max(v, range.lowerBound), range.upperBound) }

        // Basic
        if let v = number("Exposure2012", "Exposure") { s.exposureEV = clamp(v, -5...5); groups.insert(.basic) }
        if let v = number("Contrast2012") { s.contrast = clamp(v, -100...100); groups.insert(.basic) }
        // Highlights & Shadows
        for (key, path) in [("Highlights2012", \EditSettings.highlights), ("Shadows2012", \EditSettings.shadows),
                            ("Whites2012", \EditSettings.whites), ("Blacks2012", \EditSettings.blacks)] {
            if let v = number(key) { s[keyPath: path] = clamp(v, -100...100); groups.insert(.highlightsShadows) }
        }
        // Color
        if let v = number("Vibrance") { s.vibrance = clamp(v, -100...100); groups.insert(.color) }
        if let v = number("Saturation") { s.saturation = clamp(v, -100...100); groups.insert(.color) }

        // White balance: a temperature in kelvins for a raw, a shift for a
        // finished image; "As Shot" as it says. Auto has no match.
        let mode = values["WhiteBalance"]?.text?.lowercased()
        if let t = number("Temperature"), let tint = number("Tint"), mode != "as shot", mode != "auto" {
            s.whiteBalance = .custom(temperatureKelvin: clamp(t, 2000...50000), tint: clamp(tint, -150...150))
            s.whiteBalancePreset = "Custom"
            groups.insert(.whiteBalance)
        } else if let t = number("IncrementalTemperature"), let tint = number("IncrementalTint") {
            s.whiteBalance = .shift(temperature: clamp(t, -100...100), tint: clamp(tint, -100...100))
            groups.insert(.whiteBalance)
        } else if mode == "as shot" {
            s.whiteBalance = .asShot
            s.whiteBalancePreset = "As shot"
            groups.insert(.whiteBalance)
        } else if mode == "auto" {
            leftOut.append("Auto white balance")
        }

        // Selective color: eight bands in the same order as here.
        let hsl = ["Hue", "Saturation", "Luminance"].map { kind in
            bands.map { number("\(kind)Adjustment\($0)") }
        }
        if hsl.joined().contains(where: { $0 != nil }) {
            let arrays = hsl.map { $0.map { clamp($0 ?? 0, -100...100) } }
            if arrays.joined().contains(where: { $0 != 0 }) {
                s.colorMixer = ColorMixerSettings(hue: arrays[0], saturation: arrays[1], luminance: arrays[2])
            }
            groups.insert(.selectiveColor)
        }

        // Black and white, in the Profile section here.
        if values["ConvertToGrayscale"]?.bool == true {
            s.blackAndWhite = true
            groups.insert(.profile)
        }

        // Split toning; the newer colour grading's shadows and highlights
        // are the same thing, used when split toning isn't there.
        let split = (number("SplitToningShadowHue"), number("SplitToningShadowSaturation"),
                     number("SplitToningHighlightHue"), number("SplitToningHighlightSaturation"),
                     number("SplitToningBalance"))
        let grade = (number("ColorGradeShadowHue"), number("ColorGradeShadowSat"),
                     number("ColorGradeHighlightHue"), number("ColorGradeHighlightSat"))
        let shadowSat = split.1 ?? grade.1, highlightSat = split.3 ?? grade.3
        if shadowSat != nil || highlightSat != nil {
            if (shadowSat ?? 0) > 0 || (highlightSat ?? 0) > 0 {
                s.splitToning = SplitToningSettings(
                    highlightHue: clamp(split.2 ?? grade.2 ?? 0, 0...360), highlightSaturation: clamp(highlightSat ?? 0, 0...100),
                    shadowHue: clamp(split.0 ?? grade.0 ?? 0, 0...360), shadowSaturation: clamp(shadowSat ?? 0, 0...100),
                    balance: clamp(split.4 ?? number("ColorGradeBalance") ?? 0, -100...100))
            }
            groups.insert(.splitToning)
        }

        // Sharpening and noise reduction.
        if let amount = number("Sharpness") {
            s.sharpening = amount > 0
                ? SharpeningSettings(amount: clamp(amount, 0...150), radius: clamp(number("SharpenRadius") ?? 1, 0.5...3))
                : nil
            groups.insert(.sharpening)
        }
        let luminanceNR = number("LuminanceSmoothing"), colorNR = number("ColorNoiseReduction")
        if luminanceNR != nil || colorNR != nil {
            s.noiseReduction = NoiseReductionSettings(luminance: clamp(luminanceNR ?? 0, 0...100),
                                                      color: clamp(colorNR ?? 25, 0...100))
            groups.insert(.noiseReduction)
        }

        // Lens corrections: the lens profile's distortion and vignetting.
        if let on = values["LensProfileEnable"]?.bool {
            s.lensCorrection = on
                ? LensCorrectionSettings(profile: true, vignette: true,
                                         vignetteAmount: clamp(number("LensProfileVignettingScale") ?? 100, 0...100))
                : nil
            groups.insert(.lensCorrections)
        }

        // Grain: amount as it is; size 0...100 (25 standard) as a film
        // speed, the standard size as this app's standard 1600.
        if let amount = number("GrainAmount") {
            if amount > 0 {
                s.grainAmount = clamp(amount, 0...100)
                let size = number("GrainSize") ?? 25
                s.grainSize = clamp(1600 * exp2((size - 25) / 25), 20...6400).rounded()
            }
            groups.insert(.grain)
        }

        // Tone curve: points 0...255; one that's straight is none.
        func curve(_ key: String) -> [[Double]]? {
            guard let points = values[key]?.curvePoints else { return nil }
            let straight = points.allSatisfy { abs($0[0] - $0[1]) < 0.5 / 255 }
            return straight ? nil : points
        }
        let curves = ["", "Red", "Green", "Blue"].map { curve("ToneCurvePV2012" + $0) }
        if ["", "Red", "Green", "Blue"].contains(where: { values["ToneCurvePV2012" + $0] != nil }) {
            if curves.contains(where: { $0 != nil }) {
                s.toneCurve = ToneCurveSettings(master: curves[0], red: curves[1], green: curves[2], blue: curves[3])
            }
            groups.insert(.toneCurve)
        }

        // What has no match, where it's set to something.
        for item in unmatched where item.keys.contains(where: { (values[$0]?.number ?? 0) != 0 }) {
            if !leftOut.contains(item.name) { leftOut.append(item.name) }
        }
        let profileName = values["CameraProfile"]?.text ?? ""
        let hasTable = values["LookTable"] != nil || values["RGBTable"] != nil || values["Look"] != nil
        if hasTable { leftOut.append("The look or profile it uses") }
        else if !Self.isPlainProfile(profileName) {
            leftOut.append("The camera profile \u{201C}\(profileName)\u{201D}")
        }
        if values.keys.contains(where: { $0.hasPrefix("MaskGroup") || $0.hasPrefix("GradientBasedCorrections")
            || $0.hasPrefix("CircularGradientBasedCorrections") || $0.hasPrefix("PaintBasedCorrections") }) {
            leftOut.append("Masks and local adjustments")
        }

        // A profile's colour is its tables; the settings beside them (a
        // straight curve) would make a preset that changes nothing.
        if isProfile, hasTable { throw ConversionError.profileTable }
        if groups.isEmpty { throw hasTable ? ConversionError.profileTable : ConversionError.noSettings }
        return ConvertedPreset(name: name, preset: Preset(groups: Array(groups), settings: s), leftOut: leftOut)
    }

    /// A profile that is an editor's or the camera's plain rendering
    /// ("… Standard", "… Color", "Camera …"), which this app's own
    /// rendering stands in for.
    static func isPlainProfile(_ name: String) -> Bool {
        let n = name.lowercased().trimmingCharacters(in: .whitespaces)
        return n.isEmpty || n == "embedded" || n.hasPrefix("camera ") || n.hasSuffix("standard") || n.hasSuffix("color")
    }
}

// MARK: - XMP

/// Reads develop settings from XMP: attributes and elements in the
/// camera-raw-settings namespace, whatever prefix the file gives it.
final class XMPDevelopReader: NSObject, XMLParserDelegate {
    struct Result {
        var values: [String: DevelopValue]
        var name: String?
        var isProfile: Bool
    }

    static let namespaceSuffix = "/camera-raw-settings/1.0/"

    private var prefixes: [String: String] = [:]
    private var values: [String: DevelopValue] = [:]
    private var name: String?
    /// The setting an element holds, while inside it.
    private var element: String?
    private var depth = 0
    private var items: [String] = []
    private var text = ""
    private var inItem = false

    static func read(_ data: Data) throws -> Result {
        let reader = XMPDevelopReader()
        let parser = XMLParser(data: data)
        parser.shouldProcessNamespaces = false
        parser.shouldReportNamespacePrefixes = true
        parser.delegate = reader
        guard parser.parse() || !reader.values.isEmpty else { throw ConversionError.unreadable }
        let type = reader.values["PresetType"]?.text?.lowercased()
        return Result(values: reader.values, name: reader.name, isProfile: type == "look")
    }

    func parser(_ parser: XMLParser, didStartMappingPrefix prefix: String, toURI namespaceURI: String) {
        prefixes[prefix] = namespaceURI
    }

    /// The setting's name, for a name in the namespace.
    private func settingName(_ qualified: String) -> String? {
        let parts = qualified.split(separator: ":", maxSplits: 1)
        guard parts.count == 2, let uri = prefixes[String(parts[0])], uri.hasSuffix(Self.namespaceSuffix) else { return nil }
        return String(parts[1])
    }

    func parser(_ parser: XMLParser, didStartElement elementName: String, namespaceURI: String?,
                qualifiedName qName: String?, attributes: [String: String] = [:]) {
        // Inside a setting (a look, a mask), its parts' own settings are
        // not the preset's.
        if element != nil {
            depth += 1
            if elementName.hasSuffix(":li") { inItem = true; text = "" }
            return
        }
        for (key, value) in attributes {
            if let setting = settingName(key) { values[setting] = .text(value) }
        }
        if let setting = settingName(elementName) {
            element = setting
            depth = 0
            items = []
            text = ""
        }
    }

    func parser(_ parser: XMLParser, foundCharacters string: String) {
        if element != nil { text += string }
    }

    func parser(_ parser: XMLParser, didEndElement elementName: String, namespaceURI: String?, qualifiedName qName: String?) {
        guard let setting = element else { return }
        if depth > 0 {
            if elementName.hasSuffix(":li"), inItem {
                items.append(text.trimmingCharacters(in: .whitespacesAndNewlines))
                inItem = false
                text = ""
            }
            depth -= 1
            return
        }
        let plain = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if setting == "Name" || setting == "PresetName" {
            // A language alternative: the first (default) one.
            if let first = items.first, !first.isEmpty { name = first } else if !plain.isEmpty { name = plain }
        } else if !items.isEmpty {
            values[setting] = .list(items)
        } else if !plain.isEmpty {
            values[setting] = .text(plain)
        } else if values[setting] == nil {
            // An element with children but no items (a group of masks): noted as present.
            values[setting] = .text("")
        }
        element = nil
    }
}

// MARK: - Lua table

/// Reads the settings table of a preset written as a Lua table:
/// `s = { title = "…", value = { settings = { Exposure2012 = 0.5, … } } }`.
enum LuaTemplateReader {
    indirect enum Value {
        case number(Double), string(String), bool(Bool), table([String: Value], [Value])
    }

    static func read(_ text: String) throws -> (values: [String: DevelopValue], name: String?) {
        var parser = Parser(Array(text.unicodeScalars))
        guard let root = parser.parseFile(), case .table(let top, _) = root else { throw ConversionError.unreadable }
        guard case .table(let value, _)? = top["value"], case .table(let settings, _)? = value["settings"] else {
            throw ConversionError.noSettings
        }
        var values: [String: DevelopValue] = [:]
        for (key, v) in settings {
            switch v {
            case .number(let n): values[key] = .number(n)
            case .string(let s): values[key] = .text(s)
            case .bool(let b): values[key] = .text(b ? "true" : "false")
            case .table(_, let list):
                let numbers = list.compactMap { item -> String? in
                    if case .number(let n) = item { return String(n) }
                    return nil
                }
                // A curve: x, y, x, y … as one list.
                values[key] = numbers.isEmpty ? .text("") : .list([numbers.joined(separator: ",")])
            }
        }
        var name: String?
        if case .string(let title)? = top["title"] { name = title }
        else if case .string(let other)? = top["internalName"] { name = other }
        return (values, name)
    }

    struct Parser {
        let s: [Unicode.Scalar]
        var i = 0
        init(_ s: [Unicode.Scalar]) { self.s = s }

        mutating func skip() {
            while i < s.count {
                if s[i].properties.isWhitespace { i += 1; continue }
                if s[i] == "-", i + 1 < s.count, s[i + 1] == "-" {
                    // A comment: to the end of the line (or a [[ ]] block).
                    i += 2
                    if i + 1 < s.count, s[i] == "[", s[i + 1] == "[" {
                        while i + 1 < s.count, !(s[i] == "]" && s[i + 1] == "]") { i += 1 }
                        i += 2
                    } else {
                        while i < s.count, s[i] != "\n" { i += 1 }
                    }
                    continue
                }
                break
            }
        }

        /// The file's first table: after `name =`, or `return`.
        mutating func parseFile() -> Value? {
            while i < s.count {
                skip()
                if i < s.count, s[i] == "{" { return parseValue() }
                i += 1
            }
            return nil
        }

        mutating func parseValue() -> Value? {
            skip()
            guard i < s.count else { return nil }
            let c = s[i]
            if c == "{" { return parseTable() }
            if c == "\"" || c == "'" { return parseString().map { .string($0) } }
            if c == "[", i + 1 < s.count, s[i + 1] == "[" {
                i += 2
                var out = ""
                while i + 1 < s.count, !(s[i] == "]" && s[i + 1] == "]") { out.unicodeScalars.append(s[i]); i += 1 }
                i += 2
                return .string(out)
            }
            let word = parseWord()
            // A localisable string: ZSTR "…".
            if word == "ZSTR" { return parseValue() }
            if word == "true" { return .bool(true) }
            if word == "false" { return .bool(false) }
            if word == "nil" { return nil }
            if let n = Double(word) { return .number(n) }
            return .string(word)
        }

        mutating func parseWord() -> String {
            var out = ""
            while i < s.count, s[i].properties.isAlphabetic || ("0"..."9").contains(s[i])
                    || ["_", ".", "-", "+"].contains(s[i]) {
                out.unicodeScalars.append(s[i]); i += 1
            }
            if out.isEmpty { i += 1 }
            return out
        }

        mutating func parseString() -> String? {
            let quote = s[i]
            i += 1
            var out = ""
            while i < s.count, s[i] != quote {
                if s[i] == "\\", i + 1 < s.count {
                    i += 1
                    switch s[i] {
                    case "n": out += "\n"
                    case "t": out += "\t"
                    default: out.unicodeScalars.append(s[i])
                    }
                } else {
                    out.unicodeScalars.append(s[i])
                }
                i += 1
            }
            i += 1
            return out
        }

        mutating func parseTable() -> Value {
            i += 1
            var keyed: [String: Value] = [:], list: [Value] = []
            while true {
                skip()
                guard i < s.count else { break }
                if s[i] == "}" { i += 1; break }
                if s[i] == "," || s[i] == ";" { i += 1; continue }
                let start = i
                var key: String?
                if s[i] == "[" {
                    i += 1
                    skip()
                    if let k = parseValue() {
                        switch k {
                        case .string(let str): key = str
                        case .number(let n): key = String(n)
                        default: break
                        }
                    }
                    skip()
                    if i < s.count, s[i] == "]" { i += 1 }
                } else if s[i].properties.isAlphabetic || s[i] == "_" {
                    let word = parseWord()
                    skip()
                    if i < s.count, s[i] == "=", !(i + 1 < s.count && s[i + 1] == "=") { key = word } else { i = start }
                }
                skip()
                if key != nil {
                    guard i < s.count, s[i] == "=" else { continue }
                    i += 1
                }
                let value = parseValue()
                if let key { if let value { keyed[key] = value } } else if let value { list.append(value) }
                if i == start { i += 1 }
            }
            return .table(keyed, list)
        }
    }
}

// MARK: - Style sheet

/// Style sheets: `<E K="Exposure" V="0.5"/>` entries. Their sliders run
/// on other scales, so values are brought to this app's; settings whose
/// meaning isn't certain are left out and named.
enum StyleSheet {
    static func read(_ data: Data) throws -> [String: String] {
        final class Reader: NSObject, XMLParserDelegate {
            var values: [String: String] = [:]
            func parser(_ parser: XMLParser, didStartElement elementName: String, namespaceURI: String?,
                        qualifiedName qName: String?, attributes: [String: String] = [:]) {
                if elementName == "E", let key = attributes["K"], let value = attributes["V"] { values[key] = value }
            }
        }
        let reader = Reader()
        let parser = XMLParser(data: data)
        parser.delegate = reader
        guard parser.parse() || !reader.values.isEmpty else { throw ConversionError.unreadable }
        return reader.values
    }

    /// Keys with no match here, by what the setting is.
    static let unmatched: [(keys: [String], name: String)] = [
        (["Brightness"], "Brightness"),
        (["ClarityAmount", "Clarity", "ClarityStructure", "Structure"], "Clarity and structure"),
        (["ColorBalance", "ColorBalanceShadow", "ColorBalanceMidtone", "ColorBalanceHighlight"], "Color balance"),
        (["ColorCorrections"], "Color editor"),
        (["Levels", "LevelsRed", "LevelsGreen", "LevelsBlue", "LevelsMinInput", "LevelsMaxInput"], "Levels"),
        (["GradationCurveY", "GradationCurveLuma"], "Luma curve"),
        (["VignettingAmount", "Vignetting"], "Vignette"),
    ]

    static func convert(_ values: [String: String], name: String) throws -> ConvertedPreset {
        var s = EditSettings()
        var groups = Set<PresetGroup>()
        var leftOut: [String] = []
        func number(_ key: String) -> Double? { values[key].flatMap { Double($0.trimmingCharacters(in: .whitespaces)) } }
        func clamp(_ v: Double, _ range: ClosedRange<Double>) -> Double { min(max(v, range.lowerBound), range.upperBound) }

        if let v = number("Exposure") { s.exposureEV = clamp(v, -5...5); groups.insert(.basic) }
        // Contrast runs -50...50 there; saturation and vibrance -100...100.
        if let v = number("Contrast") { s.contrast = clamp(v * 2, -100...100); groups.insert(.basic) }
        if let v = number("Saturation") { s.saturation = clamp(v, -100...100); groups.insert(.color) }
        if let v = number("Vibrance") ?? number("Vibrancy") { s.vibrance = clamp(v, -100...100); groups.insert(.color) }
        // Highlight recovery brings highlights down, shadow recovery lifts
        // shadows: 0...100 each.
        if let v = number("HighlightRecoveryEx") ?? number("HighlightRecovery") { s.highlights = clamp(-v, -100...100); groups.insert(.highlightsShadows) }
        if let v = number("ShadowRecovery") { s.shadows = clamp(v, -100...100); groups.insert(.highlightsShadows) }
        // White recovery brings whites down, black recovery lifts blacks.
        if let v = number("WhiteRecovery") { s.whites = clamp(-v, -100...100); groups.insert(.highlightsShadows) }
        if let v = number("BlackRecovery") { s.blacks = clamp(v, -100...100); groups.insert(.highlightsShadows) }

        // Curves: "x,y;x,y…" in 0...1.
        func curve(_ key: String) -> [[Double]]? {
            guard let text = values[key] else { return nil }
            let points = text.split(separator: ";").compactMap { pair -> [Double]? in
                let xy = pair.split(separator: ",").compactMap { Double($0.trimmingCharacters(in: .whitespaces)) }
                return xy.count == 2 ? [clamp(xy[0], 0...1), clamp(xy[1], 0...1)] : nil
            }
            guard points.count >= 2 else { return nil }
            return points.allSatisfy({ abs($0[0] - $0[1]) < 0.002 }) ? nil : points
        }
        let curves = ["GradationCurve", "GradationCurveRed", "GradationCurveGreen", "GradationCurveBlue"].map(curve)
        if curves.contains(where: { $0 != nil }) {
            s.toneCurve = ToneCurveSettings(master: curves[0], red: curves[1], green: curves[2], blue: curves[3])
            groups.insert(.toneCurve)
        }

        // Film grain: amount 0...100; granularity 0...100 as a film speed.
        if let amount = number("FilmGrainAmount"), amount > 0 {
            s.grainAmount = clamp(amount, 0...100)
            let granularity = number("FilmGrainGranularity") ?? 50
            s.grainSize = clamp(400 * exp2((granularity - 50) / 20), 20...6400).rounded()
            groups.insert(.grain)
        }
        // Sharpening: amount 0...1000 there, 0...150 here.
        if let amount = number("UsmAmount") {
            s.sharpening = amount > 0
                ? SharpeningSettings(amount: clamp(amount * 150 / 1000, 0...150), radius: clamp(number("UsmRadius") ?? 1, 0.5...3))
                : nil
            groups.insert(.sharpening)
        }
        let luminanceNR = number("NoiseReductionLuminance"), colorNR = number("NoiseReductionColor")
        if luminanceNR != nil || colorNR != nil {
            s.noiseReduction = NoiseReductionSettings(luminance: clamp(luminanceNR ?? 0, 0...100),
                                                      color: clamp(colorNR ?? 25, 0...100))
            groups.insert(.noiseReduction)
        }
        if let bw = values["BwEnabled"], bw == "1" || bw.lowercased() == "true" {
            s.blackAndWhite = true
            groups.insert(.profile)
        }

        for item in unmatched where item.keys.contains(where: { key in
            guard let v = values[key] else { return false }
            if let n = Double(v) { return n != 0 }
            return !v.isEmpty && v != "1;1;1" && v != "0;0;0"
        }) {
            leftOut.append(item.name)
        }
        guard !groups.isEmpty else { throw ConversionError.noSettings }
        return ConvertedPreset(name: values["Name"].flatMap { $0.isEmpty ? nil : $0 } ?? name,
                               preset: Preset(groups: Array(groups), settings: s), leftOut: leftOut)
    }
}
