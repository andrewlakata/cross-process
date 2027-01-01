import AppKit
import ColorPipeline
import Foundation

/// The crop tool's ratios. Each has a landscape and a vertical form.
enum CropAspect: String, CaseIterable, Identifiable {
    case original
    case fourThree = "4x3"
    case fourFive = "4x5"
    case sixteenNine = "16x9"
    case xpan

    var id: Self { self }

    var title: String {
        switch self {
        case .original: "Original"
        case .fourThree: "4:3"
        case .fourFive: "4:5"
        case .sixteenNine: "16:9"
        case .xpan: "XPan"
        }
    }

    /// Long side over short side; nil is the photo's own.
    var ratio: Double? {
        switch self {
        case .original: nil
        case .fourThree: 4.0 / 3
        case .fourFive: 5.0 / 4
        case .sixteenNine: 16.0 / 9
        case .xpan: 65.0 / 24      // the Hasselblad XPan's 24 × 65 mm frame
        }
    }
}

/// A drag of the crop frame: what it grabbed, the crop and point it started
/// from, and where the turned photo was drawn.
struct CropDrag {
    enum Grip: Equatable { case move, corner(Int) }
    var grip: Grip
    var start: CropGeometry?
    var from: CGPoint
    var frame: CGRect
}

/// Straighten and crop. Crops are kept resolution-free (CropGeometry); here
/// they are worked out on the open photo's upright size.
extension DevelopModel {
    static let straightenRange = -45.0...45.0

    /// The crop's ratio is vertical: as chosen, or as the photo is.
    var cropIsPortrait: Bool {
        if let cropPortrait { return cropPortrait }
        guard let size = photoSize else { return false }
        return size.y > size.x
    }

    /// Width over height for a ratio in an orientation, on this photo.
    func cropAspectValue(_ aspect: CropAspect, portrait: Bool) -> Double? {
        guard let size = photoSize else { return nil }
        let ratio = aspect.ratio ?? max(size.x, size.y) / min(size.x, size.y)
        return portrait ? 1 / ratio : ratio
    }

    var hasCrop: Bool { crop != nil }

    /// The straighten slider, in degrees.
    var cropAngle: Double {
        get { crop?.angle ?? 0 }
        set {
            guard let size = photoSize else { return }
            let angle = min(max(newValue, Self.straightenRange.lowerBound), Self.straightenRange.upperBound)
            let base = crop ?? largestCrop(angle: 0, size: size) ?? .whole
            setCrop(base.turned(to: angle, image: size))
        }
    }

    func chooseCropAspect(_ aspect: CropAspect) {
        cropAspect = aspect
        reframe()
    }

    func toggleCropOrientation() {
        cropPortrait = !cropIsPortrait
        reframe()
    }

    /// Back to the whole photo, unturned, at its own ratio; the photo's
    /// other edits stay as they are. One undo step.
    func resetCrop() {
        guard canResetCrop else { return }
        undoable("Reset Crop", photos: [selection].compactMap { $0 }) {
            crop = nil
            cropAspect = .original
            cropPortrait = nil
        }
    }

