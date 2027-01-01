import AppKit
import ColorPipeline
import Metal
import MetalKit
import SwiftUI

/// Draws the develop view: each frame runs the develop kernel straight into
/// the window's float16 drawable, so a slider move costs one GPU pass at
/// screen size and nothing on the CPU. Redraws only when something changes.
/// Shows the edited photo, the photo with no edits, or both side by side.
@MainActor
final class PreviewRenderer: NSObject, MTKViewDelegate {
    let pipeline: ColorPipeline
    /// The canvas gray around the photo, in linear light.
    private(set) var background = SIMD3<Float>(repeating: Surface.canvas.linear)

    /// The full-screen preview: the photo edge to edge on black.
    var fullScreen = false {
        didSet {
            guard fullScreen != oldValue else { return }
            updateBackground()
            redraw()
        }
    }

    private func updateBackground() {
        let b = SIMD3<Float>(repeating: fullScreen ? 0 : Surface.canvas.linear)
        guard b != background else { return }
        background = b
        view?.clearColor = MTLClearColor(red: Double(b.x), green: Double(b.y), blue: Double(b.z), alpha: 1)
        redraw()
    }

    /// In points: none in full screen, where nothing sits over the photo.
    private var margins: (side: Double, bottom: Double) {
        fullScreen ? (0, 0) : (Self.margin, Self.bottomMargin)
    }
    /// Margin around the image, in points; more below it, where the status
    /// text and the zoom controls sit over the view.
    static let margin = 16.0
    static let bottomMargin = 32.0

    /// Settings for "before": nothing changed from how the photo was shot.
    static let beforeSettings = DevelopSettings()

    var mode = ViewMode.edited { didSet { redraw() } }
    /// The edited photo's scene image, and the unedited one's (the same
    /// image unless white balance or recovery changed).
    var scene: SceneImage? { didSet { redraw() } }
    var beforeScene: SceneImage? { didSet { redraw() } }
    /// While the next photo's raw is read: its thumbnail, finished already
    /// (a JPEG-like image with the edits and crop in it), drawn fitted
    /// until `scene` arrives.
    var standIn: SceneImage? { didSet { redraw() } }
    var settings = DevelopSettings() { didSet { if settings != oldValue { redraw() } } }
    /// The crop tool is open: draw the whole photo turned by the crop's
    /// angle (the crop frame is drawn over it), and the edited photo only.
    var cropping = false { didSet { if cropping != oldValue { redraw() } } }
    /// Called with the drawn photo's rectangle in points while cropping
    /// (nil otherwise), when it changes.
    var onCropFrame: ((CGRect?) -> Void)?
    /// Mouse presses and drags in the view while cropping, in points from
    /// its top left; they move or resize the crop instead of panning.
    var onCropMouse: ((CropMouse) -> Void)?
    private var lastCropFrame: CGRect?
    /// The white balance picker is on: a click is a pick, and the pointer a crosshair.
    var picking = false {
        didSet {
            guard picking != oldValue, let view else { return }
            view.window?.invalidateCursorRects(for: view)
        }
    }
    /// A click while picking, in points from the view's top left.
    var onPick: ((CGPoint) -> Void)?
    /// What each pane drew last: its scene and where, for the picker.
    private var drawnPanes: [(scene: SceneImage, placement: ViewPlacement)] = []
    /// nil fits the photo in the view; otherwise drawable pixels per pixel
    /// of the full-size photo (1 is 100%, one photo pixel per screen pixel).
    var zoom: Double? { didSet { if zoom != oldValue { redraw() } } }
    /// The point of the upright photo (0...1) at the view's center when zoomed.
    private(set) var center = SIMD2<Double>(0.5, 0.5)
    /// The drawn photo's size in drawable pixels, from the last frame.
    private var drawnSize: SIMD2<Double>?
    /// Dragged, scrolled or pinched in the view.
    var onPan: ((CGVector) -> Void)?
    var onMagnify: ((Double) -> Void)?
    /// Called with the drawable's long edge in pixels when the view resizes.
    var onResize: ((Int) -> Void)?
    /// Called with each frame's GPU time, in milliseconds.
    var onFrame: ((Double) -> Void)?

    private weak var view: MTKView?
    private(set) var drawableLongEdge = 0

    init(pipeline: ColorPipeline) {
        self.pipeline = pipeline
    }

    func makeView() -> MTKView {
        let view = PreviewMTKView(frame: .zero, device: pipeline.device)
        view.isPicking = { [weak self] in self?.picking == true }
        view.onPick = { [weak self] point in self?.onPick?(point) }
        view.onPan = { [weak self] delta in self?.onPan?(delta) }
        view.onMagnify = { [weak self] amount in self?.onMagnify?(amount) }
        view.onCropMouse = { [weak self] event in
            guard let self, self.cropping else { return false }
            self.onCropMouse?(event)
            return true
        }
        view.colorPixelFormat = .rgba16Float
        view.framebufferOnly = false        // the develop kernel writes the drawable directly
        view.isPaused = true
        view.enableSetNeedsDisplay = true
        view.autoResizeDrawable = true
        let b = background
        view.clearColor = MTLClearColor(red: Double(b.x), green: Double(b.y), blue: Double(b.z), alpha: 1)
        (view.layer as? CAMetalLayer)?.colorspace = CGColorSpace(name: CGColorSpace.extendedLinearDisplayP3)
        view.delegate = self
        self.view = view
        return view
    }

