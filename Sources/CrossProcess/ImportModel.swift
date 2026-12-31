import AppKit
import Foundation
import Import
import Observation
import Sidecar

/// State for the import sheet: where photos come from, which are new, where
/// they will go, and the copy in progress. Scanning, planning and copying
/// run off the main thread.
@MainActor @Observable
final class ImportModel {
    private static let settingsKey = "importSettings"
    private static let libraryKey = "libraryRoot"
    private static let backupKey = "backupRoot"

    private(set) var cards: [ImportSource] = []
    private(set) var cameras: [ImportSource] = []
    private(set) var folders: [ImportSource] = []
    var source: ImportSource? {
        didSet {
            guard source != oldValue else { return }
            // A camera isn't held while another source is open.
            if let old = oldValue, old.kind == .camera { cameraBrowser.close(old) }
            scan()
        }
    }
    /// Cameras over USB.
    private let cameraBrowser = CameraBrowser()
    /// Why the camera picked can't be read.
    private(set) var cameraProblem: String?

    private(set) var candidates: [ImportCandidate] = []
    private(set) var plan: [PlannedFile] = []
    /// Files the user wants; new files start checked.
    var checked: Set<URL> = []
    private(set) var scanning = false
    private(set) var planning = false
    /// The library's photos, for finding ones already imported under any
    /// name. Listed again on each scan and after each import.
    private var libraryIndex: LibraryIndex?

    var settings: ImportSettings {
        didSet {
            guard settings != oldValue else { return }
            save()
            // Turning JPEGs on or off changes which files there are.
            if settings.includeJPEGs != oldValue.includeJPEGs { scan() } else { replan() }
        }
    }
    /// The library: one root, normally on an external drive or NAS.
    var libraryRoot: URL? { didSet { save(); replan() } }
    /// Where the import's folders start: the library folder, or the folder
    /// it is in when it is named for a year (ImportPlanner.filingRoot).
    var filingRoot: URL? { libraryRoot.map { ImportPlanner.filingRoot(for: $0, settings: settings) } }

    /// A planned folder as the import window shows it.
    func displayFolder(_ folder: String) -> String {
        guard let library = libraryRoot, let filing = filingRoot else { return folder }
        return ImportPlanner.displayFolder(folder, library: library, filingRoot: filing)
    }
    var backupEnabled = false
    var backupRoot: URL? { didSet { save() } }

    private(set) var progress: ImportProgress?
    private(set) var summary: String?
    private(set) var importing = false
    private let cancel = CancelFlag()
    private var generation = 0
    private var observers: [NSObjectProtocol] = []

