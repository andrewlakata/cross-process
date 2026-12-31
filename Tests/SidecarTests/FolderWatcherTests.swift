import Foundation
import Sidecar
import Testing

/// The folder watch: changes by another process are reported; paths are
/// matched to the open folder.
@Suite struct FolderWatcherTests {
    @Test func aFileAddedByAnotherProcessIsReported() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("cp-watch-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let seen = Seen()
        let watcher = FolderWatcher(latency: 0.1, queue: DispatchQueue(label: "watch-test")) { seen.add($0) }
        watcher.watch([dir])
        defer { watcher.stop() }
        try await Task.sleep(for: .milliseconds(300))
        // Another process: the app's own writes are left out.
        let touch = Process()
        touch.executableURL = URL(fileURLWithPath: "/usr/bin/touch")
        touch.arguments = [dir.appendingPathComponent("DSC_1.NEF").path]
        try touch.run()
        touch.waitUntilExit()
        for _ in 0..<50 where !seen.paths.contains(where: { $0.hasSuffix("/DSC_1.NEF") }) {
            try await Task.sleep(for: .milliseconds(100))
        }
        #expect(seen.paths.contains { $0.hasSuffix("/DSC_1.NEF") })
    }

    @Test func pathsAreMatchedToTheOpenFolder() {
        let folder = "/Volumes/Photos/2026/2026-12"
        #expect(FolderWatcher.path("/Volumes/Photos/2026/2026-12/DSC_1.NEF", isIn: folder, recursive: false))
        #expect(FolderWatcher.path("/volumes/photos/2026/2026-12/dsc_1.xmp", isIn: folder, recursive: false))
        #expect(!FolderWatcher.path("/Volumes/Photos/2026/2026-12/28/DSC_1.NEF", isIn: folder, recursive: false))
        #expect(FolderWatcher.path("/Volumes/Photos/2026/2026-12/28/DSC_1.NEF", isIn: folder, recursive: true))
        #expect(!FolderWatcher.path("/Volumes/Photos/2026/2026-120/DSC_1.NEF", isIn: folder, recursive: true))
        #expect(FolderWatcher.path(folder, isIn: folder, recursive: false))
        #expect(!FolderWatcher.isVisible("/Volumes/Photos/2026/.DSC_1.NEF.importing"))
        #expect(!FolderWatcher.isVisible("/Volumes/Photos/2026/.DS_Store"))
        #expect(FolderWatcher.isVisible("/Volumes/Photos/2026/DSC_1.NEF"))
    }
}

private final class Seen: @unchecked Sendable {
    private let lock = NSLock()
    private var list: [String] = []
    func add(_ paths: [String]) { lock.withLock { list += paths } }
    var paths: [String] { lock.withLock { list } }
}
