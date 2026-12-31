import Foundation

/// The folders at the top of the sidebar. None is inside another: a folder
/// already inside one is just opened, and a folder holding some takes their
/// place (the first one's), so nothing shows twice.
public enum SidebarRoots {
    /// The roots after adding `folder`.
    public static func adding(_ folder: URL, to roots: [URL]) -> [URL] {
        let folder = folder.standardizedFileURL
        if roots.contains(where: { contains($0, folder) }) { return roots }
        let absorbed = roots.indices.filter { contains(folder, roots[$0]) }
        var out = roots
        for i in absorbed.reversed() { out.remove(at: i) }
        out.insert(folder, at: absorbed.first ?? out.count)
        return out
    }

    /// Whether `inner` is `outer` or inside it.
    public static func contains(_ outer: URL, _ inner: URL) -> Bool {
        let o = outer.standardizedFileURL.path, i = inner.standardizedFileURL.path
        return i == o || i.hasPrefix(o == "/" ? "/" : o + "/")
    }
}
