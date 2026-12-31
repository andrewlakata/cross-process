import Foundation

/// The files that belong to a photo on disk, for moving it to the Trash:
/// the photo, a JPEG shot alongside a raw (the browser hides it, see
/// `PairedJPEG`), its XMP sidecar, and the edits file of older versions.
public enum PhotoFiles {
    /// Everything to move with `photos`. An XMP is named for the photo's
    /// stem, so it stays while another photo in its folder with that stem
    /// does (a raw kept beside a JPEG that goes, say). Only files that exist.
    public static func companions(of photos: [URL]) -> [URL] {
        // A virtual copy is no file of its own: never the original's.
        let photos = photos.filter { !$0.isVirtualCopy }
        let going = Set(photos.map { $0.standardizedFileURL })
        var result: [URL] = []
        var seen = Set<URL>()
        func add(_ url: URL) {
            let u = url.standardizedFileURL
            if seen.insert(u).inserted { result.append(u) }
        }
        let byFolder = Dictionary(grouping: going) { $0.deletingLastPathComponent() }
        for (folder, inFolder) in byFolder.sorted(by: { $0.key.path < $1.key.path }) {
            let names = (try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? []
            func stem(_ name: String) -> String { (name as NSString).deletingPathExtension.lowercased() }
            func ext(_ name: String) -> String { (name as NSString).pathExtension.lowercased() }
            let goingNames = Set(inFolder.map { $0.lastPathComponent })
            for photo in inFolder.sorted(by: { $0.path < $1.path }) {
                let name = photo.lastPathComponent
                guard names.contains(name) else { continue }
                add(photo)
                let s = stem(name)
                let isJPEG = PairedJPEG.extensions.contains(ext(name))
                // A raw's JPEG twin, which the browser lists as the raw.
                if !isJPEG {
                    for other in names where stem(other) == s && PairedJPEG.extensions.contains(ext(other)) {
                        add(folder.appendingPathComponent(other, isDirectory: false))
                    }
                }
                // The older edits file, named for the whole photo name.
                let legacy = name + ".edit.json"
                if names.contains(legacy) { add(folder.appendingPathComponent(legacy, isDirectory: false)) }
            }
            // XMPs: shared by every photo with the stem, so only when none stays.
            let stays = names.filter { n in
                !goingNames.contains(n) && ext(n) != "xmp" && !n.hasSuffix(".edit.json")
                    && !(PairedJPEG.extensions.contains(ext(n)) && inFolder.contains {
                        stem($0.lastPathComponent) == stem(n) && !PairedJPEG.extensions.contains(ext($0.lastPathComponent))
                    })
            }
            let keptStems = Set(stays.map(stem))
            let goingStems = Set(inFolder.map { stem($0.lastPathComponent) })
            for n in names where ext(n) == "xmp" && goingStems.contains(stem(n)) && !keptStems.contains(stem(n)) {
                add(folder.appendingPathComponent(n, isDirectory: false))
            }
        }
        return result
    }
}
