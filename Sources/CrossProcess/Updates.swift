import Foundation
import Observation
import Sparkle
import SwiftUI

/// Updates through Sparkle: the feed is appcast.xml on the repository's main
/// branch (`SUFeedURL` in the Info.plist build_app.sh writes), each update a
/// DMG signed with the key whose public half is `SUPublicEDKey`. Sparkle
/// checks once a day on its own and offers what it finds in its own window.
///
/// Only the app bundle updates: run from the command line (`swift run`) there
/// is no feed, so there's nothing to check and the menu item stays disabled.
@MainActor @Observable final class AppUpdater {
    static let shared = AppUpdater()

    /// Whether Check for Updates… can run now (not while a check is going).
    private(set) var canCheck = false
    /// When Sparkle last looked, by itself or asked.
    private(set) var lastChecked: Date?
    /// Sparkle's daily check, the switch in Settings.
    var checksAutomatically: Bool {
        get { access(keyPath: \.checksAutomatically); return updater?.automaticallyChecksForUpdates ?? false }
        set {
            withMutation(keyPath: \.checksAutomatically) { updater?.automaticallyChecksForUpdates = newValue }
        }
    }
    var isAvailable: Bool { controller != nil }

    @ObservationIgnored private let controller: SPUStandardUpdaterController?
    @ObservationIgnored private var observations: [NSKeyValueObservation] = []
    private var updater: SPUUpdater? { controller?.updater }

    private init() {
        let info = Bundle.main.infoDictionary ?? [:]
        guard Bundle.main.bundleURL.pathExtension == "app", info["SUFeedURL"] != nil, info["SUPublicEDKey"] != nil
        else { controller = nil; return }
        controller = SPUStandardUpdaterController(startingUpdater: true, updaterDelegate: nil, userDriverDelegate: nil)
        guard let updater = controller?.updater else { return }
        // Sparkle changes these on the main thread.
        observations = [
            updater.observe(\.canCheckForUpdates, options: [.initial, .new]) { [weak self] _, change in
                let can = change.newValue ?? false
                MainActor.assumeIsolated { self?.canCheck = can }
            },
            updater.observe(\.lastUpdateCheckDate, options: [.initial, .new]) { [weak self] _, change in
                let date = change.newValue ?? nil
                MainActor.assumeIsolated { self?.lastChecked = date }
            },
        ]
    }

    func checkForUpdates() { controller?.checkForUpdates(nil) }

    /// The installed version, "0.1.0 (1)".
    static var installedVersion: String {
        let info = Bundle.main.infoDictionary ?? [:]
        let version = info["CFBundleShortVersionString"] as? String ?? "development"
        return (info["CFBundleVersion"] as? String).map { "\(version) (\($0))" } ?? version
    }
}

/// Check for Updates…, under About in the app menu (the File menu has it too).
struct UpdateCommands: Commands {
    let updater: AppUpdater

    var body: some Commands {
        CommandGroup(after: .appInfo) {
            UpdateMenuItem(updater: updater)
        }
    }
}

struct UpdateMenuItem: View {
    let updater: AppUpdater

    var body: some View {
        Button("Check for Updates…") { updater.checkForUpdates() }
            .disabled(!updater.canCheck)
    }
}
