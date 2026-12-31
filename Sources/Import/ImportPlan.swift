import Foundation

/// How an import files and names photos. Saved between imports.
public struct ImportSettings: Codable, Equatable, Sendable {
    /// Folders under the library root; tokens as in `NameTemplate`.
    public var folderPattern = "{YYYY}/{YYYY}-{MM}/{YYYY}-{MM}-{DD}"
    /// Whether to rename files, and how; the extension is always kept.
    public var renames = true
    public var nameTemplate = "{YYYY}{MM}{DD}-{filename}"
    /// Photos taken before this hour file under the previous day, so a shoot
    /// that runs past midnight stays in one folder. 0 turns it off.
    public var dayStartHour = 0
    /// Added to the camera's clock, for a camera left on home time.
    public var clockOffsetHours = 0
    /// Import JPEGs as well as raws (a raw + JPEG pair keeps one name).
    /// Photos already in the library are always left out.
    public var includeJPEGs = false

    public init() {}
}

/// The wall-clock time a camera recorded, with no time zone: cameras store
/// local time, and the folder should be the day the photographer lived.
public struct CaptureTime: Comparable, Hashable, Sendable {
    public var year, month, day, hour, minute, second: Int

    public init(year: Int, month: Int, day: Int, hour: Int = 0, minute: Int = 0, second: Int = 0) {
        (self.year, self.month, self.day, self.hour, self.minute, self.second) = (year, month, day, hour, minute, second)
    }

    /// From an EXIF date, "2026:12:26 14:03:22".
    public init?(exif: String) {
        let parts = exif.split(whereSeparator: { $0 == ":" || $0 == " " || $0 == "-" || $0 == "T" }).compactMap { Int($0) }
        guard parts.count >= 6, parts[0] > 1900, (1...12).contains(parts[1]), (1...31).contains(parts[2]) else { return nil }
        self.init(year: parts[0], month: parts[1], day: parts[2], hour: parts[3], minute: parts[4], second: parts[5])
    }

    /// A moment as the clock on this Mac shows it.
    public init(_ date: Date, timeZone: TimeZone = .current) {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = timeZone
        let c = calendar.dateComponents([.year, .month, .day, .hour, .minute, .second], from: date)
        self.init(year: c.year!, month: c.month!, day: c.day!, hour: c.hour!, minute: c.minute!, second: c.second!)
    }

    private static let utc: Calendar = {
        var c = Calendar(identifier: .gregorian)
        c.timeZone = TimeZone(identifier: "UTC")!
        return c
    }()

    private var floating: Date {
        Self.utc.date(from: DateComponents(year: year, month: month, day: day, hour: hour, minute: minute, second: second))!
    }

    public func adding(hours: Int) -> CaptureTime {
        guard hours != 0 else { return self }
        return CaptureTime(floating.addingTimeInterval(Double(hours) * 3600), timeZone: TimeZone(identifier: "UTC")!)
    }

    /// The day a photo files under when the day starts at `dayStartHour`.
    public func filingDay(dayStartHour: Int) -> CaptureTime {
        let shifted = hour < dayStartHour ? adding(hours: -24) : self
        return CaptureTime(year: shifted.year, month: shifted.month, day: shifted.day,
                           hour: hour, minute: minute, second: second)
    }

    public static func < (a: CaptureTime, b: CaptureTime) -> Bool {
        (a.year, a.month, a.day, a.hour, a.minute, a.second) < (b.year, b.month, b.day, b.hour, b.minute, b.second)
    }
}

/// Folder patterns and file names: text with tokens.
///
///     {YYYY} {YY} {MM} {DD}   the filing day
///     {hh} {mm} {ss}          the capture time
///     {filename}              the camera's name, without its extension
public enum NameTemplate {
    public static let tokens = ["{YYYY}", "{YY}", "{MM}", "{DD}", "{hh}", "{mm}", "{ss}", "{filename}"]

