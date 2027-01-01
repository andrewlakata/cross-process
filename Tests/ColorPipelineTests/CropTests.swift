import Foundation
import simd
import Testing
@testable import ColorPipeline
import RawDecode

@Suite("Crop and straighten")
struct CropTests {
    let photo = SIMD2<Double>(6000, 4000)

    @Test func largestStraightCropFillsOneSide() {
        let square = CropGeometry.largest(aspect: 1, angle: 0, image: photo)
        #expect(abs(square.pixelSize(image: photo).y - 4000) < 1e-6)
        #expect(abs(square.pixelSize(image: photo).x - 4000) < 1e-6)
        let xpan = CropGeometry.largest(aspect: 65.0 / 24, angle: 0, image: photo)
        #expect(abs(xpan.pixelSize(image: photo).x - 6000) < 1e-6)
        #expect(abs(xpan.aspect(image: photo) - 65.0 / 24) < 1e-9)
    }

    @Test(arguments: [-30.0, -7.5, 0, 3, 12, 45])
    func largestTurnedCropStaysOnThePhotoAndTouchesIt(angle: Double) {
        for aspect in [4.0 / 3, 4.0 / 5, 16.0 / 9, 65.0 / 24, 1.5] {
            let crop = CropGeometry.largest(aspect: aspect, angle: angle, image: photo)
            #expect(crop.fits(image: photo))
            #expect(abs(crop.aspect(image: photo) - aspect) < 1e-9)
            // Largest: one percent bigger leaves the photo.
            var bigger = crop
            bigger.size *= 1.01
            #expect(!bigger.fits(image: photo))
        }
    }

    @Test func turningShrinksAndTurningBackRestoresTheLargestCrop() {
        let start = CropGeometry.largest(aspect: 1.5, angle: 0, image: photo)
        let turned = start.turned(to: 10, image: photo)
        #expect(turned.fits(image: photo))
        #expect(turned.size.y < start.size.y)
        let back = turned.turned(to: 0, image: photo)
        #expect(abs(back.size.x - start.size.x) < 1e-9 && abs(back.size.y - start.size.y) < 1e-9)
    }

    @Test func aSmallerCropKeepsItsSizeWhenItStillFits() {
        let small = CropGeometry(center: SIMD2(0.5, 0.5), size: SIMD2(0.3, 0.3), angle: 0)
        let turned = small.turned(to: 5, image: photo)
        #expect(turned.size == small.size)
        #expect(turned.angle == 5)
    }

    @Test func movingStopsAtTheEdgeAndSlidesAlongIt() {
        let crop = CropGeometry(center: SIMD2(0.5, 0.5), size: SIMD2(0.5, 0.5), angle: 0)
        let moved = crop.moved(by: SIMD2(10_000, 500), image: photo)
        #expect(moved.fits(image: photo))
        #expect(abs(moved.center.x - 0.75) < 1e-9)      // against the right edge
        #expect(abs(moved.center.y - (0.5 + 500 / 4000)) < 1e-9)
    }

    @Test func frameCoordinatesRoundTrip() {
        let crop = CropGeometry.largest(aspect: 0.8, angle: 8, image: photo, center: SIMD2(0.45, 0.55))
        let rect = crop.frameRect(image: photo)
        let back = CropGeometry.fromFrame(origin: rect.origin, size: rect.size, angle: 8, image: photo)
        #expect(simd_length(back.center - crop.center) < 1e-9)
        #expect(simd_length(back.size - crop.size) < 1e-9)
        let p = SIMD2<Double>(1234, 2345)
        let q = CropGeometry.toFrame(p, angle: 8, image: photo)
        #expect(simd_length(CropGeometry.toPhoto(q, angle: 8, image: photo) - p) < 1e-9)
    }

