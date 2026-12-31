import Foundation

/// Which photos the most recent import brought in, kept so Last Import can
/// show exactly those. Stored with the app's support files, not in the
/// library, and replaced by each import that copies anything.
public struct ImportRecord: Codable, Sendable, Equatable {
    public var date: Date
    /// Full paths of the files copied, in the order they were copied.
    public var paths: [String]

    public init(date: Date = Date(), files: [URL]) {
        self.date = date
        paths = files.map { $0.standardizedFileURL.path }
    }

    public static var standardURL: URL {
        URL.applicationSupportDirectory.appendingPathComponent("cross-process/last-import.json")
    }

    /// nil when no import has been recorded.
    public static func load(from url: URL = standardURL) -> ImportRecord? {
        guard let data = try? Data(contentsOf: url) else { return nil }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return try? decoder.decode(ImportRecord.self, from: data)
    }

    public func save(to url: URL = standardURL) throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.prettyPrinted]
        try encoder.encode(self).write(to: url, options: .atomic)
    }
}
