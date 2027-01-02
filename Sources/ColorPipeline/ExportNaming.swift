import Foundation

/// How exported files are named: text with short codes, as import's file
/// names are.
///
///     {filename}              the photo's own name, without its extension
///     {YYYY} {YY} {MM} {DD}   the day it was taken
///     {hh} {mm} {ss}          the time it was taken
///     {exportdate}            the day of the export, as 20270102
///     {n}                     a number counting through the export: 001, 002 …
///
/// Anything else is kept as typed. Text before or after `{filename}` that
/// the photo's name already has is not added again, as on import: a photo
/// imported as "20250704-DSC_1902" stays so under "{YYYY}{MM}{DD}-{filename}".
public struct ExportNaming: Codable, Sendable, Equatable {
    public static let defaultTemplate = "{filename}"

    public var template = ExportNaming.defaultTemplate
    /// Where `{n}` starts counting.
    public var numberStart = 1

    public init(template: String = ExportNaming.defaultTemplate, numberStart: Int = 1) {
        self.template = template
        self.numberStart = numberStart
    }

    /// The short codes, with what each stands for, for an Insert menu.
    public static let codes: [(code: String, title: String)] = [
        ("{filename}", "Original name"),
        ("{YYYY}", "Year taken"),
        ("{YY}", "Year taken, two digits"),
        ("{MM}", "Month taken"),
        ("{DD}", "Day taken"),
        ("{hh}", "Hour taken"),
        ("{mm}", "Minute taken"),
        ("{ss}", "Second taken"),
        ("{exportdate}", "Export date"),
        ("{n}", "Number, in export order"),
    ]

    static let takenCodes = ["{YYYY}", "{YY}", "{MM}", "{DD}", "{hh}", "{mm}", "{ss}"]

    /// Each file is named after its photo, as with no template.
    public var isPlain: Bool {
        let t = template.trimmingCharacters(in: .whitespaces)
        return t.isEmpty || t == Self.defaultTemplate
    }

    /// The template needs when each photo was taken.
    public var usesCaptureDate: Bool { Self.takenCodes.contains { template.contains($0) } }
    public var usesNumber: Bool { template.contains("{n}") }

    /// The name, without extension, for the photo whose name is `stem`,
    /// `index` (from 0) of `count` in the export. `captured` missing, the
    /// export's own time stands in. Never empty: with nothing left, it's
    /// the photo's name.
    public func name(stem: String, captured: Date?, exported: Date, index: Int = 0, count: Int = 1,
                     calendar: Calendar = .current) -> String {
        guard !isPlain else { return stem }
        let taken = calendar.dateComponents([.year, .month, .day, .hour, .minute, .second], from: captured ?? exported)
        let today = calendar.dateComponents([.year, .month, .day], from: exported)
        let digits = max(3, String(numberStart + max(count, 1) - 1).count)
        let number = String(numberStart + index)
        func fill(_ text: String) -> String {
            func two(_ v: Int?) -> String { String(format: "%02d", v ?? 0) }
            return text
                .replacingOccurrences(of: "{YYYY}", with: String(format: "%04d", taken.year ?? 0))
                .replacingOccurrences(of: "{YY}", with: two((taken.year ?? 0) % 100))
                .replacingOccurrences(of: "{MM}", with: two(taken.month))
                .replacingOccurrences(of: "{DD}", with: two(taken.day))
                .replacingOccurrences(of: "{hh}", with: two(taken.hour))
                .replacingOccurrences(of: "{mm}", with: two(taken.minute))
                .replacingOccurrences(of: "{ss}", with: two(taken.second))
                .replacingOccurrences(of: "{exportdate}",
                                      with: String(format: "%04d%02d%02d", today.year ?? 0, today.month ?? 0, today.day ?? 0))
                .replacingOccurrences(of: "{n}", with: String(repeating: "0", count: max(0, digits - number.count)) + number)
                .replacingOccurrences(of: "{filename}", with: "")
        }
        let name: String
        if let slot = template.range(of: "{filename}") {
            let prefix = fill(String(template[..<slot.lowerBound]))
            let suffix = fill(String(template[slot.upperBound...]))
            var own = stem
            if !prefix.isEmpty, own.hasPrefix(prefix) { own.removeFirst(prefix.count) }
            if !suffix.isEmpty, own.hasSuffix(suffix) { own.removeLast(suffix.count) }
            name = prefix + own + suffix
        } else {
            name = fill(template)
        }
        let cleaned = Self.clean(name)
        return cleaned.isEmpty ? stem : cleaned
    }

    /// Made safe for a file name: no slashes or colons (which Finder and
    /// the disk read differently), no line breaks, no leading dot (which
    /// would hide the file), no spaces at the ends.
    public static func clean(_ text: String) -> String {
        var s = text.replacingOccurrences(of: "/", with: "-").replacingOccurrences(of: ":", with: "-")
        s = s.filter { !$0.isNewline && $0 != "\0" }
        s = s.trimmingCharacters(in: .whitespaces)
        while s.hasPrefix(".") { s.removeFirst() }
        return s
    }
}
