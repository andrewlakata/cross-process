import AppKit
import ColorPipeline

/// The white balance picker and the Auto buttons for white balance and
/// exposure. Each reads the open photo's scene image (as the loupe shows it)
/// and sets the sliders, as one undoable change.
extension DevelopModel {
    /// Sets white balance from the area under a click on the photo: a few
    /// points across, whatever the zoom.
    func pickWhiteBalance(at point: CGPoint) {
        guard let pipeline, let target = renderer?.scenePoint(at: point), session?.built(target.scene) == true else {
            return NSSound.beep()
        }
        let radius = min(40, max(1, Int((3 * target.pixelsPerPoint).rounded())))
        guard let setting = try? pipeline.neutralWhiteBalance(target.scene, at: target.uv, radius: radius) else {
            // All clipped or black there: nothing to read the light from.
            return NSSound.beep()
        }
        Self.log(String(format: "picked white balance at %.3f,%.3f", target.uv.x, target.uv.y))
        applyWhiteBalance(setting)
        pickingWhiteBalance = false
    }

    /// The open photo's scene image. While the next photo is still
    /// opening, the loupe keeps showing the last one, which must not be
    /// measured for this one.
    private var openScene: SceneImage? {
        guard let scene = renderer?.scene, session?.built(scene) == true else { return nil }
        return scene
    }

    /// White balance worked out from the photo.
    func autoWhiteBalance() {
        guard let pipeline, let scene = openScene, !autoAdjusting else { return NSSound.beep() }
        let near = isDisplayImage ? nil : asShot
        let url = selection
        autoAdjusting = true
        Task.detached(priority: .userInitiated) {
            let setting = try? pipeline.autoWhiteBalance(scene, near: near)
            await MainActor.run {
                self.autoAdjusting = false
                guard self.selection == url, let setting else { return NSSound.beep() }
                self.applyWhiteBalance(setting)
            }
        }
    }

    /// Exposure worked out from the photo's brightness.
    func autoExposure() {
        guard let pipeline, let scene = openScene, !autoAdjusting else { return NSSound.beep() }
        let settings = currentEdits.developSettings(for: selection)
        let url = selection
        autoAdjusting = true
        Task.detached(priority: .userInitiated) {
            let ev = try? pipeline.autoExposure(scene, settings: settings)
            await MainActor.run {
                self.autoAdjusting = false
                guard self.selection == url, let ev else { return NSSound.beep() }
                Self.log(String(format: "auto exposure %+.2f EV", ev))
                self.exposure = Double(ev)
            }
        }
    }

    /// Puts a white balance on the sliders (shown as Custom).
    func applyWhiteBalance(_ setting: WhiteBalanceSetting) {
        switch setting {
        case .custom(let kelvin, let tint):
            Self.log(String(format: "white balance %.0f K, tint %+.0f", kelvin, tint))
            temperature = kelvin
            self.tint = tint
        case .shift(let temperature, let tint):
            Self.log(String(format: "white balance shift %+.0f, tint %+.0f", temperature, tint))
            self.temperature = temperature
            self.tint = tint
        case .asShot:
            whiteBalancePreset = "As shot"
        }
    }
}
