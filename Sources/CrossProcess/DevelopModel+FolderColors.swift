import AppKit
import Foundation
import Sidecar
import SwiftUI

/// Folder colours: Finder's colour tags, set from the sidebar to mark how far
/// a shoot's editing has got. Kept on the folder itself, so Finder shows them
/// and a colour set in Finder shows here.
extension DevelopModel {
    /// Reads a folder's colour off the main thread (a network folder can be slow).
    func readFolderColor(_ url: URL) async {
        let color = await Task.detached(priority: .utility) { FinderColor.of(url) }.value
        let key = FolderIndex.key(url)
        if (folderColors[key] ?? FinderColor.none) != color {
            folderColors[key] = color
            Self.log("folder color: \(url.lastPathComponent) \(color.name)")
        }
    }

    func folderColor(_ url: URL) -> FinderColor { folderColors[FolderIndex.key(url)] ?? .none }

    /// Shows the colour at once and writes it in the background; puts the
    /// old one back if the disk won't take it.
    func setFolderColor(_ color: FinderColor, for url: URL) {
        let key = FolderIndex.key(url)
        let previous = folderColors[key] ?? FinderColor.none
        guard color != previous else { return }
        folderColors[key] = color
        Task.detached(priority: .userInitiated) {
            do {
                try FinderColor.set(color, on: url)
            } catch {
                await MainActor.run {
                    self.folderColors[key] = previous
                    self.sidecarNotice = "Could not color \(url.lastPathComponent): \(error.localizedDescription)"
                }
            }
        }
    }
}

extension FinderColor {
    /// Finder's own colours for its tags.
    var color: Color {
        switch self {
        case .none: .clear
        case .gray: Color(nsColor: .systemGray)
        case .green: Color(nsColor: .systemGreen)
        case .purple: Color(nsColor: .systemPurple)
        case .blue: Color(nsColor: .systemBlue)
        case .yellow: Color(nsColor: .systemYellow)
        case .red: Color(nsColor: .systemRed)
        case .orange: Color(nsColor: .systemOrange)
        }
    }

    /// A filled dot for a menu item, in colour (menus draw SF Symbols in one
    /// colour), with a ring when it's the folder's colour now.
    func menuImage(current: Bool) -> NSImage {
        let size = NSSize(width: 14, height: 14)
        let image = NSImage(size: size, flipped: false) { rect in
            let dot = rect.insetBy(dx: 2, dy: 2)
            if self == .none {
                NSColor.secondaryLabelColor.setStroke()
                let ring = NSBezierPath(ovalIn: dot.insetBy(dx: 0.5, dy: 0.5))
                ring.lineWidth = 1
                ring.stroke()
                let slash = NSBezierPath()
                slash.move(to: NSPoint(x: dot.minX + 1.5, y: dot.minY + 1.5))
                slash.line(to: NSPoint(x: dot.maxX - 1.5, y: dot.maxY - 1.5))
                slash.lineWidth = 1
                slash.stroke()
            } else {
                NSColor(self.color).setFill()
                NSBezierPath(ovalIn: dot).fill()
            }
            if current {
                NSColor.labelColor.setStroke()
                let ring = NSBezierPath(ovalIn: rect.insetBy(dx: 0.5, dy: 0.5))
                ring.lineWidth = 1
                ring.stroke()
            }
            return true
        }
        image.isTemplate = false
        return image
    }
}
