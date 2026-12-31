import AppKit

/// F shows the open photo alone, filling the screen on black, as
/// Lightroom's full-screen preview does; F again or Esc comes back. Zooming,
/// panning, the arrow keys, ratings and flags all still work.
extension DevelopModel {
    func toggleFullScreenPreview() {
        if fullScreenPreview { endFullScreenPreview() } else { beginFullScreenPreview() }
    }

    func beginFullScreenPreview() {
        guard !fullScreenPreview, selection != nil, let window = mainWindow else { return }
        layoutBeforeFullScreen = layout
        layout = .loupe                 // opens the photo when coming from the grid
        fullScreenPreview = true
        renderer?.fullScreen = true
        window.toolbar?.isVisible = false
        // The window takes the whole screen, unless it already has it.
        if !window.styleMask.contains(.fullScreen) {
            enteredWindowFullScreen = true
            window.toggleFullScreen(nil)
        }
        // Leaving full screen some other way (the green button, ⌃⌘F) ends the preview too.
        fullScreenExitObserver = NotificationCenter.default.addObserver(
            forName: NSWindow.didExitFullScreenNotification, object: window, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, self.fullScreenPreview else { return }
                self.enteredWindowFullScreen = false
                self.endFullScreenPreview()
            }
        }
    }

    func endFullScreenPreview() {
        guard fullScreenPreview else { return }
        fullScreenPreview = false
        renderer?.fullScreen = false
        if let observer = fullScreenExitObserver { NotificationCenter.default.removeObserver(observer) }
        fullScreenExitObserver = nil
        if let window = mainWindow {
            window.toolbar?.isVisible = true
            if enteredWindowFullScreen, window.styleMask.contains(.fullScreen) { window.toggleFullScreen(nil) }
        }
        enteredWindowFullScreen = false
        if let layout = layoutBeforeFullScreen { self.layout = layout }
        layoutBeforeFullScreen = nil
    }
}
