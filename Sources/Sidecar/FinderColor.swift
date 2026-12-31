import Darwin
import Foundation

/// Finder's colour tags, as Finder sets them on a file or folder: a tag such
/// as "Red", stored with its colour number, so a colour shows the same here,
/// in Finder and in any other app that reads tags.
public enum FinderColor: Int, CaseIterable, Sendable, Identifiable {
    case none = 0, gray, green, purple, blue, yellow, red, orange

    public var id: Int { rawValue }

    /// In Finder's order.
    public static let choices: [FinderColor] = [.red, .orange, .yellow, .green, .blue, .purple, .gray]

    /// The tag's standard name.
    public var name: String {
        switch self {
        case .none: "None"
        case .gray: "Gray"
        case .green: "Green"
        case .purple: "Purple"
        case .blue: "Blue"
        case .yellow: "Yellow"
        case .red: "Red"
        case .orange: "Orange"
        }
    }

    /// The colour Finder shows for an item, or `.none`: its last colour tag,
    /// by the number stored with it (a renamed tag keeps its colour), else the
    /// older Finder label.
    public static func of(_ url: URL) -> FinderColor {
        if let tagged = storedTags(of: url).last(where: { $0.color > 0 }) {
            return FinderColor(rawValue: tagged.color) ?? .none
        }
        var u = url
        u.removeCachedResourceValue(forKey: .labelNumberKey)
        let number = (try? u.resourceValues(forKeys: [.labelNumberKey]))?.labelNumber ?? 0
        return FinderColor(rawValue: number) ?? .none
    }

    /// Gives the item this colour (none takes it off), replacing any other
    /// colour tag, renamed ones included, and keeping every other tag.
    public static func set(_ color: FinderColor, on url: URL) throws {
        let kept = storedTags(of: url).filter { $0.color == 0 }.map(\.name)
        let tags = color == .none ? kept : kept + [color.name]
        try (url as NSURL).setResourceValue(tags, forKey: .tagNamesKey)
        // An older Finder label (from before tags) would still show.
        if color == .none { try (url as NSURL).setResourceValue(0, forKey: .labelNumberKey) }
    }

    /// The tags as stored on disk: "Red\n6" is the tag Red with colour 6.
    /// The colour isn't in the tag names the system API gives.
    static func storedTags(of url: URL) -> [(name: String, color: Int)] {
        let attribute = "com.apple.metadata:_kMDItemUserTags"
        let size = getxattr(url.path, attribute, nil, 0, 0, 0)
        guard size > 0 else { return [] }
        var data = Data(count: size)
        let read = data.withUnsafeMutableBytes { getxattr(url.path, attribute, $0.baseAddress, size, 0, 0) }
        guard read == size,
              let list = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String]
        else { return [] }
        return list.map { entry in
            let parts = entry.split(separator: "\n", maxSplits: 1, omittingEmptySubsequences: false)
            return (String(parts[0]), parts.count > 1 ? Int(parts[1]) ?? 0 : 0)
        }
    }
}
