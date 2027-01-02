import Foundation

/// What the camera wrote in a photo's header that the filter can go by,
/// read once per file and kept (`PhotoDetailsStore`).
public struct PhotoDetails: Codable, Sendable, Equatable {
    /// When it was taken, by the camera's clock, as a date in the Mac's time zone.
    public var taken: Date?
    /// Make and model, as the camera names itself ("NIKON CORPORATION NIKON Z 6_2").
    public var camera: String
    public var lens: String
    public var iso: Double
    public var focalLength: Double

    public init(taken: Date? = nil, camera: String = "", lens: String = "", iso: Double = 0, focalLength: Double = 0) {
        self.taken = taken
        self.camera = camera
        self.lens = lens
        self.iso = iso
        self.focalLength = focalLength
    }
}

/// What the filter knows about one photo when it checks it.
public struct PhotoFacts: Sendable {
    public enum Kind: String, Sendable, CaseIterable { case raw, jpeg }

    public var name: String
    public var kind: Kind
    public var isVirtualCopy: Bool
    public var rating: PhotoRating
    public var edited: Bool
    /// The look's name; nil for none.
    public var look: String?
    /// When the file arrived in its folder.
    public var added: Date?
    /// nil while the header hasn't been read yet.
    public var details: PhotoDetails?
    /// `name` with case and accents set aside, when already worked out.
    public var foldedName: String?

    public init(name: String, kind: Kind, isVirtualCopy: Bool = false, rating: PhotoRating = .unrated,
                edited: Bool = false, look: String? = nil, added: Date? = nil, details: PhotoDetails? = nil) {
        self.name = name
        self.kind = kind
        self.isVirtualCopy = isVirtualCopy
        self.rating = rating
        self.edited = edited
        self.look = look
        self.added = added
        self.details = details
    }
}

/// One row of the filter: a field, a test and a value, as Finder's search
/// rows are. Every value a row can hold is kept, so switching its field
/// or test back and forth keeps what was typed.
public struct FilterRule: Identifiable, Codable, Sendable, Equatable, Hashable {
    public enum Field: String, Codable, Sendable, CaseIterable {
        case rating, flag, kind, edited, look, name, taken, added, camera, lens, iso, focalLength

        public var title: String {
            switch self {
            case .rating: "Rating"
            case .flag: "Flag"
            case .kind: "Kind"
            case .edited: "Edits"
            case .look: "Look"
            case .name: "Name"
            case .taken: "Date taken"
            case .added: "Date added"
            case .camera: "Camera"
            case .lens: "Lens"
            case .iso: "ISO"
            case .focalLength: "Focal length"
            }
        }

        /// Needs the camera's header, read in the background.
        public var needsDetails: Bool { [.taken, .camera, .lens, .iso, .focalLength].contains(self) }
        public var needsEdits: Bool { self == .edited || self == .look }

        public var tests: [Test] {
            switch self {
            case .rating, .iso, .focalLength: [.atLeast, .atMost, .is]
            case .flag, .kind, .look: [.is, .isNot]
            case .edited: [.is, .isNot]
            case .name, .camera, .lens: [.contains, .doesNotContain, .beginsWith, .endsWith, .is]
            case .taken, .added: [.withinLast, .notWithinLast, .after, .before, .on]
            }
        }
    }

    public enum Test: String, Codable, Sendable, CaseIterable {
        case `is`, isNot, contains, doesNotContain, beginsWith, endsWith, atLeast, atMost
        case withinLast, notWithinLast, after, before, on

        public var title: String {
            switch self {
            case .is: "is"
            case .isNot: "is not"
            case .contains: "contains"
            case .doesNotContain: "doesn't contain"
            case .beginsWith: "begins with"
            case .endsWith: "ends with"
            case .atLeast: "is at least"
            case .atMost: "is at most"
            case .withinLast: "is within the last"
            case .notWithinLast: "is not within the last"
            case .after: "is after"
            case .before: "is before"
            case .on: "is on"
            }
        }
    }

    public enum Unit: String, Codable, Sendable, CaseIterable {
        case days, weeks, months, years
        public var title: String { rawValue }
    }

    /// Flag choices, in `choice`.
    public static let flagChoices = ["pick", "reject", "none"]

    public var id = UUID()
    public var field: Field
    public var test: Test
    /// Text to match, or the chosen item (a flag, kind or look name).
    public var text = ""
    /// Stars, ISO, millimetres, or a count of `unit`s.
    public var number: Double = 0
    public var unit = Unit.days
    public var date: Date

    public init(field: Field, test: Test? = nil, text: String = "", number: Double? = nil,
                unit: Unit = .days, date: Date = Date()) {
        self.field = field
        self.test = test ?? field.tests[0]
        self.text = text
        self.number = number ?? Self.defaultNumber(field)
        self.unit = unit
        self.date = date
        if text.isEmpty { self.text = Self.defaultText(field) }
    }

    static func defaultNumber(_ field: Field) -> Double {
        switch field {
        case .rating: 3
        case .iso: 800
        case .focalLength: 50
        case .taken, .added: 30
        default: 0
        }
    }

