import AppKit

/// A key press, copied out of its NSEvent.
struct KeyPress: Sendable {
    let code: UInt16
    let modifiers: NSEvent.ModifierFlags
    let characters: String
    let window: ObjectIdentifier?
    /// Held down: the key repeating.
    var isRepeat = false
}

/// Keys handled before the focused control sees them: arrows move through
/// the photos rather than the sidebar's folder list (with Shift, extending
/// the selection, as in Finder), ⌘= zooms in (the menu's ⌘+ needs Shift on
/// most keyboards), in the loupe U and Y switch to the photo before edits
/// and to side by side, and back, and Space switches between fitting the
/// photo and 100%. (As menu
/// shortcuts they worked once: SwiftUI drops a shortcut when it rebuilds a
/// menu item.)
extension DevelopModel {
    private enum Arrow: UInt16 { case left = 123, right = 124, down = 125, up = 126 }

    func handle(_ key: KeyPress) -> Bool {
        guard !showingImport, let mainWindow, key.window == ObjectIdentifier(mainWindow) else { return false }
        // Typing in a text field keeps its arrows.
        if mainWindow.firstResponder is NSText { return false }

        // Undo and redo here too: the Edit menu's items can lose their
        // shortcuts when SwiftUI rebuilds them.
        let commandKeys = key.modifiers.intersection([.command, .option, .control, .shift])
        if key.characters.lowercased() == "z", commandKeys == .command || commandKeys == [.command, .shift] {
            if commandKeys == .command { undo() } else { redo() }
            return true
        }
        if key.modifiers == .command, key.characters == "=" {
            guard layout == .loupe else { return false }
            zoomIn()
            return true
        }
        let plain = key.modifiers.intersection([.command, .option, .control, .shift]).isEmpty
        if plain, key.characters.lowercased() == "f", selection != nil || fullScreenPreview {
            if !key.isRepeat { toggleFullScreenPreview() }
            return true
        }
        // Delete (or ⌘Delete, as in Finder, or forward delete): asks first,
        // then moves the selected photos to the Trash or removes the
        // selected virtual copies. Held down, it asks once. With Shift it
        // doesn't ask, unless something would be deleted for good.
        if key.code == 51 || key.code == 117, plain || key.modifiers == .command || key.modifiers == .shift {
            guard selection != nil, !trashing, mainWindow.attachedSheet == nil else { return false }
            if !key.isRepeat { confirmTrashing(for: nil, asking: key.modifiers != .shift) }
            return true
        }
        if key.code == 53, pickingWhiteBalance {    // Esc
            pickingWhiteBalance = false
            return true
        }
        if key.code == 53, fullScreenPreview {      // Esc
            endFullScreenPreview()
            return true
        }
        // Space: fit or 100%, wherever the photo is shown large.
        if plain, key.characters == " ", layout == .loupe || fullScreenPreview,
           mainWindow.attachedSheet == nil {
            if !key.isRepeat { toggleActualSize() }
            return true
        }
        if plain, layout == .loupe {
            switch key.characters.lowercased() {
            case "u":
                if !key.isRepeat { toggleBefore() }
                return true
            case "y":
                if !key.isRepeat { toggleCompare() }
                return true
            default: break
            }
        }
        // Shift-arrows too: without them they'd reach the sidebar and open
        // the next folder.
        guard key.modifiers.isEmpty || key.modifiers == .shift,
              let arrow = Arrow(rawValue: key.code) else { return false }
        let extending = key.modifiers == .shift
        switch (layout, arrow) {
        case (_, .left): move(to: neighbour(by: -1), extending: extending)
        case (_, .right): move(to: neighbour(by: 1), extending: extending)
        case (.grid, .down): move(to: rowNeighbour(down: true), extending: extending)
        case (.grid, .up): move(to: rowNeighbour(down: false), extending: extending)
        case (.loupe, .down), (.loupe, .up): break   // nothing to move to; keep them from the sidebar
        }
        return true
    }

    /// Opens `url`, the photo an arrow key goes to. Extending, the selection
    /// becomes the run from where it started (the photo last clicked or
    /// moved to without Shift) to `url`, as Shift-click makes it.
    func move(to url: URL?, extending: Bool) {
        guard let url else { return }
        let visible = visibleFiles
        let anchor = rangeAnchor.flatMap { visible.contains($0) ? $0 : nil } ?? selection
        if extending, let anchor, let a = visible.firstIndex(of: anchor), let b = visible.firstIndex(of: url) {
            rangeAnchor = anchor
            extraSelection = Set(visible[min(a, b)...max(a, b)]).subtracting([url])
        } else {
            clearExtraSelection()
            rangeAnchor = url
        }
        selection = url
    }

    /// The photo `by` places on from the open one in the order shown; the
    /// first with none open; nil past either end.
    func neighbour(by: Int) -> URL? {
        let visible = visibleFiles
        guard let selection, let i = visible.firstIndex(of: selection) else { return visible.first }
        return visible.indices.contains(i + by) ? visible[i + by] : nil
    }

    /// The photo a row up or down in the grid. Each subfolder starts a new
    /// row, so moving past a group's last row lands in the next group's
    /// first, in the same column where there is one.
    func rowNeighbour(down: Bool) -> URL? {
        let groups = photoGroups(visibleFiles)
        let columns = max(1, gridColumns)
        guard let selection,
              let g = groups.firstIndex(where: { $0.contains(selection) }),
              let i = groups[g].firstIndex(of: selection)
        else { return visibleFiles.first }
        let column = i % columns
        if down {
            if i + columns < groups[g].count {
                return groups[g][i + columns]
            } else if i / columns < (groups[g].count - 1) / columns {
                return groups[g].last   // a shorter last row
            } else if g + 1 < groups.count {
                let next = groups[g + 1]
                return next[min(column, next.count - 1)]
            }
        } else {
            if i >= columns {
                return groups[g][i - columns]
            } else if g > 0 {
                let previous = groups[g - 1]
                let lastRow = (previous.count - 1) / columns * columns
                return previous[min(lastRow + column, previous.count - 1)]
            }
        }
        return nil
    }

    /// Photos split where their folder changes, as the grid shows them; a
    /// collection is one run.
    func photoGroups(_ files: [URL]) -> [[URL]] {
        if isCollection { return files.isEmpty ? [] : [files] }
        var groups: [[URL]] = []
        var folder: URL?
        for url in files {
            let parent = url.photoFolder
            if parent == folder, !groups.isEmpty { groups[groups.count - 1].append(url) }
            else { groups.append([url]); folder = parent }
        }
        return groups
    }
}
