import AppKit
import Sidecar

/// Moving photos to the Trash, from a photo's right-click menu (that photo,
/// or the selection it's in), after asking. Each goes with its XMP sidecar, the JPEG shot beside
/// it and an older version's edits file (`PhotoFiles.companions`). Finder's
/// Put Back brings them back; the app's own undo can't, so its history is
/// cleared, as when another folder opens.
extension DevelopModel {
    /// Asks, then moves `url` (and the photos selected with it) to the Trash.
    /// Virtual copies among them are removed, not trashed: the file is the
    /// original's. Trashing a photo takes its copies with it.
    func confirmTrashing(for url: URL?) {
        let picked = targets(for: url)
        guard !picked.isEmpty, !trashing else { return NSSound.beep() }
        let photos = picked.filter { !$0.isVirtualCopy }
        let trashed = Set(photos)
        let copies = picked.filter { $0.isVirtualCopy && !trashed.contains($0.originalPhoto) }
        if photos.isEmpty { return confirmRemovingCopies(copies) }
        let theirCopies = files.contains { $0.isVirtualCopy && trashed.contains($0.originalPhoto) }
        let one = photos.count == 1
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = one
            ? "Move \u{201C}\(photos[0].lastPathComponent)\u{201D} to the Trash?"
            : "Move \(photos.count.formatted()) photos to the Trash?"
        alert.informativeText = (album != nil
                ? (one ? "It goes from its folder on disk, not just this collection. "
                       : "They go from their folders on disk, not just this collection. ") : "")
            + (one ? "Its sidecar file, and any JPEG shot alongside it, go too. "
                   : "Their sidecar files, and any JPEGs shot alongside them, go too. ")
            + (theirCopies ? (one ? "Its virtual copies are removed. " : "Their virtual copies are removed. ") : "")
            + (copies.isEmpty ? "" : copies.count == 1 ? "The virtual copy selected is removed. "
                                     : "The \(copies.count) virtual copies selected are removed. ")
            + "This can't be undone here, but you can put "
            + (one ? "it" : "them") + " back from the Trash in Finder."
        let move = alert.addButton(withTitle: "Move to Trash")
        move.hasDestructiveAction = true
        move.keyEquivalent = ""   // Return mustn't do it; Cancel keeps Esc
        alert.addButton(withTitle: "Cancel")
        let answer: (NSApplication.ModalResponse) -> Void = { [weak self] response in
            guard response == .alertFirstButtonReturn else { return }
            self?.removeVirtualCopies(copies)
            self?.trash(photos)
        }
        if let window = NSApp.keyWindow ?? NSApp.mainWindow {
            alert.beginSheetModal(for: window, completionHandler: answer)
        } else {
            answer(alert.runModal())
        }
    }

    private func trash(_ photos: [URL]) {
        // Never a copy's: its file is the original's.
        let photos = photos.filter { !$0.isVirtualCopy }
        guard !photos.isEmpty else { return }
        trashing = true
        clearHistory()
        let going = Set(photos)
        let theirCopies = files.filter { $0.isVirtualCopy && going.contains($0.originalPhoto) }
        for photo in photos { virtualCopies[photo] = nil }
        // Off the list first: leaving the open photo saves its edits, which
        // must land before the sidecar goes, not after (that would leave a
        // new XMP behind).
        dropFromList(going.union(theirCopies))
        folderIndex.noteRemoved(photos)
        let start = ContinuousClock.now
        sidecars.afterPendingWrites {
            Self.sidecarQueue.async {
                let files = PhotoFiles.companions(of: photos)
                var moved: [URL] = [], failed: [(URL, String)] = []
                for file in files {
                    do {
                        try FileManager.default.trashItem(at: file, resultingItemURL: nil)
                        moved.append(file)
                    } catch {
                        failed.append((file, error.localizedDescription))
                    }
                }
                Task { @MainActor in
                    self.finishTrashing(photos, moved: moved, failed: failed, elapsed: ContinuousClock.now - start)
                }
            }
        }
    }

    private func finishTrashing(_ photos: [URL], moved: [URL], failed: [(URL, String)], elapsed: Duration) {
        trashing = false
        let movedSet = Set(moved)
        let gone = photos.filter { movedSet.contains($0.standardizedFileURL) }
        for url in gone {
            ratings[url] = nil
            edits[url] = nil
            savedEdits[url] = nil
        }
        // In case a listing finished while they were moving.
        dropFromList(Set(gone))
        Self.log("moved \(gone.count) photo\(gone.count == 1 ? "" : "s") (\(moved.count) files) to the Trash in \(elapsed)")
        if !gone.isEmpty {
            notify(gone.count == 1 ? "Moved 1 photo to the Trash" : "Moved \(gone.count.formatted()) photos to the Trash")
        }
        guard !failed.isEmpty else { return }
        // Show again whatever is still there.
        listFolder()
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = failed.count == 1 ? "1 file couldn't be moved to the Trash"
            : "\(failed.count.formatted()) files couldn't be moved to the Trash"
        alert.informativeText = failed.prefix(5).map { "\($0.0.lastPathComponent): \($0.1)" }.joined(separator: "\n")
            + (failed.count > 5 ? "\n…and \(failed.count - 5) more" : "")
        if let window = NSApp.keyWindow ?? NSApp.mainWindow { alert.beginSheetModal(for: window) } else { alert.runModal() }
    }
}
