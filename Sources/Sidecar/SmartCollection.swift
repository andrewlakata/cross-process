import Foundation

/// A collection that fills itself: photos from anywhere in the library that
/// match a rule, newest first. Nothing about them is stored; they are worked
/// out from the files each time they are opened.
public enum SmartCollection: String, CaseIterable, Sendable, Identifiable {
    /// The photos the most recent import brought in.
    case lastImport
    /// Photos whose edits changed in the last 30 days.
    case recentlyEdited
    /// Photos edited since the app was opened. Kept by the app as it saves
    /// (see `SessionEdits`), not read from the files: the rules below find
    /// none.
    case editedThisSession

    public var id: Self { self }

    /// How far back "recently" reaches.
    public static let window: TimeInterval = 30 * 24 * 60 * 60

    public var title: String {
        switch self {
        case .lastImport: "Last Import"
        case .recentlyEdited: "Recently Edited"
        case .editedThisSession: "Edited This Session"
        }
    }

    public var symbol: String {
        switch self {
        case .lastImport: "square.and.arrow.down"
        case .recentlyEdited: "slider.horizontal.3"
        case .editedThisSession: "clock.arrow.circlepath"
        }
    }

    public var rule: String {
        switch self {
        case .lastImport: "The photos brought in by the most recent import"
        case .recentlyEdited: "Photos edited in the last 30 days"
        case .editedThisSession: "Photos edited since Cross Process was opened"
        }
    }

    /// Shown when the collection is empty.
    public var emptyText: String {
        switch self {
        case .lastImport: "No imports yet"
        case .recentlyEdited: "No photos edited in the last 30 days"
        case .editedThisSession: "No photos edited since Cross Process was opened"
        }
    }

    /// The photos among `photos` that belong, newest first. `hasEdits` says
    /// which have an edit sidecar (from a folder listing), so only those are
    /// looked at for Recently Edited. `lastImport` is the record the last
    /// import left (`ImportRecord.load()`). Dates are read from the disk.
    public func photos(among photos: [URL], hasEdits: (URL) -> Bool, now: Date = Date(),
                       lastImport: ImportRecord? = nil) -> [URL] {
        select(photos, added: Self.addedDate(of:),
               edited: { hasEdits($0) ? Self.editedDate(of: $0) : nil }, now: now, lastImport: lastImport)
    }

    /// The same, from the folder index: no disk reads.
    public func photos(among photos: [FolderIndex.Photo], now: Date = Date(),
                       lastImport: ImportRecord? = nil) -> [URL] {
        let byURL = Dictionary(photos.map { ($0.url, $0) }) { a, _ in a }
        return select(photos.map(\.url), added: { byURL[$0]?.added }, edited: { byURL[$0]?.edited },
                      now: now, lastImport: lastImport)
    }

    func select(_ photos: [URL], added: (URL) -> Date?, edited: (URL) -> Date?, now: Date,
                lastImport: ImportRecord?) -> [URL] {
        if self == .lastImport { return Self.lastImported(among: photos, record: lastImport, added: added) }
        if self == .editedThisSession { return [] }
        let cutoff = now.addingTimeInterval(-Self.window)
        var dated: [(url: URL, date: Date)] = []
        for url in photos {
            let date: Date? = switch self {
            case .lastImport, .editedThisSession: nil
            case .recentlyEdited: edited(url)
            }
            if let date, date >= cutoff, date <= now.addingTimeInterval(60) { dated.append((url, date)) }
        }
        return dated.sorted { a, b in
            a.date != b.date ? a.date > b.date
                : a.url.lastPathComponent.localizedStandardCompare(b.url.lastPathComponent) == .orderedAscending
        }.map(\.url)
    }

    /// The photos the record names, in the order they were imported. With no
    /// record (imports from before records were kept), the newest batch to
    /// arrive in the library: files that came in with no gap of more than
    /// `batchGap` between them.
    static func lastImported(among photos: [URL], record: ImportRecord?,
                             added: (URL) -> Date? = addedDate(of:)) -> [URL] {
        if let record {
            let here = Dictionary(photos.map { ($0.standardizedFileURL.path, $0) }) { a, _ in a }
            return record.paths.compactMap { here[$0] }
        }
        let dated = photos.compactMap { url in added(url).map { (url: url, date: $0) } }
            .sorted { $0.date > $1.date }
        guard var last = dated.first?.date else { return [] }
        var batch: [URL] = []
        for item in dated {
            if last.timeIntervalSince(item.date) > batchGap { break }
            batch.append(item.url)
            last = item.date
        }
        return batch
    }

    static let batchGap: TimeInterval = 30 * 60

    /// When the file arrived in its folder (an import or a copy), as the file
    /// system records it; where it does not (some network disks), when the
    /// file was created there.
    static func addedDate(of url: URL) -> Date? {
        let values = try? url.resourceValues(forKeys: [.addedToDirectoryDateKey, .creationDateKey])
        return values?.addedToDirectoryDate ?? values?.creationDate
    }

    /// When the photo's edits were last written, if it has any: a photo
    /// reset to how it came out of the camera keeps empty ones.
    static func editedDate(of raw: URL) -> Date? {
        let legacy = SidecarStore.legacyURL(for: raw)
        let inXMP = SidecarStore.documents(inXMP: SidecarStore.sidecarURL(for: raw))?[raw.pathExtension.lowercased()] != nil
        let sidecar = inXMP || !FileManager.default.fileExists(atPath: legacy.path) ? SidecarStore.sidecarURL(for: raw) : legacy
        guard let date = (try? sidecar.resourceValues(forKeys: [.contentModificationDateKey]))?
            .contentModificationDate,
            let loaded = try? SidecarStore.read(for: raw),
            loaded.document.settings != EditSettings()
        else { return nil }
        return date
    }
}