    func redraw() {
        view?.needsDisplay = true
    }

    /// The zoom at which the photo fits the view (or one pane of a compare).
    func fitScale() -> Double? {
        guard let scene = scene ?? beforeScene, let view else { return nil }
        let size = view.drawableSize
        let W = Double(size.width) / (mode == .sideBySide ? 2 : 1), H = Double(size.height)
        let turned = scene.orientation.turned(by: settings.rotation).isSideways
        let fw = Double(scene.width * scene.factor), fh = Double(scene.height * scene.factor)
        let full = SIMD2(turned ? fh : fw, turned ? fw : fh)
        let drawn = (displayCrop(photo: full) ?? .whole).pixelSize(image: full)
        let (iw, ih) = (drawn.x, drawn.y)
        let pixels = view.window?.backingScaleFactor ?? 2
        let margin = margins.side * pixels, bottom = margins.bottom * pixels
        guard iw > 0, ih > 0, W > 2 * margin, H > margin + bottom else { return nil }
        return min((W - 2 * margin) / iw, (H - margin - bottom) / ih)
    }

    /// The scene under a point of the view (points from its top left): the
    /// scene drawn there, the point on it (0...1 of its texture), and how
    /// many of its pixels one point covers. Nil off the photo.
    func scenePoint(at point: CGPoint) -> (scene: SceneImage, uv: SIMD2<Double>, pixelsPerPoint: Double)? {
        let pixels = Double(view?.window?.backingScaleFactor ?? 2)
        let x = Int(point.x * pixels), y = Int(point.y * pixels)
        for pane in drawnPanes where pane.placement.imageRect.contains(CGPoint(x: x, y: y)) {
            let uv = pane.placement.sceneCoordinate(x: x, y: y)
            guard uv.x >= 0, uv.x <= 1, uv.y >= 0, uv.y <= 1 else { continue }
            let next = pane.placement.sceneCoordinate(x: x + Int(pixels), y: y)
            let size = SIMD2<Float>(Float(pane.scene.width), Float(pane.scene.height))
            return (pane.scene, SIMD2<Double>(uv), Double(simd_length((next - uv) * size)))
        }
        return nil
    }

    /// Moves the zoomed photo by a distance in points: it follows the pointer.
    func pan(by delta: CGVector) {
        guard zoom != nil, let drawnSize, let view else { return }
        let scale = view.window?.backingScaleFactor ?? 2
        center.x -= Double(delta.dx) * scale / drawnSize.x
        center.y -= Double(delta.dy) * scale / drawnSize.y
        redraw()
    }

    func recenter() {
        center = SIMD2(0.5, 0.5)
        redraw()
    }

    nonisolated func mtkView(_ view: MTKView, drawableSizeWillChange size: CGSize) {
        MainActor.assumeIsolated {
            let edge = Int(max(size.width, size.height))
            guard edge > 0, edge != drawableLongEdge else { return }
            drawableLongEdge = edge
            onResize?(edge)
        }
    }

    nonisolated func draw(in view: MTKView) {
        MainActor.assumeIsolated { drawFrame(view) }
    }

    /// What is drawn of the photo: the crop, or while cropping the whole
    /// photo turned. `photo` is the upright photo's size, in any unit.
    private func displayCrop(photo: SIMD2<Double>) -> CropGeometry? {
        cropping ? CropGeometry.turnedWhole(angle: settings.crop?.angle ?? 0, image: photo) : settings.crop
    }

    /// For CROSSPROCESS_LOG: what the loupe draws of the photo, when it changes.
    private var lastDrawnFraming = ""

    private func logFraming(_ crop: CropGeometry?) {
        let text = cropping ? "crop tool" : crop.map {
            String(format: "cropped %.3f×%.3f %+.1f°", $0.size.x, $0.size.y, $0.angle)
        } ?? "whole photo"
        guard text != lastDrawnFraming else { return }
        lastDrawnFraming = text
        DevelopModel.log("loupe shows " + text)
    }

    private func reportCropFrame(_ rect: CGRect?) {
        guard rect != lastCropFrame else { return }
        lastCropFrame = rect
        onCropFrame?(rect)
    }

