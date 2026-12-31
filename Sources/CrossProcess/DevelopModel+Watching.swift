import Foundation
import Sidecar

/// The sidebar's folders, watched for changes made on this Mac (FSEvents):
/// photos copied in by Finder or another app, a rating or edits written by
/// another app. The open folder's grid follows at once; the sidebar's
/// counts with the next folder check. Changes another computer makes on a
/// network volume aren't reported; switching back to the app checks the
/// open folder for those.
extension DevelopModel {
    static let watchSettle = Duration.seconds(1)

    /// Watches the sidebar's folders (again, after they change).
    func watchFolders() {
        if folderWatcher == nil {
            folderWatcher = FolderWatcher { [weak self] paths in
                MainActor.assumeIsolated { self?.foldersChanged(paths) }
            }
        }
        folderWatcher?.watch(roots)
    }

    private func foldersChanged(_ paths: [String]) {
        let shown = paths.filter(FolderWatcher.isVisible)
        guard !shown.isEmpty else { return }
        pendingFolderChanges.append(contentsOf: shown)
        // A copy of many photos is many events: wait for them to settle.
        folderChangeTask?.cancel()
        folderChangeTask = Task { [weak self] in
            try? await Task.sleep(for: Self.watchSettle)
            guard !Task.isCancelled else { return }
            self?.applyFolderChanges()
        }
    }

    private func applyFolderChanges() {
        let paths = pendingFolderChanges
        pendingFolderChanges = []
        guard !paths.isEmpty else { return }
        if let open = folder {
            let base = open.resolvingSymlinksInPath().path
            if paths.contains(where: { FolderWatcher.path($0, isIn: base, recursive: includeSubfolders) }) {
                Self.log("watch: \(open.lastPathComponent) changed on disk")
                recheckOpen()
            }
        }
        checkFolders()
    }

    /// Checks the open folder against the disk and updates the grid.
    func recheckOpen() {
        guard let open = folder, !isListing else { return }
        recheckOpenFolder(open, recursive: includeSubfolders, generation: listGeneration)
    }
}
