import Foundation

/// Settings from before the app's bundle ID changed (they're kept under the
/// ID), copied over once, the first time the app runs under its new ID:
/// the sidebar's folders, the library, import and export settings. The old
/// settings file is left where it is. Settings already set under the new ID
/// win. Runs only as the real app, not under a test ID or `swift run`.
enum SettingsMigration {
    static let bundleID = "app.crossprocess.crossprocess"
    static let previousIDs = ["org.cross-process.preview"]
    private static let doneKey = "settingsMigrated"

    static func run(_ defaults: UserDefaults = .standard, bundleID current: String? = Bundle.main.bundleIdentifier) {
        guard current == bundleID, !defaults.bool(forKey: doneKey) else { return }
        defer { defaults.set(true, forKey: doneKey) }
        for id in previousIDs {
            guard let old = defaults.persistentDomain(forName: id), !old.isEmpty else { continue }
            var copied = 0
            for (key, value) in old where defaults.object(forKey: key) == nil {
                defaults.set(value, forKey: key)
                copied += 1
            }
            DevelopModel.log("settings: copied \(copied) from \(id)")
            return
        }
    }
}