    /// Turns every selected photo a quarter, clockwise or not, crop and
    /// all: from the crop panel, the grid or the loupe. One undo step.
    func rotateSelected(clockwise: Bool) {
        let urls = selectedPhotos
        guard !urls.isEmpty else { return NSSound.beep() }
        undoable(clockwise ? "Rotate Right" : "Rotate Left", photos: urls) {
            for url in urls {
                var e = editsOf(url)
                e.rotate(clockwise: clockwise)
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

    /// Whether the crop, straightening or ratio differ from the whole photo.
    var canResetCrop: Bool { hasCrop || cropAspect != .original || cropPortrait != nil }

    /// The largest crop of the chosen ratio, centered, at the current angle.
    private func reframe() {
        guard let size = photoSize, let g = largestCrop(angle: cropAngle, size: size) else { return }
        setCrop(g)
    }

    private func largestCrop(angle: Double, size: SIMD2<Double>) -> CropGeometry? {
        cropAspectValue(cropAspect, portrait: cropIsPortrait).map {
            CropGeometry.largest(aspect: $0, angle: angle, image: size)
        }
    }

    /// Keeps "no crop" as nil, so an untouched photo stays unedited.
    private func setCrop(_ g: CropGeometry) {
        crop = g.isWhole ? nil : g
        if crop == nil, cropAspect == .original { cropPortrait = nil }
    }

    // MARK: Dragging in the loupe

    /// A press in the loupe while cropping: near a corner resizes, inside
    /// the crop moves it. Points are the view's, from its top left.
    func cropMouse(_ event: CropMouse) {
        switch event {
        case .down(let p):
            guard let rect = cropRectInView, let frame = cropFrameRect else { return }
            let corners = [CGPoint(x: rect.minX, y: rect.minY), CGPoint(x: rect.maxX, y: rect.minY),
                           CGPoint(x: rect.maxX, y: rect.maxY), CGPoint(x: rect.minX, y: rect.maxY)]
            let distances = corners.map { hypot($0.x - p.x, $0.y - p.y) }
            let grip: CropDrag.Grip
            if let i = distances.indices.min(by: { distances[$0] < distances[$1] }), distances[i] <= 18 {
                grip = .corner(i)
            } else if rect.contains(p) {
                grip = .move
            } else {
                return
            }
            cropDrag = CropDrag(grip: grip, start: crop, from: p, frame: frame)
        case .dragged(let p):
            guard let drag = cropDrag, let tool = cropToolFrame, tool.frame.x > 0 else { return }
            let scale = drag.frame.width / tool.frame.x
            switch drag.grip {
            case .move:
                moveCrop(from: drag.start, by: SIMD2(Double((p.x - drag.from.x) / scale),
                                                     Double((p.y - drag.from.y) / scale)))
            case .corner(let i):
                resizeCrop(from: drag.start, corner: i,
                           to: SIMD2(Double((p.x - drag.frame.minX) / scale), Double((p.y - drag.frame.minY) / scale)))
            }
        case .up:
            guard cropDrag != nil else { return }
            cropDrag = nil
            if let crop {
                Self.log(String(format: "crop %.3f,%.3f %.3f×%.3f %+.1f° (dragged)",
                                crop.center.x, crop.center.y, crop.size.x, crop.size.y, crop.angle))
            }
        }
    }

    /// The crop's rectangle in the loupe, in points, while cropping.
    var cropRectInView: CGRect? {
        guard let frame = cropFrameRect, let tool = cropToolFrame, tool.frame.x > 0 else { return nil }
        let scale = frame.width / tool.frame.x
        return CGRect(x: frame.minX + tool.origin.x * scale, y: frame.minY + tool.origin.y * scale,
                      width: tool.size.x * scale, height: tool.size.y * scale)
    }

    /// The crop as drawn by the crop tool: the turned photo's frame size and
    /// the crop's rectangle in it, in preview pixels.
    var cropToolFrame: (frame: SIMD2<Double>, origin: SIMD2<Double>, size: SIMD2<Double>)? {
        guard let size = photoSize else { return nil }
        let g = crop ?? .whole
        let rect = g.frameRect(image: size)
        return (CropGeometry.frameSize(angle: g.angle, image: size), rect.origin, rect.size)
    }

    /// Moves the crop from where a drag started, by a distance in preview
    /// pixels of the crop tool's frame.
    func moveCrop(from start: CropGeometry?, by delta: SIMD2<Double>) {
        guard let size = photoSize else { return }
        setCrop((start ?? .whole).moved(by: delta, image: size))
    }

    /// Resizes the crop from where a drag started: `corner` (0 top left,
    /// clockwise) follows the pointer, the opposite one holds still.
    func resizeCrop(from start: CropGeometry?, corner: Int, to point: SIMD2<Double>) {
        guard let size = photoSize else { return }
        let g = start ?? .whole
        let rect = g.frameRect(image: size)
        let corners = [rect.origin, rect.origin + SIMD2(rect.size.x, 0), rect.origin + rect.size,
                       rect.origin + SIMD2(0, rect.size.y)]
        let anchor = corners[(corner + 2) % 4]
        setCrop(CropGeometry.resized(anchor: anchor, to: point, aspect: g.aspect(image: size), angle: g.angle,
                                     image: size, minimumHeight: min(size.x, size.y) * 0.05))
    }
}
