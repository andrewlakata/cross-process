import Foundation

/// The photos edited since the app was opened, for the Edited This Session
/// smart folder: noted as each photo's edits are saved, and gone when the
/// app quits. A photo reset to no edits leaves it, as it leaves Recently
/// Edited.
public struct SessionEdits: Sendable, Equatable {
    /// When each photo's edits were last saved this session.
    public private(set) var saved: [URL: Date] = [:]

    public init() {}

    public var count: Int { saved.count }

    /// After a photo's edits are saved: `edited` is whether it still holds
    /// any. Returns whether the set of photos changed.
    @discardableResult
    public mutating func note(_ url: URL, edited: Bool, at date: Date = Date()) -> Bool {
        if edited {
            let isNew = saved[url] == nil
            saved[url] = date
            return isNew
        }
        return saved.removeValue(forKey: url) != nil
    }

    /// Newest edit first; by name where two were saved at once (a paste or
    /// sync onto many photos).
    public var newestFirst: [URL] {
        saved.sorted { a, b in
            a.value != b.value ? a.value > b.value
                : a.key.lastPathComponent.localizedStandardCompare(b.key.lastPathComponent) == .orderedAscending
        }.map(\.key)
    }
}
