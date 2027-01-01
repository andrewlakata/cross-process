import Foundation

/// A virtual copy is a second set of edits for the same photo, kept in the
/// photo's own sidecar (`EditDocument.copies`). In the app it is the
/// photo's file URL with a `#copy-N` fragment: the same file to read, with
/// its own place in the grid, the selection and undo.
///
/// `standardizedFileURL` drops the fragment, which is right for anything
/// about the file on disk (its sidecar, its companions in the Trash) and
/// wrong for anything about the copy itself.
extension URL {
    private static let copyMark = "copy-"

    /// The copy's number, if this is a virtual copy.
    public var virtualCopy: Int? {
        guard isFileURL, let fragment, fragment.hasPrefix(Self.copyMark) else { return nil }
        return Int(fragment.dropFirst(Self.copyMark.count))
    }

    public var isVirtualCopy: Bool { virtualCopy != nil }

    /// The photo itself: this URL without a copy's mark.
    public var originalPhoto: URL {
        guard fragment != nil, var parts = URLComponents(url: self, resolvingAgainstBaseURL: false) else { return self }
        parts.fragment = nil
        return parts.url ?? self
    }

    /// The folder the photo is in, the same for the photo and its copies.
    /// (`deletingLastPathComponent()` keeps a copy's mark, which would make
    /// each copy a folder of its own.)
    public var photoFolder: URL { originalPhoto.deletingLastPathComponent() }

    /// Virtual copy `number` of this photo.
    public func virtualCopy(_ number: Int) -> URL {
        let original = originalPhoto
        guard var parts = URLComponents(url: original, resolvingAgainstBaseURL: false) else { return original }
        parts.fragment = Self.copyMark + String(number)
        return parts.url ?? original
    }

    /// " (Copy 2)" for a virtual copy, else nothing.
    public var copySuffix: String { virtualCopy.map { " (Copy \($0))" } ?? "" }

    /// The photo's name without its extension, and which copy: for export
    /// file names, which mustn't overwrite the original's.
    public var photoStem: String { deletingPathExtension().lastPathComponent + copySuffix }

    /// The photo's file name, and which copy: for titles.
    public var photoName: String { lastPathComponent + copySuffix }
}

extension EditDocument {
    /// The virtual copies' numbers, in order.
    public var copyNumbers: [Int] { (copies?.keys.compactMap { Int($0) } ?? []).sorted() }

    /// Virtual copy `number`'s settings.
    public func settings(ofCopy number: Int) -> EditSettings? { copies?[String(number)] }

    /// The number a new copy gets: one more than the highest.
    public var nextCopyNumber: Int { (copyNumbers.last ?? 0) + 1 }

    /// Whether the sidecar holds anything of the app's: edits to the photo,
    /// or virtual copies (whose sidecar must be read for them to show).
    public var holdsEdits: Bool { settings != EditSettings() || !(copies?.isEmpty ?? true) }
}