    /// Fills in the template. Text around `{filename}` that the file's name
    /// already has is not added again: "20250704-DSC_1902" stays as it is
    /// under "{YYYY}{MM}{DD}-{filename}", rather than gaining a second date.
    public static func render(_ template: String, day: CaptureTime, time: CaptureTime, filename: String) -> String {
        guard let slot = template.range(of: "{filename}") else { return dates(template, day: day, time: time) }
        let prefix = dates(String(template[..<slot.lowerBound]), day: day, time: time)
        let suffix = dates(String(template[slot.upperBound...]), day: day, time: time)
        var name = filename.replacingOccurrences(of: "{filename}", with: "")
        if !prefix.isEmpty, name.hasPrefix(prefix) { name.removeFirst(prefix.count) }
        if !suffix.isEmpty, name.hasSuffix(suffix) { name.removeLast(suffix.count) }
        return prefix + name + suffix
    }

    /// Every token but `{filename}` (left out where it appears again).
    private static func dates(_ text: String, day: CaptureTime, time: CaptureTime) -> String {
        func two(_ v: Int) -> String { String(format: "%02d", v) }
        return text
            .replacingOccurrences(of: "{YYYY}", with: String(format: "%04d", day.year))
            .replacingOccurrences(of: "{YY}", with: two(day.year % 100))
            .replacingOccurrences(of: "{MM}", with: two(day.month))
            .replacingOccurrences(of: "{DD}", with: two(day.day))
            .replacingOccurrences(of: "{hh}", with: two(time.hour))
            .replacingOccurrences(of: "{mm}", with: two(time.minute))
            .replacingOccurrences(of: "{ss}", with: two(time.second))
            .replacingOccurrences(of: "{filename}", with: "")
    }

    /// One path component: no separators, no leading dots, never empty.
    static func component(_ s: String) -> String {
        var out = s.replacingOccurrences(of: "/", with: "-").replacingOccurrences(of: ":", with: "-")
        while out.hasPrefix(".") { out.removeFirst() }
        out = out.trimmingCharacters(in: .whitespaces)
        return out.isEmpty ? "untitled" : out
    }

    /// A relative folder path; ".." and empty parts are dropped.
    static func folderPath(_ s: String) -> String {
        s.split(separator: "/").map { component(String($0)) }.filter { $0 != ".." && $0 != "untitled" }
            .joined(separator: "/")
    }
}

/// A file found on a card or in a folder.
public struct ImportCandidate: Identifiable, Hashable, Sendable {
    public var id: URL { source }
    public var source: URL
    public var size: Int64
    /// From EXIF; nil if the file has none, and the file date stands in.
    public var captureTime: CaptureTime?
    public var fileTime: CaptureTime
    public var isRaw: Bool

    public init(source: URL, size: Int64, captureTime: CaptureTime?, fileTime: CaptureTime, isRaw: Bool) {
        self.source = source
        self.size = size
        self.captureTime = captureTime
        self.fileTime = fileTime
        self.isRaw = isRaw
    }

    public var time: CaptureTime { captureTime ?? fileTime }
}

/// What an import will do with one file.
public struct PlannedFile: Identifiable, Hashable, Sendable {
    public enum Status: Hashable, Sendable {
        /// Will be copied.
        case new
        /// Already in the library: at the destination with the same size,
        /// or found elsewhere in it with the same contents. `folder` and
        /// `name` then say where it is.
        case alreadyImported
    }

    public var id: URL { candidate.source }
    public var candidate: ImportCandidate
    /// Relative to the library root, for example 2026/2026-12/2026-12-26.
    public var folder: String
    public var name: String
    public var status: Status

    public var relativePath: String { folder.isEmpty ? name : folder + "/" + name }
}

public enum ImportPlanner {
    /// Where an import's folders start. Usually the library folder itself;
    /// but when it is named for a year (2025) and the folder pattern starts
    /// with the year, the folder it is in. That year's photos then land in
    /// the library folder without a second year level (2025/2025-07/…, not
    /// 2025/2025/2025-07/…), and another year's in a year folder beside it.
    public static func filingRoot(for library: URL, settings: ImportSettings) -> URL {
        guard yearNamed(library), settings.folderPattern.split(separator: "/").first == "{YYYY}" else { return library }
        let parent = library.deletingLastPathComponent()
        return parent.path == library.path ? library : parent
    }

