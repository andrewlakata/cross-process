import AppKit
import Sidecar

/// Virtual copies: more versions of a photo, each with its own edits, shown
/// beside it in the grid and the film strip. Their edits are in the
/// photo's own sidecar, so they travel with it; the rating, flag and
/// description are the photo's, shared. Removing a copy never touches the
/// photo's file.
extension DevelopModel {
    /// Puts each photo's virtual copies right after it, in a folder; drops
    /// copies that are gone.
    func withVirtualCopies(_ list: [URL]) -> [URL] {
        guard folder != nil else { return list }
        guard !virtualCopies.isEmpty || list.contains(where: \.isVirtualCopy) else { return list }
        var out: [URL] = []
        out.reserveCapacity(list.count)
        for url in list where !url.isVirtualCopy {
            out.append(url)
            for number in virtualCopies[url] ?? [] { out.append(url.virtualCopy(number)) }
        }
        return out
    }

    /// After the folder's sidecars are read: their virtual copies, with
    /// their edits, into the list.
    func noteVirtualCopies(_ documents: [URL: EditDocument], of urls: [URL]) {
        for url in urls where !url.isVirtualCopy && documents[url] == nil { virtualCopies[url] = nil }
        for (url, document) in documents where !url.isVirtualCopy {
            let numbers = document.copyNumbers
            virtualCopies[url] = numbers.isEmpty ? nil : numbers
            for number in numbers {
                guard let settings = document.settings(ofCopy: number) else { continue }
                let copy = url.virtualCopy(number)
                let loaded = PhotoEdits(sidecar: settings, looks: lookCache, defaultLook: defaultLook(for: copy),
                                        defaultLens: defaultLens(for: copy))
                noteLookFollowsDefault(copy, settings)
                savedEdits[copy] = loaded
                if edits[copy] == nil { edits[copy] = loaded }
            }
        }
        placeVirtualCopies()
    }

    /// Makes a virtual copy of `target` (or of each photo selected with it),
    /// with its edits as they are now. A single new copy is selected.
    func createVirtualCopies(for target: URL? = nil) {
        let photos = targets(for: target)
        guard !photos.isEmpty else { return NSSound.beep() }
        // The open photo's latest edits land first: the copy starts from them.
        if let open = selection { saveEdits(for: open) }
        for url in photos {
            let original = url.originalPhoto
            let source = url == selection ? currentEdits : editsOf(url)
            let settings = source.sidecarSettings(for: url, defaultLook: defaultLook(for: url), defaultLens: defaultLens(for: url))
            sidecars.addCopy(settings, of: original) { result in
                Task { @MainActor in
                    switch result {
                    case .success(let number):
                        self.addedVirtualCopy(number, of: original, settings: settings, select: photos.count == 1)
                    case .failure(let error):
                        self.sidecarNotice = "Could not make a virtual copy of \(original.lastPathComponent): \(error)"
                    }
                }
            }
        }
    }

    private func addedVirtualCopy(_ number: Int, of original: URL, settings: EditSettings, select: Bool) {
        let copy = original.virtualCopy(number)
        let loaded = PhotoEdits(sidecar: settings, looks: lookCache, defaultLook: defaultLook(for: copy),
                                defaultLens: defaultLens(for: copy))
        noteLookFollowsDefault(copy, settings)
        savedEdits[copy] = loaded
        edits[copy] = loaded
        if !(virtualCopies[original] ?? []).contains(number) { virtualCopies[original, default: []].append(number) }
        folderIndex.noteEdits(of: original, edited: true)
        folderIndex.noteXMP(of: original)
        Self.log("made virtual copy \(number) of \(original.lastPathComponent)")
        if folder == nil {
            // Made in a collection: it joins it, right after its photo.
            guard let open = album, let c = albums.find(open), files.contains(where: { $0.originalPhoto == original }) else {
                notify("Made \(copy.photoName). It shows in the photo's folder.")
                return
            }
            albums.add([copy], to: open)
            saveAlbums()
            listAfterItsPhoto(copy)
            if select {
                clearExtraSelection()
                selection = copy
            }
            notify("Made \(copy.photoName) and added it to \(c.name)")
            return
        }
        placeVirtualCopies()
        if select {
            clearExtraSelection()
            selection = copy
        }
    }

    /// Asks, then removes these virtual copies. The photos stay.
    func confirmRemovingCopies(_ copies: [URL]) {
        guard !copies.isEmpty else { return }
        let one = copies.count == 1
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = one
            ? "Remove \u{201C}\(copies[0].photoName)\u{201D}?"
            : "Remove \(copies.count.formatted()) virtual copies?"
        alert.informativeText = (one ? "Its edits are deleted. " : "Their edits are deleted. ")
            + "The original photo and its file stay as they are. This can't be undone."
        let remove = alert.addButton(withTitle: one ? "Remove Copy" : "Remove Copies")
        remove.hasDestructiveAction = true
        remove.keyEquivalent = ""   // Return mustn't do it; Cancel keeps Esc
        alert.addButton(withTitle: "Cancel")
        let answer: (NSApplication.ModalResponse) -> Void = { [weak self] response in
            if response == .alertFirstButtonReturn { self?.removeVirtualCopies(copies) }
        }
        if let window = NSApp.keyWindow ?? NSApp.mainWindow {
            alert.beginSheetModal(for: window, completionHandler: answer)
        } else {
            answer(alert.runModal())
        }
    }

    /// Removes these virtual copies from the list and their photos' sidecars.
    func removeVirtualCopies(_ copies: [URL]) {
        let copies = copies.filter(\.isVirtualCopy)
        guard !copies.isEmpty else { return }
        clearHistory()
        let byOriginal = Dictionary(grouping: copies, by: \.originalPhoto)
        for (original, gone) in byOriginal {
            let numbers = Set(gone.compactMap(\.virtualCopy))
            let left = (virtualCopies[original] ?? []).filter { !numbers.contains($0) }
            virtualCopies[original] = left.isEmpty ? nil : left
        }
        // Leaving an open copy saves its edits; the removal is queued after.
        dropFromList(Set(copies))
        // Gone from every collection too, so a later copy given the same number isn't in them.
        if albums.removeFromAll(Set(copies.map(PhotoCollections.key))) > 0 { saveAlbums() }
        for copy in copies {
            edits[copy] = nil
            savedEdits[copy] = nil
            thumbnailEdits[copy] = nil
        }
        for (original, gone) in byOriginal {
            let numbers = gone.compactMap(\.virtualCopy)
            sidecars.removeCopies(numbers, of: original) { error in
                Task { @MainActor in
                    if let error {
                        self.sidecarNotice = "Could not remove the virtual copy of \(original.lastPathComponent): \(error)"
                    } else {
                        self.folderIndex.noteEdits(of: original, edited: self.isEdited(original) || self.virtualCopies[original] != nil)
                        Self.log("removed virtual cop\(numbers.count == 1 ? "y" : "ies") \(numbers) of \(original.lastPathComponent)")
                    }
                }
            }
        }
        notify(copies.count == 1 ? "Removed \(copies[0].photoName)" : "Removed \(copies.count) virtual copies")
    }
}