    @Test func resizingHoldsTheOppositeCornerAndTheAspect() {
        let angle = 4.0
        let crop = CropGeometry.largest(aspect: 1.25, angle: angle, image: photo).fitted(image: photo)
        let rect = crop.frameRect(image: photo)
        let anchor = rect.origin                                 // top left held
        let smaller = CropGeometry.resized(anchor: anchor, to: anchor + rect.size * 0.5, aspect: 1.25,
                                           angle: angle, image: photo, minimumHeight: 50)
        let r = smaller.frameRect(image: photo)
        #expect(simd_length(r.origin - anchor) < 1e-6)
        #expect(abs(r.size.x / r.size.y - 1.25) < 1e-9)
        #expect(abs(r.size.y - rect.size.y * 0.5) < 1e-6)
        // Dragged far past the photo: as large as fits.
        let huge = CropGeometry.resized(anchor: anchor, to: anchor + SIMD2(1e6, 1e6), aspect: 1.25,
                                        angle: angle, image: photo, minimumHeight: 50)
        #expect(huge.fits(image: photo))
    }

    @Test func aStraightCropCopiesPixels() {
        // A 4 × 2 image whose pixels count up.
        let pixels = (0..<24).map { UInt16($0) }
        let image = RenderedImage(width: 4, height: 2, pixels: pixels, orientation: .up)
        let right = CropGeometry(center: SIMD2(0.75, 0.5), size: SIMD2(0.5, 1), angle: 0)
        let cut = image.cropped(right)
        #expect(cut.width == 2 && cut.height == 2)
        #expect(cut.pixels == [6, 7, 8, 9, 10, 11, 18, 19, 20, 21, 22, 23])
        #expect(image.cropped(nil).pixels == pixels)
    }

    @Test func aTurnedCropIsResampledFromTheRightPlace() {
        // A horizontal ramp, turned 90°: the ramp runs down the crop instead.
        let w = 64, h = 64
        var pixels = [UInt16](repeating: 0, count: w * h * 3)
        for y in 0..<h { for x in 0..<w { for c in 0..<3 { pixels[(y * w + x) * 3 + c] = UInt16(x * 1000) } } }
        let image = RenderedImage(width: w, height: h, pixels: pixels, orientation: .up)
        // Turned clockwise, the crop's top comes from up and left on the photo
        // (darker), its bottom from down and right (lighter).
        let turned = image.cropped(CropGeometry(size: SIMD2(0.6, 0.6), angle: 30))
        #expect(turned.width == turned.height)
        let top = turned.pixels[(turned.width / 2) * 3]
        let bottom = turned.pixels[((turned.height - 1) * turned.width + turned.width / 2) * 3]
        #expect(top < bottom)
    }

    @Test func theViewDrawsTheCrop() {
        // A crop of the right half: the view's middle column samples x = 0.75.
        let crop = CropGeometry(center: SIMD2(0.75, 0.5), size: SIMD2(0.5, 1), angle: 0)
        let placement = ViewPlacement(sceneWidth: 200, sceneHeight: 100, orientation: .up,
                                      region: (0, 0, 100, 200), crop: crop)
        let middle = placement.sceneCoordinate(x: 50, y: 100)
        #expect(abs(middle.x - 0.75) < 0.01 && abs(middle.y - 0.5) < 0.01)
        #expect(abs(placement.imageRect.width - placement.imageRect.height) < 1e-6)  // 100 × 100 px drawn
        // Turned clockwise: the view's top center comes from left of the photo's center line.
        let turned = ViewPlacement(sceneWidth: 200, sceneHeight: 100, orientation: .up,
                                   region: (0, 0, 100, 100),
                                   crop: CropGeometry.largest(aspect: 1, angle: 10, image: SIMD2(200, 100)))
        let top = turned.sceneCoordinate(x: 50, y: Int(turned.imageRect.minY) + 1)
        #expect(top.x < 0.5)
    }
}

