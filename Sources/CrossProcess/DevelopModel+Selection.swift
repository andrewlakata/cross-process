import RawDecode
import AppKit
import Foundation

/// Selecting several photos: ⌘-click adds or removes one, Shift-click
/// (or Shift and an arrow key) selects a run, ⌘A all of them. The photo last clicked stays the one open
/// and edited; ratings, flags, pasting, resetting and export act on them all.
extension DevelopModel {
    /// The selected photos, in the order shown.
    var selectedPhotos: [URL] {
        guard let selection else { return [] }
        if extraSelection.isEmpty { return [selection] }
        return visibleFiles.filter { $0 == selection || extraSelection.contains($0) }
    }

    var selectedCount: Int { selection == nil ? 0 : 1 + extraSelection.count }

    func isSelected(_ url: URL) -> Bool { url == selection || extraSelection.contains(url) }

    /// A click anywhere but in the text field being typed in takes the
    /// keyboard from it, as clicking away does in other Mac apps: thumbnails,
    /// the photo and the panel's background don't take the keyboard
    /// themselves, so the field would keep it.
    func endTextEditing(onClick event: NSEvent) {
        guard let window = event.window, let editor = window.firstResponder as? NSTextView,
              let content = window.contentView else { return }
        // The field being typed in: the field editor works on its behalf.
        let field = editor.delegate as? NSView ?? editor
        let hit = content.hitTest(content.convert(event.locationInWindow, from: nil))
        if let hit, hit === editor || hit.isDescendant(of: field) || hit.isDescendant(of: editor) { return }
        window.makeFirstResponder(nil)
    }

    func clearExtraSelection() {
        if !extraSelection.isEmpty { extraSelection = [] }
    }

    /// A click on a thumbnail, with the modifier keys held for it.
    func click(_ url: URL) {
        let keys = NSEvent.modifierFlags
        let visible = visibleFiles
        if keys.contains(.shift), let anchor = rangeAnchor ?? selection,
           let a = visible.firstIndex(of: anchor), let b = visible.firstIndex(of: url) {
            let run = Set(visible[min(a, b)...max(a, b)])
            extraSelection = keys.contains(.command) ? extraSelection.union(run) : run
            if let selection, keys.contains(.command) { extraSelection.insert(selection) }
            extraSelection.remove(url)
            selection = url
        } else if keys.contains(.command) {
            if url == selection {
                // The open photo leaves the selection; another selected one opens.
                if let next = selectedPhotos.first(where: { $0 != url }) { selection = next }
            } else if extraSelection.contains(url) {
                extraSelection.remove(url)
            } else {
                if let selection { extraSelection.insert(selection) }
                selection = url
            }
            rangeAnchor = url
        } else {
            clearExtraSelection()
            selection = url
            rangeAnchor = url
        }
    }

    func selectAll() {
        let visible = visibleFiles
        guard !visible.isEmpty else { return }
        if selection.map({ !visible.contains($0) }) ?? true { selection = visible.first }
        extraSelection = Set(visible).subtracting([selection].compactMap { $0 })
    }

    /// What a command for `url` acts on: the selection if `url` is in it (or
    /// is nil), else `url` alone.
    func targets(for url: URL?) -> [URL] {
        guard let url else { return selectedPhotos }
        return isSelected(url) ? selectedPhotos : [url]
    }

    /// How many photos a command for `url` acts on, without listing them.
    func targetCount(for url: URL) -> Int { isSelected(url) ? selectedCount : 1 }

    /// A photo's edits, open or not.
    func editsOf(_ url: URL) -> PhotoEdits {
        url == selection ? currentEdits : edits[url] ?? startingEdits(for: url)
    }

    // MARK: Edits on several photos

    /// Not the crop: each photo keeps its own framing.
    func copyEdits(from url: URL) { copiedEdits = editsOf(url).withoutCrop }

    func pasteEdits(onto target: URL?) {
        guard let copied = copiedEdits, selection != nil || target != nil else { return NSSound.beep() }
        let urls = targets(for: target)
        undoable("Paste Edits", photos: urls) { put(copied, onto: urls) }
    }

    /// The open photo's edits onto the others selected with it.
    func syncEdits() {
        guard let selection, !extraSelection.isEmpty else { return }
        let urls = selectedPhotos.filter { $0 != selection }
        let current = currentEdits
        undoable("Sync Edits", photos: urls) { put(current, onto: urls) }
    }

    func resetEdits(for target: URL?) {
        let urls = targets(for: target)
        undoable("Reset", photos: urls) {
            for url in urls { put(startingEdits(for: url), onto: [url], keepingCrops: false) }
        }
    }

    /// Sets each photo's edits and saves them. "As shot" white balance stays
    /// each photo's own camera values, and each keeps its own crop unless
    /// the edits are a reset.
    func put(_ e: PhotoEdits, onto urls: [URL], keepingCrops: Bool = true) {
        for url in urls {
            var e = e
            if keepingCrops { e.setFraming(editsOf(url).framing) }
            e.fitWhiteBalance(toImage: ImageDecoder.isImage(url))
            e.look = look(e.look, forCameraOf: url)
            if url == selection {
                putOnOpenPhoto(e)
            } else {
                edits[url] = e
                saveEdits(for: url)
                refreshThumbnailIfShown(url)
            }
        }
    }
}