    static func defaultText(_ field: Field) -> String {
        switch field {
        case .flag: "pick"
        case .kind: PhotoFacts.Kind.raw.rawValue
        case .edited: "edited"
        default: ""
        }
    }

    /// The same row on another field: a test that field has, and its value kept
    /// where it still makes sense.
    public func switched(to field: Field) -> FilterRule {
        guard field != self.field else { return self }
        var rule = FilterRule(field: field, date: date)
        rule.id = id
        if field.tests.contains(test) { rule.test = test }
        let bothText: Set<Field> = [.name, .camera, .lens]
        if bothText.contains(field), bothText.contains(self.field) { rule.text = text }
        let bothDates: Set<Field> = [.taken, .added]
        if bothDates.contains(field), bothDates.contains(self.field) { rule.number = number; rule.unit = unit }
        return rule
    }

    /// A row with nothing typed yet lets everything through, as Finder's does.
    public var isBlank: Bool {
        switch field {
        case .name, .camera, .lens: text.trimmingCharacters(in: .whitespaces).isEmpty
        default: false
        }
    }

    public func matches(_ f: PhotoFacts, now: Date = Date(), calendar: Calendar = .current) -> Bool {
        if isBlank { return true }
        switch field {
        case .rating: return compare(Double(f.rating.stars))
        case .flag:
            let flag: String = switch f.rating.flag {
            case .pick: "pick"
            case .reject: "reject"
            default: "none"
            }
            return (flag == text) == (test == .is)
        case .kind:
            let hit = text == "copy" ? f.isVirtualCopy : f.kind.rawValue == text
            return hit == (test == .is)
        case .edited: return f.edited == (test == .is)
        case .look:
            // "" is no look.
            return ((f.look ?? "") == text) == (test == .is)
        case .name: return matchText(f.name)
        case .camera: return f.details.map { matchText($0.camera) } ?? false
        case .lens: return f.details.map { matchText($0.lens) } ?? false
        case .iso: return f.details.map { $0.iso > 0 && compare($0.iso) } ?? false
        case .focalLength: return f.details.map { $0.focalLength > 0 && compare($0.focalLength) } ?? false
        case .taken: return f.details?.taken.map { matchDate($0, now: now, calendar: calendar) } ?? false
        case .added: return f.added.map { matchDate($0, now: now, calendar: calendar) } ?? false
        }
    }

    private func compare(_ value: Double) -> Bool {
        switch test {
        case .atLeast: value >= number - 1e-9
        case .atMost: value <= number + 1e-9
        default: abs(value - number) < 0.5
        }
    }

    /// Case and accents set aside, once, for comparing.
    static func fold(_ text: String) -> String {
        text.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: nil)
    }

    /// `value` and `needle` both folded.
    func matchFolded(_ value: String, _ needle: String) -> Bool {
        switch test {
        case .contains: value.contains(needle)
        case .doesNotContain: !value.contains(needle)
        case .beginsWith: value.hasPrefix(needle)
        case .endsWith: value.hasSuffix(needle)
        default: value == needle
        }
    }

    /// The start of a "within the last" window, from the start of today.
    func windowStart(now: Date, calendar: Calendar) -> Date {
        let component: Calendar.Component = switch unit {
        case .days: .day
        case .weeks: .weekOfYear
        case .months: .month
        case .years: .year
        }
        return calendar.date(byAdding: component, value: -max(0, Int(number.rounded())),
                             to: calendar.startOfDay(for: now)) ?? now
    }

    private func matchText(_ value: String) -> Bool {
        let wanted = text.trimmingCharacters(in: .whitespaces)
        let options: String.CompareOptions = [.caseInsensitive, .diacriticInsensitive]
        switch test {
        case .contains: return value.range(of: wanted, options: options) != nil
        case .doesNotContain: return value.range(of: wanted, options: options) == nil
        case .beginsWith: return value.range(of: wanted, options: options.union(.anchored)) != nil
        case .endsWith: return value.range(of: wanted, options: options.union([.anchored, .backwards])) != nil
        default: return value.compare(wanted, options: options) == .orderedSame
        }
    }

    private func matchDate(_ value: Date, now: Date, calendar: Calendar) -> Bool {
        switch test {
        case .withinLast, .notWithinLast:
            // Whole days, counted from the start of today as Finder does.
            return (value >= windowStart(now: now, calendar: calendar)) == (test == .withinLast)
        case .after: return value >= calendar.startOfDay(for: date).addingTimeInterval(86_400)
        case .before: return value < calendar.startOfDay(for: date)
        default: return calendar.isDate(value, inSameDayAs: date)
        }
    }
}

/// The filter's rows, all of which a photo matches, or any one.
public struct FilterRules: Codable, Sendable, Equatable, Hashable {
    public var rules: [FilterRule] = []
    public var matchAll = true

    public init(rules: [FilterRule] = [], matchAll: Bool = true) {
        self.rules = rules
        self.matchAll = matchAll
    }

