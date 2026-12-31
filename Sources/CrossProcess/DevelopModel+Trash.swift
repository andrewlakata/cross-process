import AppKit
import Sidecar

/// Moving photos to the Trash, from a photo's right-click menu (that photo,
/// or the selection it's in), after asking. Each goes with its XMP sidecar, the JPEG shot beside
/// it and an older version's edits file (`PhotoFiles.companions`). Finder's
/// Put Back brings them back; the app's own undo can't, so its history is
/// cleared, as when another folder opens. On a volume with no Trash (a
/// network share) they're deleted instead, as Finder does there, after a
/// warning that says so. ⇧⌫ skips asking when all of them can come back
/// from the Trash.
extension DevelopModel {
    /// Asks, then moves `url` (and the photos selected with it) to the Trash,
    /// or deletes those on a volume without one. Virtual copies among them
    /// are removed, not trashed: the file is the original's. Trashing a
    /// photo takes its copies with it. Not `asking`, photos that all go to
    /// the Trash go at once; it still asks before deleting any for good.
    func confirmTrashing(for url: URL?, asking: Bool = true) {
        let picked = targets(for: url)
        guard !picked.isEmpty, !trashing else { return NSSound.beep() }
        let photos = picked.filter { !$0.isVirtualCopy }
        let trashed = Set(photos)
        let copies = picked.filter { $0.isVirtualCopy && !trashed.contains($0.originalPhoto) }
        if photos.isEmpty { return confirmRemovingCopies(copies) }
        let theirCopies = files.contains { $0.isVirtualCopy && trashed.contains($0.originalPhoto) }
        let noTrash = Self.volumesWithoutTrash(photos)
        let deleting = photos.filter { noTrash[Self.volume(of: $0)] != nil }
        if !asking, deleting.isEmpty, copies.isEmpty { return trash(photos) }
        let one = photos.count == 1
        let name = "\u{201C}\(photos[0].lastPathComponent)\u{201D}"
        let it = one ? "it" : "them"
        let alert = NSAlert()
        alert.alertStyle = .warning
        let permanence: String
        if deleting.isEmpty {
            alert.messageText = one ? "Move \(name) to the Trash?" : "Move \(photos.count.formatted()) photos to the Trash?"
            permanence = "This can't be undone here, but you can put \(it) back from the Trash in Finder."
        } else if deleting.count == photos.count {
            alert.messageText = one ? "Delete \(name) permanently?" : "Delete \(photos.count.formatted()) photos permanently?"
            permanence = Self.names(noTrash) + (noTrash.count == 1 ? " has" : " have")
                + " no Trash, so " + (one ? "it's" : "they're")
                + " deleted immediately. This can't be undone."
        } else {
            alert.messageText = "Delete \(photos.count.formatted()) photos?"
            let kept = photos.count - deleting.count
            permanence = (deleting.count == 1 ? "1 of them, on " : "\(deleting.count.formatted()) of them, on ")
                + Self.names(noTrash) + (deleting.count == 1 ? ", is" : ", are")
                + " deleted immediately and can't be recovered: "
                + (noTrash.count == 1 ? "that volume has" : "those volumes have") + " no Trash. "
                + (kept == 1 ? "The other goes to the Trash." : "The other \(kept.formatted()) go to the Trash.")
        }
        let goes = deleting.count == photos.count ? "are deleted too" : "go too"
        alert.informativeText = (album != nil
                ? (one ? "It goes from its folder on disk, not just this collection. "
                       : "They go from their folders on disk, not just this collection. ") : "")
            + (one ? "Its sidecar file, and any JPEG shot alongside it, \(goes). "
                   : "Their sidecar files, and any JPEGs shot alongside them, \(goes). ")
            + (theirCopies ? (one ? "Its virtual copies are removed. " : "Their virtual copies are removed. ") : "")
            + (copies.isEmpty ? "" : copies.count == 1 ? "The virtual copy selected is removed. "
                                     : "The \(copies.count) virtual copies selected are removed. ")
            + permanence
        let move = alert.addButton(withTitle: deleting.isEmpty ? "Move to Trash" : "Delete")
        move.hasDestructiveAction = true
        move.keyEquivalent = ""   // Return mustn't do it; Cancel keeps Esc
        alert.addButton(withTitle: "Cancel")
        let deleteIn = Set(deleting.map { $0.standardizedFileURL.deletingLastPathComponent() })
        let answer: (NSApplication.ModalResponse) -> Void = { [weak self] response in
            guard response == .alertFirstButtonReturn else { return }
            self?.removeVirtualCopies(copies)
            self?.trash(photos, deletingIn: deleteIn)
        }
        if let window = NSApp.keyWindow ?? NSApp.mainWindow {
            alert.beginSheetModal(for: window, completionHandler: answer)
        } else {
            answer(alert.runModal())
        }
    }

    /// The volume a file is on (the file itself, if that can't be read).
    nonisolated static func volume(of url: URL) -> URL {
        (try? url.resourceValues(forKeys: [.volumeURLKey]).volume) ?? url
    }