    private func drawFrame(_ view: MTKView) {
        guard let drawable = view.currentDrawable, let commands = pipeline.queue.makeCommandBuffer() else { return }
        let w = drawable.texture.width, h = drawable.texture.height
        // Until the before image is built, show the edited one alone. The
        // crop tool shows the edited one only.
        let panes: [(SceneImage, DevelopSettings, (Int, Int, Int, Int))]
        switch (cropping ? .edited : mode, scene, beforeScene) {
        case (.sideBySide, let after?, let before?):
            panes = [(before, Self.beforeSettings, (0, 0, w / 2, h)), (after, settings, (w / 2, 0, w - w / 2, h))]
        case (.before, _, let before?):
            panes = [(before, Self.beforeSettings, (0, 0, w, h))]
        case (_, let after?, _):
            panes = [(after, settings, (0, 0, w, h))]
        default:
            panes = standIn.map { [($0, Self.beforeSettings, (0, 0, w, h))] } ?? []
        }
        let isStandIn = scene == nil && standIn != nil
        if !panes.isEmpty {
            let pixels = view.window?.backingScaleFactor ?? 2
            let margin = margins.side * pixels, bottom = margins.bottom * pixels
            do {
                var clamped: SIMD2<Double>?
                var drawn: [(scene: SceneImage, placement: ViewPlacement)] = []
                for (scene, paneSettings, region) in panes {
                    // Both sides of a compare are framed alike, by the edited
                    // crop and rotation.
                    let orientation = scene.orientation.turned(by: settings.rotation)
                    let turned = orientation.isSideways
                    let photo = SIMD2(Double(turned ? scene.height : scene.width),
                                      Double(turned ? scene.width : scene.height))
                    let placement = ViewPlacement(sceneWidth: scene.width, sceneHeight: scene.height,
                                                  orientation: orientation, region: region,
                                                  margin: margin, bottomMargin: bottom, background: background,
                                                  scale: isStandIn ? nil : zoom.map { $0 * Double(scene.factor) },
                                                  center: center, crop: isStandIn ? nil : displayCrop(photo: photo))
                    if clamped == nil, !isStandIn {
                        logFraming(settings.crop)
                        clamped = placement.center
                        drawnSize = SIMD2(placement.imageRect.width, placement.imageRect.height)
                        let r = placement.imageRect
                        reportCropFrame(cropping ? CGRect(x: r.minX / pixels, y: r.minY / pixels,
                                                          width: r.width / pixels, height: r.height / pixels) : nil)
                    }
                    if !isStandIn { drawn.append((scene, placement)) }
                    let settings = paneSettings
                    try pipeline.encodeView(scene, settings: settings, placement: placement,
                                            into: drawable.texture, commands: commands)
                }
                drawnPanes = drawn
                // Panning past an edge does not build up distance to come back through.
                if zoom != nil, let clamped { center = clamped }
            } catch {
                return
            }
        } else if let pass = view.currentRenderPassDescriptor,
                  let encoder = commands.makeRenderCommandEncoder(descriptor: pass) {
            encoder.endEncoding()  // just the clear
        }
        commands.addCompletedHandler { [weak self] done in
            let ms = (done.gpuEndTime - done.gpuStartTime) * 1000
            Task { @MainActor in self?.onFrame?(ms) }
        }
        commands.present(drawable)
        commands.commit()
    }
}

/// A press, drag or release in the loupe while the crop tool is open.
enum CropMouse {
    case down(CGPoint), dragged(CGPoint), up
}

/// The preview's Metal view: drag or two-finger scroll to pan, pinch to zoom.
/// While cropping, presses and drags go to the crop tool instead.
final class PreviewMTKView: MTKView {
    var onPan: ((CGVector) -> Void)?
    var onMagnify: ((Double) -> Void)?
    /// Returns whether the crop tool took the event.
    var onCropMouse: ((CropMouse) -> Bool)?
    var isPicking: (() -> Bool)?
    var onPick: ((CGPoint) -> Void)?

    override func resetCursorRects() {
        if isPicking?() == true { addCursorRect(bounds, cursor: .crosshair) } else { super.resetCursorRects() }
    }

    /// The event's point in points from the view's top left.
    private func topLeftPoint(_ event: NSEvent) -> CGPoint {
        let p = convert(event.locationInWindow, from: nil)
        return CGPoint(x: p.x, y: isFlipped ? p.y : bounds.height - p.y)
    }

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func mouseDown(with event: NSEvent) {
        if isPicking?() == true { return onPick?(topLeftPoint(event)) ?? () }
        if onCropMouse?(.down(topLeftPoint(event))) != true { super.mouseDown(with: event) }
    }

    override func mouseUp(with event: NSEvent) {
        if onCropMouse?(.up) != true { super.mouseUp(with: event) }
    }

    override func mouseDragged(with event: NSEvent) {
        if onCropMouse?(.dragged(topLeftPoint(event))) == true { return }
        onPan?(CGVector(dx: event.deltaX, dy: event.deltaY))
    }

    override func scrollWheel(with event: NSEvent) {
        // A mouse wheel reports lines, a trackpad points.
        let k: CGFloat = event.hasPreciseScrollingDeltas ? 1 : 12
        onPan?(CGVector(dx: event.scrollingDeltaX * k, dy: event.scrollingDeltaY * k))
    }

    override func magnify(with event: NSEvent) {
        onMagnify?(Double(event.magnification))
    }
}

/// The renderer's view in SwiftUI.
struct MetalPreview: NSViewRepresentable {
    let renderer: PreviewRenderer

    func makeNSView(context: Context) -> MTKView { renderer.makeView() }
    func updateNSView(_ view: MTKView, context: Context) {}
}