    /// A planned folder (relative to the filing root) as the import shows
    /// it: relative to the library folder, "" for the library folder
    /// itself, or for another year's folder beside it, "2024/… (beside 2025)".
    public static func displayFolder(_ folder: String, library: URL, filingRoot: URL) -> String {
        guard filingRoot.standardizedFileURL != library.standardizedFileURL else { return folder }
        let name = library.lastPathComponent
        if folder == name { return "" }
        if folder.hasPrefix(name + "/") { return String(folder.dropFirst(name.count + 1)) }
        return "\(folder) (beside \(name))"
    }

    /// A folder named for a year, such as 2025.
    public static func yearNamed(_ folder: URL) -> Bool {
        let name = folder.lastPathComponent
        guard name.count == 4, name.allSatisfy(\.isASCII), let year = Int(name) else { return false }
        return (1900...2199).contains(year)
    }

    /// Where each candidate goes. Names that clash, within this import (a
    /// camera counter that rolled over) or with a different file already in
    /// the library, get -2, -3, … before the extension; a raw + JPEG pair
    /// moves together so the two keep one name.
    /// `existingSize` reports the size of a file already at a relative
    /// path, or nil; `existingCopy` finds a candidate anywhere in the
    /// library (`LibraryIndex.copy(of:)`), by relative path.
    public static func plan(_ candidates: [ImportCandidate], settings: ImportSettings,
                            existingSize: (String) -> Int64?,
                            existingCopy: (ImportCandidate) -> String? = { _ in nil }) -> [PlannedFile] {
        let sorted = candidates.sorted { ($0.time, $0.source.path) < ($1.time, $1.source.path) }
        var stemOwner: [String: String] = [:]      // "folder/stem", lowercased -> the pair that holds it
        var stemsByPair: [String: String] = [:]    // pair -> the stem it got
        var out: [PlannedFile] = []
        for c in sorted {
            let time = c.time.adding(hours: settings.clockOffsetHours)
            let day = time.filingDay(dayStartHour: settings.dayStartHour)
            let folder = NameTemplate.folderPath(NameTemplate.render(settings.folderPattern, day: day, time: time,
                                                                     filename: ""))
            let cameraStem = c.source.deletingPathExtension().lastPathComponent
            let ext = c.source.pathExtension
            // Files with one name in one card folder, whatever the extension.
            let pair = folder + "|" + c.source.deletingLastPathComponent().path + "/" + cameraStem
            func path(_ stem: String) -> String {
                let name = ext.isEmpty ? stem : stem + "." + ext
                return folder.isEmpty ? name : folder + "/" + name
            }
            func key(_ stem: String) -> String { (folder + "/" + stem).lowercased() }
            func free(_ stem: String) -> Bool { stemOwner[key(stem)].map { $0 == pair } ?? true }

            var status = PlannedFile.Status.new
            var stem: String
            // Already in the library, wherever it is: shown there, and
            // the other half of a raw + JPEG pair goes beside it.
            if let found = existingCopy(c) {
                let foundFolder = (found as NSString).deletingLastPathComponent
                let foundName = (found as NSString).lastPathComponent
                let foundStem = (foundName as NSString).deletingPathExtension
                if foundFolder == folder, stemsByPair[pair] == nil {
                    stemsByPair[pair] = foundStem
                    stemOwner[key(foundStem)] = pair
                }
                out.append(PlannedFile(candidate: c, folder: foundFolder, name: foundName, status: .alreadyImported))
                continue
            }
            if let paired = stemsByPair[pair], existingSize(path(paired)).map({ $0 == c.size }) ?? true {
                stem = paired   // the other half of a raw + JPEG pair
                if existingSize(path(paired)) != nil { status = .alreadyImported }
            } else {
                let base = NameTemplate.component(settings.renames
                    ? NameTemplate.render(settings.nameTemplate, day: day, time: time, filename: cameraStem)
                    : cameraStem)
                stem = base
                var n = 1
                while true {
                    if free(stem) {
                        guard let size = existingSize(path(stem)) else { break }
                        if size == c.size { status = .alreadyImported; break }
                    }
                    n += 1
                    stem = "\(base)-\(n)"
                }
            }
            stemsByPair[pair] = stem
            stemOwner[key(stem)] = pair
            out.append(PlannedFile(candidate: c, folder: folder, name: (path(stem) as NSString).lastPathComponent,
                                   status: status))
        }
        return out
    }
}