    /// A new row: Name contains nothing, which lets every photo through
    /// until something is typed or another field is chosen.
    public static var blankRow: FilterRule { FilterRule(field: .name, test: .contains) }

    /// Rows that narrow anything down.
    public var active: [FilterRule] { rules.filter { !$0.isBlank } }
    public var isActive: Bool { !active.isEmpty }
    public var needsDetails: Bool { active.contains { $0.field.needsDetails } }
    /// A row on what the camera recorded, set or not: its suggestions need
    /// the details read too.
    public var wantsDetails: Bool { rules.contains { $0.field.needsDetails } }
    public var needsEdits: Bool { active.contains { $0.field.needsEdits } }
    public var needsAdded: Bool { active.contains { $0.field == .added } }

    public func matches(_ facts: PhotoFacts, now: Date = Date(), calendar: Calendar = .current) -> Bool {
        let matcher = Matcher(self, now: now, calendar: calendar)
        return matcher.matches(facts)
    }

    /// The rules made ready for checking many photos: date limits worked
    /// out and text folded once, and each camera or lens name folded once
    /// however many photos share it.
    public final class Matcher {
        private struct Row {
            let rule: FilterRule
            let needle: String
            let from: Date?
            let until: Date?
        }
        private let rows: [Row]
        private let matchAll: Bool
        private let now: Date
        private let calendar: Calendar
        private var folded: [String: String] = [:]

        public init(_ rules: FilterRules, now: Date = Date(), calendar: Calendar = .current) {
            matchAll = rules.matchAll
            self.now = now
            self.calendar = calendar
            rows = rules.active.map { rule in
                var from: Date?, until: Date?
                if rule.field == .taken || rule.field == .added {
                    switch rule.test {
                    case .withinLast, .notWithinLast: from = rule.windowStart(now: now, calendar: calendar)
                    case .after: from = calendar.startOfDay(for: rule.date).addingTimeInterval(86_400)
                    case .before: until = calendar.startOfDay(for: rule.date)
                    default:
                        from = calendar.startOfDay(for: rule.date)
                        until = calendar.date(byAdding: .day, value: 1, to: from!)
                    }
                }
                return Row(rule: rule, needle: FilterRule.fold(rule.text.trimmingCharacters(in: .whitespaces)),
                           from: from, until: until)
            }
        }

        public var isEmpty: Bool { rows.isEmpty }

        public func matches(_ f: PhotoFacts) -> Bool {
            guard !rows.isEmpty else { return true }
            return matchAll ? rows.allSatisfy { check($0, f) } : rows.contains { check($0, f) }
        }

        private func fold(shared value: String) -> String {
            if let known = folded[value] { return known }
            let f = FilterRule.fold(value)
            folded[value] = f
            return f
        }

        private func check(_ row: Row, _ f: PhotoFacts) -> Bool {
            let rule = row.rule
            switch rule.field {
            case .name: return rule.matchFolded(f.foldedName ?? FilterRule.fold(f.name), row.needle)
            case .camera: return f.details.map { rule.matchFolded(fold(shared: $0.camera), row.needle) } ?? false
            case .lens: return f.details.map { rule.matchFolded(fold(shared: $0.lens), row.needle) } ?? false
            case .taken, .added:
                guard let date = rule.field == .taken ? f.details?.taken : f.added else { return false }
                switch rule.test {
                case .withinLast: return date >= row.from!
                case .notWithinLast: return date < row.from!
                case .after: return date >= row.from!
                case .before: return date < row.until!
                default: return date >= row.from! && date < row.until!
                }
            default: return rule.matches(f, now: now, calendar: calendar)
            }
        }
    }
}

/// Values to offer while typing in a row (cameras, lenses), narrowed to
/// the ones the typing could be the start of: "n" offers NIKON Z 6_2 and
/// NIKON D750 but not FUJIFILM X-T5; "z 6" offers NIKON Z 6_2 too, as a
/// word in it starts so. Whole-name starts come first; otherwise the order
/// given (most photos first) is kept.
public enum FilterSuggestions {
    public static func matching(_ values: [String], typed: String, limit: Int = 50) -> [String] {
        let wanted = FilterRule.fold(typed.trimmingCharacters(in: .whitespaces))
        guard !wanted.isEmpty else { return Array(values.prefix(limit)) }
        var starts: [String] = [], words: [String] = []
        for value in values {
            let folded = FilterRule.fold(value)
            if folded.hasPrefix(wanted) { starts.append(value) }
            else if wordStarts(folded, with: wanted) { words.append(value) }
            if starts.count >= limit { break }
        }
        return Array((starts + words).prefix(limit))
    }

    /// Some word of `text` (after a space, dash, underscore, slash or
    /// bracket) starts with `wanted`.
    static func wordStarts(_ text: String, with wanted: String) -> Bool {
        var search = text.startIndex
        while let hit = text.range(of: wanted, range: search..<text.endIndex) {
            if hit.lowerBound == text.startIndex || " -_/(".contains(text[text.index(before: hit.lowerBound)]) { return true }
            search = text.index(after: hit.lowerBound)
        }
        return false
    }
}