@Suite("Crop on turned photos")
struct TurnedPhotoCropTests {
    /// A vertical photo stored on its side: the crop is on the upright
    /// photo, so the view's top and bottom edges land on the crop's.
    @Test(arguments: [RawOrientation.rotatedLeft, .rotatedRight, .upsideDown, .up])
    func theViewShowsOnlyTheCrop(orientation: RawOrientation) {
        let crop = CropGeometry(center: SIMD2(0.5, 0.084 + 0.888 / 2), size: SIMD2(1, 0.888), angle: 0)
        let turned = orientation == .rotatedLeft || orientation == .rotatedRight
        let (w, h) = turned ? (300, 200) : (200, 300)       // upright: 200 × 300
        let placement = ViewPlacement(sceneWidth: w, sceneHeight: h, orientation: orientation,
                                      region: (0, 0, 1000, 1000), crop: crop)
        let r = placement.imageRect
        // Drawn 200 × 266: shaped as the crop.
        #expect(abs(r.width / r.height - 200.0 / (300 * 0.888)) < 1e-6)
        // The upright point each drawn corner samples.
        func upright(_ x: Double, _ y: Double) -> SIMD2<Float> {
            let uv = placement.sceneCoordinate(x: Int(x), y: Int(y))
            return switch orientation {
            case .up: uv
            case .upsideDown: SIMD2(1 - uv.x, 1 - uv.y)
            case .rotatedLeft: SIMD2(uv.y, 1 - uv.x)
            case .rotatedRight: SIMD2(1 - uv.y, uv.x)
            }
        }
        let top = upright(r.midX, r.minY), bottom = upright(r.midX, r.maxY - 1)
        #expect(abs(top.y - 0.084) < 0.01, "top \(top)")
        #expect(abs(bottom.y - 0.972) < 0.01, "bottom \(bottom)")
    }

    // MARK: Quarter turns

    @Test func aQuarterTurnKeepsFramingTheSamePartOfThePhoto() {
        // The top left of a landscape photo is the top right once it is
        // turned clockwise, and the bottom left once turned the other way.
        let crop = CropGeometry(center: SIMD2(0.25, 0.25), size: SIMD2(0.4, 0.3), angle: 5)
        let right = crop.quarterTurned(clockwise: true)
        #expect(right.center == SIMD2(0.75, 0.25))
        #expect(right.size == SIMD2(0.3, 0.4))
        #expect(right.angle == 5)
        let left = crop.quarterTurned(clockwise: false)
        #expect(left.center == SIMD2(0.25, 0.75))
        // The same pixels: its size on the turned photo is its size turned.
        let photo = SIMD2<Double>(6000, 4000), turnedPhoto = SIMD2(photo.y, photo.x)
        let before = crop.pixelSize(image: photo), after = right.pixelSize(image: turnedPhoto)
        #expect(abs(after.x - before.y) < 1e-9 && abs(after.y - before.x) < 1e-9)
    }

    @Test func turnsUndoEachOther() {
        let crop = CropGeometry(center: SIMD2(0.3, 0.6), size: SIMD2(0.5, 0.2), angle: -3)
        #expect(crop.quarterTurned(clockwise: true).quarterTurned(clockwise: false) == crop)
        var g = crop
        for _ in 0..<4 { g = g.quarterTurned(clockwise: true) }
        #expect(simd_length(g.center - crop.center) < 1e-12 && g.size == crop.size)
    }

    @Test func aRotationTurnsTheRenderedImage() {
        // A 2 × 1 image, red then blue, from a camera that held it level.
        let pixels: [UInt16] = [65535, 0, 0, 0, 0, 65535]
        let scene = RawOrientation.up
        let right = RenderedImage(width: 2, height: 1, pixels: pixels, orientation: scene.turned(by: 1)).upright()
        #expect(right.width == 1 && right.height == 2)
        #expect(Array(right.pixels[0..<3]) == [65535, 0, 0], "red at the top once turned right")
        let left = RenderedImage(width: 2, height: 1, pixels: pixels, orientation: scene.turned(by: -1)).upright()
        #expect(Array(left.pixels[0..<3]) == [0, 0, 65535], "blue at the top once turned left")
    }

    @Test func turningAddsToTheCamerasOrientation() {
        #expect(RawOrientation.rotatedRight.turned(by: 1) == .upsideDown)
        #expect(RawOrientation.rotatedLeft.turned(by: 1) == .up)
        #expect(RawOrientation.up.turned(by: -1) == .rotatedLeft)
        #expect(RawOrientation.upsideDown.turned(by: 6) == .up)
        for o in [RawOrientation.up, .rotatedRight, .upsideDown, .rotatedLeft] {
            #expect(RawOrientation(quarterTurns: o.quarterTurns) == o)
        }
    }
}
