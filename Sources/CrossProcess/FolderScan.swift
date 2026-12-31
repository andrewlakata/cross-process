import Foundation
import Sidecar

/// A folder's raws, and which of them have sidecars, found in one pass so
/// that opening a big library on a NAS reads only the sidecars that exist.
struct FolderContents: Sendable {
    /// Sorted by folder, then by name, so each subfolder's photos are together.
    var photos: [URL] = []
    /// Lowercased "<folder>/<stem>" of photos with an XMP sidecar.
    var xmpStems: Set<String> = []
    /// Lowercased paths of raws with an edit sidecar.
    var editedPaths: Set<String> = []
    /// Whether `editedPaths` covers edits in XMP sidecars too (from the
    /// folder index, which has read them); a plain listing only knows which
    /// photos have an XMP.
    var xmpEditsKnown = false
    /// Every photo's rating, when the folder index knows them (unrated ones
    /// left out); nil means read them from the XMPs.
    var ratings: [URL: PhotoRating]?

    static func stemKey(_ raw: URL) -> String {
        (raw.deletingLastPathComponent().path + "/" + raw.deletingPathExtension().lastPathComponent).lowercased()
    }

    func hasXMP(_ raw: URL) -> Bool { xmpStems.contains(Self.stemKey(raw)) }
    /// Edits are in the XMP (or an older `.edit.json`); without the index,
    /// which XMP holds edits is only known by reading it.
    func hasEdits(_ raw: URL) -> Bool {
        editedPaths.contains(raw.path.lowercased()) || (!xmpEditsKnown && xmpStems.contains(Self.stemKey(raw)))
    }
}

enum FolderScan {
    /// Lists `root`, and every folder under it when `recursive`. Hidden
    /// files (`._` files, import temp files) and packages are skipped.
    /// Returns nil if cancelled.
    /// `found` is called now and then, off the main thread, with the photos
    /// found so far in listing order, so a slow disk shows them as they come.
    static func list(_ root: URL, recursive: Bool, extensions: Set<String>, cancel: CancelFlag,
                     found: (([URL]) -> Void)? = nil) -> FolderContents? {
        var options: FileManager.DirectoryEnumerationOptions = [.skipsHiddenFiles, .skipsPackageDescendants]
        if !recursive { options.insert(.skipsSubdirectoryDescendants) }
        guard let enumerator = FileManager.default.enumerator(
            at: root, includingPropertiesForKeys: [.isRegularFileKey, .fileSizeKey], options: options)
        else { return FolderContents() }

        var contents = FolderContents()
        var reported = Date()
        var reportedCount = 0
        // Each report sorts everything found so far and redraws the grid
        // with it, so in a big library reports space out as they grow
        // dearer: never more than a twentieth of the time goes on them.
        var reportEvery: TimeInterval = 0.25
        for case let url as URL in enumerator {
            if cancel.value { return nil }
            SlowIO.pause(fraction: 0.05)
            if let found, contents.photos.count != reportedCount, Date().timeIntervalSince(reported) > reportEvery {
                let start = Date()
                found(sorted(contents.photos))
                reported = Date()
                reportEvery = max(0.25, 20 * reported.timeIntervalSince(start), Double(contents.photos.count) / 4000)
                reportedCount = contents.photos.count
            }
            let name = url.lastPathComponent.lowercased()
            if name.hasSuffix(".edit.json") {
                contents.editedPaths.insert(String(url.path.dropLast(".edit.json".count)).lowercased())
                continue
            }
            let ext = url.pathExtension.lowercased()
            if ext == "xmp" {
                contents.xmpStems.insert(FolderContents.stemKey(url))
                continue
            }
            guard extensions.contains(ext) else { continue }
            let values = try? url.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey])
            guard values?.isRegularFile == true, (values?.fileSize ?? 0) > 0 else { continue }
            contents.photos.append(url)
        }
        contents.photos = sorted(PairedJPEG.withoutPaired(contents.photos))
        return contents
    }

    /// By folder, then by name as Finder sorts (DSC_9 before DSC_10).
    /// Each photo's folder and name are worked out once, not at every
    /// comparison: a library of tens of thousands sorts in a moment.
    static func sorted(_ photos: [URL]) -> [URL] {
        let keyed = photos.map { (folder: $0.deletingLastPathComponent().path, name: $0.lastPathComponent, url: $0) }
        return keyed.sorted { a, b in
            if a.folder != b.folder { return a.folder.localizedStandardCompare(b.folder) == .orderedAscending }
            return a.name.localizedStandardCompare(b.name) == .orderedAscending
        }.map(\.url)
    }
}

/// CROSSPROCESS_SLOW_IO=<milliseconds> makes every read from the photos'
/// disk that slow, to try the app as it would be on a NAS: each thumbnail
/// read from a raw, and a twentieth of that for each file the folder scan
/// passes. The disk cache is then left out, so nothing comes fast.
enum SlowIO {
    static let milliseconds = ProcessInfo.processInfo.environment["CROSSPROCESS_SLOW_IO"].flatMap(Double.init)
    static var isOn: Bool { milliseconds != nil }

    static func pause(fraction: Double = 1) {
        guard let milliseconds else { return }
        Thread.sleep(forTimeInterval: milliseconds * fraction / 1000)
    }
}
