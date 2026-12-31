import CryptoKit
import Foundation

public enum SidecarError: Error, Equatable {
    /// The sidecar changed on disk since it was read: another Mac or a sync
    /// service wrote it. The caller decides which version to keep.
    case changedOnDisk(URL)
    case unsupportedFormat(String)
}

/// A sidecar as read from disk, with the hash used to detect outside changes.
public struct LoadedSidecar: Sendable, Equatable {
    public var document: EditDocument
    public var contentHash: String

    public init(document: EditDocument, contentHash: String) {
        self.document = document
        self.contentHash = contentHash
    }
}

/// Each photo's edits, in its XMP sidecar (`DSC_1902.xmp`, the one Lightroom,
/// Bridge and darktable use) as `crossprocess:Edits.NEF`: the whole edit
/// document, named by the photo's extension, since a raw + JPEG pair shares
/// one sidecar but not its edits. Everything else in the sidecar (the
/// rating, another app's settings) is kept as it is.
///
/// Edits from before were in `DSC_1902.NEF.edit.json`. That file is still
/// read when the XMP has no edits for the photo, and removed once its edits
/// are written to the XMP.
public enum SidecarStore {
    /// The file the edits are written to.
    public static func sidecarURL(for raw: URL) -> URL { XMPSidecar.url(for: raw) }

    /// Where edits were kept before they moved into the XMP.
    public static func legacyURL(for raw: URL) -> URL {
        raw.deletingLastPathComponent().appendingPathComponent(raw.lastPathComponent + ".edit.json", isDirectory: false)
    }

    /// `Edits.NEF` for `DSC_1902.NEF`.
    static func propertyName(for raw: URL) -> String { "Edits." + raw.pathExtension.uppercased() }
    static let editsPrefix = "Edits."

    /// Returns nil when the photo has no edits yet. Throws when there are
    /// edits this app cannot read (a newer format, a damaged sidecar).
    public static func read(for raw: URL) throws -> LoadedSidecar? {
        if let text = try xmpText(for: raw) { return try loaded(text) }
        if let text = legacyText(for: raw) { return try loaded(text) }
        return nil
    }

    /// Whether the photo has edits saved anywhere, without decoding them.
    public static func hasSidecar(for raw: URL) -> Bool {
        ((try? xmpText(for: raw)) ?? nil) != nil || FileManager.default.fileExists(atPath: legacyURL(for: raw).path)
    }

    /// Writes atomically, so a crash or a dropped network connection never
    /// leaves half a sidecar.
    ///
    /// Pass the hash from the last read as `expectedHash`; if the edits on
    /// disk no longer match, nothing is written and `changedOnDisk` is thrown.
    /// Pass nil to write new edits or to overwrite deliberately.
    @discardableResult
    public static func write(_ document: EditDocument, for raw: URL, expectedHash: String?) throws -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        let text = String(decoding: try encoder.encode(document), as: UTF8.self)
        let name = propertyName(for: raw)
        try XMPSidecar.update(for: raw) { editor in
            if let expectedHash {
                let current = editor.value(of: name, ns: XMPSidecar.appNS) ?? legacyText(for: raw)
                if let current, hash(current) != expectedHash { throw SidecarError.changedOnDisk(sidecarURL(for: raw)) }
            }
            editor.set(name, prefix: "crossprocess", ns: XMPSidecar.appNS, to: .element(text))
            return true
        }
        // Moved: the XMP is the record now.
        try? FileManager.default.removeItem(at: legacyURL(for: raw))
        return hash(text)
    }

    /// Moves a photo's edits from its `.edit.json` into its XMP. Returns
    /// false when there was nothing to move.
    @discardableResult
    public static func migrate(for raw: URL) throws -> Bool {
        guard ((try? xmpText(for: raw)) ?? nil) == nil, let text = legacyText(for: raw) else { return false }
        try write(try loaded(text).document, for: raw, expectedHash: hash(text))
        return true
    }

    /// The edits in one XMP sidecar, by the lowercased extension of the
    /// photo they belong to; nil when it can't be read.
    public static func documents(inXMP url: URL) -> [String: EditDocument]? {
        guard let data = try? Data(contentsOf: url) else { return nil }
        return documents(inXMPData: data)
    }

    /// The same, from the sidecar's contents.
    public static func documents(inXMPData data: Data) -> [String: EditDocument]? {
        guard let properties = try? XMPSidecar.properties(in: data, ns: XMPSidecar.appNS) else { return nil }
        var out: [String: EditDocument] = [:]
        for (name, text) in properties where name.hasPrefix(editsPrefix) {
            if let doc = try? loaded(text).document { out[String(name.dropFirst(editsPrefix.count)).lowercased()] = doc }
        }
        return out
    }

    // MARK: -

    private static func xmpText(for raw: URL) throws -> String? {
        let url = XMPSidecar.url(for: raw)
        guard let data = try? Data(contentsOf: url) else { return nil }
        return try XMPSidecar.properties(in: data, ns: XMPSidecar.appNS)[propertyName(for: raw)]
    }

    private static func legacyText(for raw: URL) -> String? {
        (try? Data(contentsOf: legacyURL(for: raw))).map { String(decoding: $0, as: UTF8.self) }
    }

    private static func loaded(_ text: String) throws -> LoadedSidecar {
        let document = try JSONDecoder().decode(EditDocument.self, from: Data(text.utf8))
        guard document.format == EditDocument.currentFormat else { throw SidecarError.unsupportedFormat(document.format) }
        return LoadedSidecar(document: document, contentHash: hash(text))
    }

    /// Of the text with its surrounding whitespace trimmed, so an XMP
    /// writer re-indenting the element doesn't count as a change.
    static func hash(_ text: String) -> String {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        return SHA256.hash(data: Data(trimmed.utf8)).map { String(format: "%02x", $0) }.joined()
    }
}
