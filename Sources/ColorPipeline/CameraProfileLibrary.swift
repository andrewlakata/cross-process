import Foundation

/// The camera matching profiles installed on this Mac by Lightroom or
/// Camera Raw (Adobe's "Camera Standard", "Camera Vivid", … for each camera),
/// found where they are installed and read from there when chosen.
public struct CameraProfileLibrary: Sendable {
    public struct Entry: Equatable, Hashable, Sendable, Identifiable {
        /// As Lightroom lists it, e.g. "Camera Standard".
        public var name: String
        public var url: URL
        public var id: String { url.path }
    }

    /// Folders of per-camera folders of .dcp files.
    public var roots: [URL]

    public init(roots: [URL]) { self.roots = roots }

    public static let installed = CameraProfileLibrary(roots: [
        URL(fileURLWithPath: "/Library/Application Support/Adobe/CameraRaw/CameraProfiles/Camera", isDirectory: true),
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/Adobe/CameraRaw/CameraProfiles/Camera", isDirectory: true),
    ])

    /// The profiles for a camera, in Lightroom's order: colour first
    /// (Standard, Neutral, Vivid, …), then monochrome. Where a profile has a
    /// newer "v2", only that is listed; HDR variants are left out.
    public func profiles(make: String, model: String) -> [Entry] {
        let wanted = Set([Self.key("\(make) \(model)"), Self.key(model)])
        let fm = FileManager.default
        var found: [Entry] = []
        for root in roots {
            guard let cameras = try? fm.contentsOfDirectory(atPath: root.path) else { continue }
            for camera in cameras where wanted.contains(Self.key(camera)) {
                let folder = root.appendingPathComponent(camera, isDirectory: true)
                guard let files = try? fm.contentsOfDirectory(atPath: folder.path) else { continue }
                for file in files where file.lowercased().hasSuffix(".dcp") {
                    var name = String(file.dropLast(4))
                    if name.lowercased().hasPrefix(camera.lowercased() + " ") { name = String(name.dropFirst(camera.count + 1)) }
                    found.append(Entry(name: name, url: folder.appendingPathComponent(file)))
                }
            }
        }
        let names = Set(found.map(\.name))
        found.removeAll { names.contains($0.name + " v2") || $0.name.contains("HDR") }
        var seen = Set<String>()
        found = found.filter { seen.insert($0.name).inserted }
        return found.sorted { (Self.rank($0.name), $0.name) < (Self.rank($1.name), $1.name) }
    }

    /// A profile's counterpart among another camera's: the same name (a
    /// "v2" counts as the same), else Camera Monochrome for a monochrome
    /// profile, else Camera Standard; nil if the camera has none of these.
    public static func counterpart(of name: String, in entries: [Entry]) -> Entry? {
        func base(_ n: String) -> String { key(n).replacingOccurrences(of: " v2", with: "") }
        if let same = entries.first(where: { $0.name == name }) ?? entries.first(where: { base($0.name) == base(name) }) {
            return same
        }
        if base(name).contains("monochrome"), let mono = entries.first(where: { base($0.name) == "camera monochrome" }) {
            return mono
        }
        return entries.first { base($0.name) == "camera standard" }
    }

    /// "NIKON Z f", "Nikon Z f" and "Nikon  Z f" alike.
    static func key(_ s: String) -> String {
        s.lowercased().split(whereSeparator: \.isWhitespace).joined(separator: " ")
    }

    static let order = ["standard", "neutral", "vivid", "flat", "portrait", "rich tone portrait", "landscape",
                        "flexible color", "monochrome"]

    static func rank(_ name: String) -> Int {
        let n = name.lowercased().replacingOccurrences(of: "camera ", with: "").replacingOccurrences(of: " v2", with: "")
        if n.contains("monochrome") { return order.count + (n == "monochrome" ? 0 : 1) }
        return order.firstIndex(of: n) ?? order.count - 1
    }
}
