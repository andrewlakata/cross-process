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
/// the photos rather than the sidebar's folder list, ⌘= zooms in (the
/// menu's ⌘+ needs Shift on most keyboards), and in the loupe U and Y switch
/// to the photo before edits and to side by side, and back. (As menu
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
        // selected virtual copies. Held down, it asks once.
        if key.code == 51 || key.code == 117, plain || key.modifiers.intersection([.command, .option, .control, .shift]) == .command {
            guard selection != nil, !trashing, mainWindow.attachedSheet == nil else { return false }
            if !key.isRepeat { confirmTrashing(for: nil) }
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
        guard key.modifiers.isEmpty, let arrow = Arrow(rawValue: key.code) else { return false }
        switch (layout, arrow) {
        case (_, .left): selectPrevious()
        case (_, .right): selectNext()
        case (.grid, .down): moveRow(down: true)
        case (.grid, .up): moveRow(down: false)
        case (.loupe, .down), (.loupe, .up): return true   // nothing to move to; keep them from the sidebar
        }
        return true
    }

    /// Up or down a row in the grid. Each subfolder starts a new row, so
    /// moving past a group's last row lands in the next group's first, in the
    /// same column where there is one.
    private func moveRow(down: Bool) {
        clearExtraSelection()
        let groups = photoGroups(visibleFiles)
        let columns = max(1, gridColumns)
        guard let selection,
              let g = groups.firstIndex(where: { $0.contains(selection) }),
              let i = groups[g].firstIndex(of: selection)
        else {
            self.selection = visibleFiles.first
            return
        }
        let column = i % columns
        if down {
            if i + columns < groups[g].count {
                self.selection = groups[g][i + columns]
            } else if i / columns < (groups[g].count - 1) / columns {
                self.selection = groups[g].last   // a shorter last row
            } else if g + 1 < groups.count {
                let next = groups[g + 1]
                self.selection = next[min(column, next.count - 1)]
            }
        } else {
            if i >= columns {
                self.selection = groups[g][i - columns]
            } else if g > 0 {
                let previous = groups[g - 1]
                let lastRow = (previous.count - 1) / columns * columns
                self.selection = previous[min(lastRow + column, previous.count - 1)]
            }
        }
    }

    /// Photos split where their folder changes, as the grid shows them.
    func photoGroups(_ files: [URL]) -> [[URL]] {
        if collection != nil { return files.isEmpty ? [] : [files] }
        var groups: [[URL]] = []
        var folder: URL?
        for url in files {
            let parent = url.deletingLastPathComponent()
            if parent == folder, !groups.isEmpty { groups[groups.count - 1].append(url) }
            else { groups.append([url]); folder = parent }
        }
        return groups
    }
}