    /// The volumes among `photos`' that have no Trash, with their names.
    /// A volume has one if its Trash folder is there already, or if it's
    /// local: macOS makes one there on first use, on any disk format. A
    /// network share without one refuses (as Finder knows: it deletes
    /// there instead). One check a volume, not a photo.
    nonisolated static func volumesWithoutTrash(_ photos: [URL]) -> [URL: String] {
        var result: [URL: String] = [:], checked: Set<URL> = []
        // For trying the delete path without a network share.
        let noneHaveTrash = ProcessInfo.processInfo.environment["CROSSPROCESS_TEST_NO_TRASH"] == "1"
        for photo in photos {
            let volume = volume(of: photo)
            guard checked.insert(volume).inserted else { continue }
            let values = try? volume.resourceValues(forKeys: [.volumeIsLocalKey, .volumeLocalizedNameKey])
            if !noneHaveTrash {
                if values?.volumeIsLocal ?? true { continue }
                if (try? FileManager.default.url(for: .trashDirectory, in: .userDomainMask,
                                                  appropriateFor: photo, create: false)) != nil { continue }
            }
            result[volume] = values?.volumeLocalizedName ?? volume.lastPathComponent
        }
        return result
    }

    /// “A”, or “A” and “B”, sorted.
    private static func names(_ volumes: [URL: String]) -> String {
        let quoted = volumes.values.sorted().map { "\u{201C}\($0)\u{201D}" }
        return quoted.count <= 2 ? quoted.joined(separator: " and ")
            : quoted.dropLast().joined(separator: ", ") + " and " + quoted.last!
    }

    /// Moves `photos` and their companion files to the Trash; those in
    /// `deletingIn` (folders on a volume with no Trash) are deleted instead.
    private func trash(_ photos: [URL], deletingIn: Set<URL> = []) {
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
        let start = ContinuousClock.now
        sidecars.afterPendingWrites {
            Self.sidecarQueue.async {
                let files = PhotoFiles.companions(of: photos)
                var moved: [URL] = [], deleted: [URL] = [], failed: [(URL, String)] = []
                for file in files {
                    do {
                        if deletingIn.contains(file.deletingLastPathComponent()) {
                            try FileManager.default.removeItem(at: file)
                            deleted.append(file)
                        } else {
                            try FileManager.default.trashItem(at: file, resultingItemURL: nil)
                            moved.append(file)
                        }
                    } catch {
                        failed.append((file, error.localizedDescription))
                    }
                }
                Task { @MainActor in
                    self.finishTrashing(photos, moved: moved, deleted: deleted, failed: failed, permanent: !deletingIn.isEmpty, elapsed: ContinuousClock.now - start)
                }
            }
        }
    }

    private func finishTrashing(_ photos: [URL], moved: [URL], deleted: [URL], failed: [(URL, String)],
                                permanent: Bool, elapsed: Duration) {
        trashing = false
        let movedSet = Set(moved), deletedSet = Set(deleted)
        let toTrash = photos.filter { movedSet.contains($0.standardizedFileURL) }
        let erased = photos.filter { deletedSet.contains($0.standardizedFileURL) }
        let gone = toTrash + erased
        for url in gone {
            ratings[url] = nil
            edits[url] = nil
            savedEdits[url] = nil
        }
        // Out of the index only once they've gone: one that stays must still
        // be listed, and the folder's date won't have moved to say so.
        folderIndex.noteRemoved(gone)
        // In case a listing finished while they were moving.
        dropFromList(Set(gone))
        Self.log("moved \(toTrash.count) photos (\(moved.count) files) to the Trash and deleted \(erased.count) (\(deleted.count) files) in \(elapsed)")
        func count(_ n: Int) -> String { n == 1 ? "1 photo" : "\(n.formatted()) photos" }
        switch (toTrash.isEmpty, erased.isEmpty) {
        case (false, true): notify("Moved \(count(toTrash.count)) to the Trash")
        case (true, false): notify("Deleted \(count(erased.count))")
        case (false, false): notify("Moved \(count(toTrash.count)) to the Trash, deleted \(erased.count.formatted())")
        case (true, true): break
        }
        guard !failed.isEmpty else { return }
        // Show again whatever is still there.
        listFolder()
        let alert = NSAlert()
        alert.alertStyle = .warning
        let what = permanent ? "removed" : "moved to the Trash"
        alert.messageText = failed.count == 1 ? "1 file couldn't be \(what)"
            : "\(failed.count.formatted()) files couldn't be \(what)"
        alert.informativeText = failed.prefix(5).map { "\($0.0.lastPathComponent): \($0.1)" }.joined(separator: "\n")
            + (failed.count > 5 ? "\n…and \(failed.count - 5) more" : "")
        if let window = NSApp.keyWindow ?? NSApp.mainWindow { alert.beginSheetModal(for: window) } else { alert.runModal() }
    }
}