    init() {
        let defaults = UserDefaults.standard
        settings = defaults.data(forKey: Self.settingsKey)
            .flatMap { try? JSONDecoder().decode(ImportSettings.self, from: $0) } ?? ImportSettings()
        libraryRoot = defaults.string(forKey: Self.libraryKey).map { URL(fileURLWithPath: $0, isDirectory: true) }
        backupRoot = defaults.string(forKey: Self.backupKey).map { URL(fileURLWithPath: $0, isDirectory: true) }
        backupEnabled = backupRoot != nil
        refreshCards()
        cameraBrowser.onChange = { [weak self] in self?.refreshCameras() }
        cameraBrowser.start()
        let center = NSWorkspace.shared.notificationCenter
        for name in [NSWorkspace.didMountNotification, NSWorkspace.didUnmountNotification] {
            observers.append(center.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.refreshCards() }
            })
        }
    }

    private func save() {
        let defaults = UserDefaults.standard
        defaults.set(try? JSONEncoder().encode(settings), forKey: Self.settingsKey)
        defaults.set(libraryRoot?.path, forKey: Self.libraryKey)
        defaults.set(backupRoot?.path, forKey: Self.backupKey)
    }

    // MARK: - Sources

    func refreshCards() {
        cards = ImportSource.cards()
        if let source, source.kind == .card, !cards.contains(source) { self.source = nil }
        if source == nil { source = cards.first ?? cameras.first }
    }

    func refreshCameras() {
        cameras = cameraBrowser.sources
        if let source, source.kind == .camera, !cameras.contains(source) { self.source = nil }
        if source == nil { source = cards.first ?? cameras.first }
    }

    /// The import sheet opened: a camera picked last time is read again (its
    /// session closed with the sheet).
    func sheetOpened() {
        if source?.kind == .camera, !importing { scan() }
    }

    /// The import sheet closed: a camera's session closes with it.
    func sheetClosed() {
        cameraBrowser.closeAll()
    }

    /// A photo's thumbnail: the camera's, for a camera's photo.
    func thumbnail(for url: URL) async -> CGImage? {
        url.scheme == ImportSource.cameraScheme ? await cameraBrowser.thumbnail(url) : await Thumbnails.shared.image(for: url)
    }

    func chooseSourceFolder() {
        guard let url = choose(prompt: "Choose", message: "Choose a folder of photos to import from.") else { return }
        let folder = ImportSource(url: url, name: url.lastPathComponent, kind: .folder)
        if !folders.contains(folder) { folders.append(folder) }
        source = folder
    }

    func chooseLibrary() {
        if let url = choose(prompt: "Use as Library",
                            message: "Choose the library folder. Photos are filed inside it by date.") {
            libraryRoot = url
        }
    }

    func chooseBackup() {
        if let url = choose(prompt: "Use for Backup", message: "Choose a folder for the second copy, on another drive.") {
            backupRoot = url
            backupEnabled = true
        }
    }

    private func choose(prompt: String, message: String) -> URL? {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.canCreateDirectories = true
        panel.prompt = prompt
        panel.message = message
        return panel.runModal() == .OK ? panel.url : nil
    }

    // MARK: - Scanning and planning

    func rescan() { scan() }

    private func scan() {
        generation += 1
        let generation = generation
        candidates = []
        plan = []
        checked = []
        summary = nil
        libraryIndex = nil
        cameraProblem = nil
        guard let source else { return }
        scanning = true
        let includeJPEGs = settings.includeJPEGs
        if source.kind == .camera {
            cameraBrowser.photos(of: source, includeJPEGs: includeJPEGs) { [weak self] found in
                guard let self, generation == self.generation else { return }
                self.scanning = false
                if found == nil {
                    let id = source.url.host ?? ""
                    self.cameraProblem = self.cameraBrowser.problems[id].map { "\(source.name) can't be read: \($0)" }
                        ?? "\(source.name) can't be read. Make sure it's on and not in use by another app."
                }
                self.candidates = found ?? []
                self.replan(resetChecks: true)
            }
            return
        }
        Task.detached(priority: .userInitiated) {
            let found = ImportScanner.scan(source.url, includeJPEGs: includeJPEGs)
            await MainActor.run {
                guard generation == self.generation else { return }
                self.scanning = false
                self.candidates = found
                self.replan(resetChecks: true)
            }
        }
    }

    private func replan(resetChecks: Bool = false) {
        guard !candidates.isEmpty else { plan = []; return }
        generation += 1
        let generation = generation
        let candidates = candidates, settings = settings, root = filingRoot
        let previouslyUnchecked = Set(plan.map(\.id)).subtracting(checked)
        let known = libraryIndex.flatMap { $0.root == root?.standardizedFileURL ? $0 : nil }
        let camera = cameraBrowser
        planning = true
        Task.detached(priority: .userInitiated) {
            // Lists the library once; then only photos the size of one on
            // the card are opened, to compare.
            let index = known ?? root.map { LibraryIndex(root: $0) }
            // Sizes of files already in the library: one stat per name, so
            // this stays off the main thread for a NAS.
            let planned = ImportPlanner.plan(candidates, settings: settings) { relative in
                guard let root else { return nil }
                let attributes = try? FileManager.default.attributesOfItem(atPath: root.appendingPathComponent(relative, isDirectory: false).path)
                return (attributes?[.size] as? NSNumber)?.int64Value
            } existingCopy: { candidate in
                // A camera's photo is compared by reading those bytes from the camera.
                index?.copy(of: candidate, ends: candidate.source.scheme == ImportSource.cameraScheme
                            ? { camera.ends(of: $0) } : nil)
            }
            await MainActor.run {
                guard generation == self.generation else { return }
                self.planning = false
                if root == self.filingRoot { self.libraryIndex = index }
                self.plan = planned
                let fresh = planned.filter { $0.status == .new }.map(\.id)
                self.checked = Set(fresh).subtracting(resetChecks ? [] : previouslyUnchecked)
            }
        }
    }

    // MARK: - Summary of the plan

    var newCount: Int { plan.count { $0.status == .new } }
    var alreadyCount: Int { plan.count { $0.status == .alreadyImported } }
    var selected: [PlannedFile] { plan.filter { $0.status == .new && checked.contains($0.id) } }
    var selectedBytes: Int64 { selected.reduce(0) { $0 + $1.candidate.size } }

    /// The plan grouped by destination folder, newest first.
    var groups: [(folder: String, files: [PlannedFile])] {
        Dictionary(grouping: plan, by: \.folder)
            .map { ($0.key, $0.value) }
            .sorted { $0.folder > $1.folder }
    }

    func checkAll() { checked = Set(plan.filter { $0.status == .new }.map(\.id)) }
    func uncheckAll() { checked = [] }

    func toggle(_ file: PlannedFile) {
        guard file.status == .new else { return }
        if checked.contains(file.id) { checked.remove(file.id) } else { checked.insert(file.id) }
    }

    /// What the current templates make of a typical file: the first one
    /// found, or a made-up one taken now.
    var example: (folder: String, from: String, to: String) {
        let candidate = plan.first?.candidate
            ?? ImportCandidate(source: URL(fileURLWithPath: "/DCIM/DSC_1902.NEF"), size: 1,
                               captureTime: CaptureTime(Date()), fileTime: CaptureTime(Date()), isRaw: true)
        let planned = ImportPlanner.plan([candidate], settings: settings, existingSize: { _ in nil })[0]
        return (planned.folder, candidate.source.lastPathComponent, planned.name)
    }

    // MARK: - Copying

    var canImport: Bool {
        !importing && !scanning && !planning && libraryRoot != nil && !selected.isEmpty
            && (!backupEnabled || backupRoot != nil)
    }

    /// Copies the checked files, then calls `done` with the newest folder
    /// that received photos and the folders to show in the sidebar: the
    /// library folder, and any year folder made beside it.
    func start(done: @escaping @MainActor (URL?, [URL]) -> Void) {
        guard canImport, let root = filingRoot, let library = libraryRoot else { return }
        let files = selected
        let backup = backupEnabled ? backupRoot : nil
        // A camera's photos come down into a temporary folder first, then are
        // copied and checked as any other.
        let camera = source?.kind == .camera ? cameraBrowser : nil
        let staging = FileManager.default.temporaryDirectory
            .appendingPathComponent("cross-process-camera-\(UUID().uuidString)", isDirectory: true)
        var fetch: (@Sendable (ImportCandidate) throws -> URL)?
        if let camera {
            fetch = { @Sendable candidate in
                try FileManager.default.createDirectory(at: staging, withIntermediateDirectories: true)
                return try camera.download(candidate, into: staging)
            }
        }
        let fetchFromCamera = fetch
        let cancel = cancel
        cancel.value = false
        importing = true
        summary = nil
        let started = Date()
        Task.detached(priority: .userInitiated) {
            let outcomes = ImportCopier.run(files, libraryRoot: root, backupRoot: backup, fetch: fetchFromCamera, progress: { p in
                Task { @MainActor in self.progress = p }
            }, isCancelled: { cancel.value })
            try? FileManager.default.removeItem(at: staging)
            await MainActor.run {
                self.finish(files, outcomes: outcomes, root: root, library: library,
                            seconds: -started.timeIntervalSinceNow, done: done)
            }
        }
    }

    func cancelImport() { cancel.value = true }

    private func finish(_ files: [PlannedFile], outcomes: [URL: ImportOutcome], root: URL, library: URL,
                        seconds: Double, done: @MainActor (URL?, [URL]) -> Void) {
        importing = false
        progress = nil
        let imported = files.filter { outcomes[$0.id] == .imported }
        let failed = files.compactMap { f -> String? in
            if case .failed(let why) = outcomes[f.id] { return "\(f.candidate.source.lastPathComponent): \(why)" }
            return nil
        }
        let notCopied = files.count - imported.count - failed.count
        let bytes = imported.reduce(Int64(0)) { $0 + $1.candidate.size }
        var parts = ["Imported \(imported.count) of \(files.count)"]
        if bytes > 0 {
            parts.append(ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)
                         + String(format: " at %.0f MB/s", Double(bytes) / 1e6 / max(seconds, 0.001)))
        }
        if notCopied > 0 { parts.append("\(notCopied) not copied (cancelled)") }
        if !failed.isEmpty { parts.append("\(failed.count) failed: " + failed.prefix(3).joined(separator: "; ")) }
        summary = parts.joined(separator: " · ")
        if !imported.isEmpty {
            // For the Last Import smart collection.
            let copied = imported.map { root.appendingPathComponent($0.relativePath, isDirectory: false) }
            do { try ImportRecord(files: copied).save() } catch { DevelopModel.log("import record not saved: \(error)") }
        }
        let newest = imported.map(\.folder).max().map { root.appendingPathComponent($0, isDirectory: true) }
        // Another year's photos went into a year folder beside the library folder.
        var sidebar = [library]
        if root.standardizedFileURL != library.standardizedFileURL {
            let years = Set(imported.compactMap { $0.folder.split(separator: "/").first.map(String.init) })
            for year in years.sorted() where year != library.lastPathComponent {
                sidebar.append(root.appendingPathComponent(year, isDirectory: true))
            }
        }
        libraryIndex = nil
        replan()   // what was copied is now in the library
        done(newest, sidebar)
    }
}

/// A flag the copier polls between files.
final class CancelFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var flag = false
    var value: Bool {
        get { lock.withLock { flag } }
        set { lock.withLock { flag = newValue } }
    }
}
