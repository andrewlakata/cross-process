import Foundation
import simd

/// A crop with straightening, on the upright photo. The crop is a rectangle
/// turned with the photo: positive `angle` turns the photo clockwise under
/// it. Resolution-free, so the same crop fits the preview, a thumbnail and
/// the full-size export.
public struct CropGeometry: Equatable, Sendable {
    /// The crop's center: 0...1 across the upright photo's width and height.
    public var center: SIMD2<Double>
    /// The crop's width and height, as fractions of the upright photo's
    /// width and height (more than 1 only to show the whole turned photo).
    public var size: SIMD2<Double>
    /// Degrees, -45...45; positive turns the photo clockwise.
    public var angle: Double

    public init(center: SIMD2<Double> = SIMD2(0.5, 0.5), size: SIMD2<Double> = SIMD2(1, 1), angle: Double = 0) {
        self.center = center
        self.size = size
        self.angle = angle
    }

    public static let whole = CropGeometry()

    /// No crop and no turn.
    public var isWhole: Bool {
        abs(angle) < 1e-6 && abs(center.x - 0.5) < 1e-6 && abs(center.y - 0.5) < 1e-6
            && abs(size.x - 1) < 1e-6 && abs(size.y - 1) < 1e-6
    }

    /// The same crop on the photo turned a quarter, clockwise or not: it
    /// turns with the photo, so it frames the same part of it, and its
    /// straightening stays as it was.
    public func quarterTurned(clockwise: Bool) -> CropGeometry {
        CropGeometry(center: clockwise ? SIMD2(1 - center.y, center.x) : SIMD2(center.y, 1 - center.x),
                     size: SIMD2(size.y, size.x), angle: angle)
    }

    // MARK: The turned frame

    /// The crop's horizontal and vertical axes on the photo (y down): the
    /// photo turns clockwise, so the crop turns the other way on it.
    public static func axes(angle: Double) -> (x: SIMD2<Double>, y: SIMD2<Double>) {
        let a = -angle * .pi / 180
        return (SIMD2(cos(a), sin(a)), SIMD2(-sin(a), cos(a)))
    }

    /// The whole photo turned by `angle`, framed: what the crop tool shows.
    /// `image` is the upright photo's size in pixels.
    public static func turnedWhole(angle: Double, image: SIMD2<Double>) -> CropGeometry {
        CropGeometry(size: frameSize(angle: angle, image: image) / image, angle: angle)
    }

    /// The size of the box around the photo turned by `angle`, in pixels.
    public static func frameSize(angle: Double, image: SIMD2<Double>) -> SIMD2<Double> {
        let a = angle * .pi / 180, c = abs(cos(a)), s = abs(sin(a))
        return SIMD2(c * image.x + s * image.y, s * image.x + c * image.y)
    }

    /// The crop's size in pixels of the upright photo.
    public func pixelSize(image: SIMD2<Double>) -> SIMD2<Double> { size * image }

    /// Width over height, in pixels.
    public func aspect(image: SIMD2<Double>) -> Double {
        let p = pixelSize(image: image)
        return p.x / max(p.y, 1e-9)
    }

    /// The crop's corners on the photo, in pixels: top left, top right,
    /// bottom right, bottom left.
    public func corners(image: SIMD2<Double>) -> [SIMD2<Double>] {
        let (ax, ay) = Self.axes(angle: angle)
        let c = center * image, half = pixelSize(image: image) / 2
        return [(-1.0, -1.0), (1, -1), (1, 1), (-1, 1)].map { sx, sy in
            c + ax * (sx * half.x) + ay * (sy * half.y)
        }
    }

    /// Whether the whole crop lies on the photo.
    public func fits(image: SIMD2<Double>) -> Bool {
        let tolerance = 1e-6 * max(image.x, image.y)
        return corners(image: image).allSatisfy {
            $0.x >= -tolerance && $0.y >= -tolerance && $0.x <= image.x + tolerance && $0.y <= image.y + tolerance
        }
    }

    // MARK: Making crops that fit

    /// The largest crop of this width-to-height ratio (in pixels) at this
    /// angle with its center at `center`, that stays on the photo.
    public static func largest(aspect: Double, angle: Double, image: SIMD2<Double>,
                               center: SIMD2<Double> = SIMD2(0.5, 0.5)) -> CropGeometry {
        let c = clampCenter(center) * image
        let (ax, ay) = axes(angle: angle)
        // Corners at scale k: c ± ax·(aspect·k/2) ± ay·(k/2), k the height in pixels.
        let offsets = [(-1.0, -1.0), (1, -1), (1, 1), (-1, 1)].map { sx, sy in
            ax * (sx * aspect / 2) + ay * (sy / 2)
        }
        let k = maxStep(from: Array(repeating: c, count: 4), along: offsets, image: image)
        let height = k.isFinite ? k : image.y
        return CropGeometry(center: c / image, size: SIMD2(aspect * height, height) / image, angle: angle)
    }

    /// This crop made to fit at its own angle: shrunk about its center.
    public func fitted(image: SIMD2<Double>) -> CropGeometry {
        var g = self
        g.center = Self.clampCenter(center)
        let most = Self.largest(aspect: aspect(image: image), angle: angle, image: image, center: g.center)
        if most.size.y < g.size.y { g.size = most.size }
        return g
    }

    /// The same crop at a new angle: the largest that fits if it was the
    /// largest before, else as it was, shrunk to fit.
    public func turned(to newAngle: Double, image: SIMD2<Double>) -> CropGeometry {
        let a = aspect(image: image)
        let wasLargest = Self.largest(aspect: a, angle: angle, image: image, center: center).size.y
            <= size.y * 1.005
        var g = self
        g.angle = newAngle
        if wasLargest {
            g = Self.largest(aspect: a, angle: newAngle, image: image, center: center)
            // A crop off center may now have room to grow back toward it.
            if !g.fits(image: image) { g = g.fitted(image: image) }
            return g
        }
        return g.fitted(image: image)
    }

    // MARK: In the crop tool's frame

    /// Points in the crop tool's frame (the turned whole photo, in pixels,
    /// top left at 0) to and from the upright photo's pixels.
    public static func toPhoto(_ q: SIMD2<Double>, angle: Double, image: SIMD2<Double>) -> SIMD2<Double> {
        let (ax, ay) = axes(angle: angle)
        let frame = frameSize(angle: angle, image: image)
        return image / 2 + ax * (q.x - frame.x / 2) + ay * (q.y - frame.y / 2)
    }

    public static func toFrame(_ p: SIMD2<Double>, angle: Double, image: SIMD2<Double>) -> SIMD2<Double> {
        let (ax, ay) = axes(angle: angle)
        let frame = frameSize(angle: angle, image: image)
        let d = p - image / 2
        return frame / 2 + SIMD2(simd_dot(d, ax), simd_dot(d, ay))
    }

    /// The crop as an upright rectangle in the crop tool's frame, in pixels:
    /// origin (top left) and size.
    public func frameRect(image: SIMD2<Double>) -> (origin: SIMD2<Double>, size: SIMD2<Double>) {
        let size = pixelSize(image: image)
        let c = Self.toFrame(center * image, angle: angle, image: image)
        return (c - size / 2, size)
    }

    /// The crop whose rectangle in the crop tool's frame is this one.
    public static func fromFrame(origin: SIMD2<Double>, size: SIMD2<Double>, angle: Double,
                                 image: SIMD2<Double>) -> CropGeometry {
        let c = toPhoto(origin + size / 2, angle: angle, image: image)
        return CropGeometry(center: c / image, size: size / image, angle: angle)
    }

    /// Moved by `delta` (pixels, in the crop tool's frame) as far as it can
    /// go while staying on the photo; slides along an edge it meets.
    public func moved(by delta: SIMD2<Double>, image: SIMD2<Double>) -> CropGeometry {
        let (ax, ay) = Self.axes(angle: angle)
        var g = self
        // Across, then down, each as far as the photo allows.
        for step in [ax * delta.x, ay * delta.y] where simd_length(step) > 0 {
            let corners = g.corners(image: image)
            let t = min(1, Self.maxStep(from: corners, along: Array(repeating: step, count: 4), image: image))
            g.center += step * max(0, t) / image
        }
        return g
    }

    /// Resized with one corner held still: `anchor` and `to` are points in
    /// the crop tool's frame (pixels). Keeps `aspect` (width over height) and
    /// stops where the crop would leave the photo or grow past the pointer.
    public static func resized(anchor: SIMD2<Double>, to point: SIMD2<Double>, aspect: Double, angle: Double,
                               image: SIMD2<Double>, minimumHeight: Double) -> CropGeometry {
        let d = point - anchor
        let sx: Double = d.x < 0 ? -1 : 1, sy: Double = d.y < 0 ? -1 : 1
        // The height the pointer asks for: whichever side reaches further.
        var height = max(abs(d.y), abs(d.x) / aspect)
        // Its corners from the anchor, per unit of height.
        let unit = [SIMD2<Double>(0, 0), SIMD2(sx * aspect, 0), SIMD2(sx * aspect, sy), SIMD2(0, sy)]
        let anchorOnPhoto = toPhoto(anchor, angle: angle, image: image)
        let (ax, ay) = axes(angle: angle)
        let along = unit.map { ax * $0.x + ay * $0.y }
        let most = maxStep(from: Array(repeating: anchorOnPhoto, count: 4), along: along, image: image)
        height = max(min(height, most.isFinite ? most : height), min(minimumHeight, most))
        let size = SIMD2(aspect * height, height)
        let origin = SIMD2(sx < 0 ? anchor.x - size.x : anchor.x, sy < 0 ? anchor.y - size.y : anchor.y)
        return fromFrame(origin: origin, size: size, angle: angle, image: image)
    }

    // MARK: Helpers

    static func clampCenter(_ c: SIMD2<Double>) -> SIMD2<Double> {
        simd_clamp(c, SIMD2(0, 0), SIMD2(1, 1))
    }

    /// The largest t ≥ 0 that keeps every `points[i] + t · directions[i]`
    /// on the photo (`.infinity` if nothing stops them). Points start on it.
    static func maxStep(from points: [SIMD2<Double>], along directions: [SIMD2<Double>],
                        image: SIMD2<Double>) -> Double {
        var t = Double.infinity
        for (p, d) in zip(points, directions) {
            for axis in 0..<2 {
                if d[axis] > 1e-12 { t = min(t, (image[axis] - p[axis]) / d[axis]) }
                if d[axis] < -1e-12 { t = min(t, -p[axis] / d[axis]) }
            }
        }
        return max(0, t)
    }
}

extension RenderedImage {
    /// The crop of this upright image: straight crops copy pixels, turned
    /// ones are resampled bilinearly. nil or the whole image returns it as is.
    public func cropped(_ crop: CropGeometry?) -> RenderedImage {
        guard let crop, !crop.isWhole, orientation == .up else { return self }
        let image = SIMD2(Double(width), Double(height))
        let out = crop.pixelSize(image: image)
        let W = max(1, Int(out.x.rounded())), H = max(1, Int(out.y.rounded()))
        var result = [UInt16](repeating: 0, count: W * H * 3)
        let source = pixels
        if abs(crop.angle) < 1e-9 {
            let x0 = min(max(0, Int((crop.center.x * image.x - Double(W) / 2).rounded())), width - W)
            let y0 = min(max(0, Int((crop.center.y * image.y - Double(H) / 2).rounded())), height - H)
            result.withUnsafeMutableBufferPointer { dst in
                source.withUnsafeBufferPointer { src in
                    for y in 0..<H {
                        let s = ((y0 + y) * width + x0) * 3
                        dst.baseAddress!.advanced(by: y * W * 3)
                            .update(from: src.baseAddress!.advanced(by: s), count: W * 3)
                    }
                }
            }
            return RenderedImage(width: W, height: H, pixels: result, orientation: .up)
        }
        let (ax, ay) = CropGeometry.axes(angle: crop.angle)
        let c = crop.center * image
        // Output pixel centers to source coordinates (pixel centers at +0.5).
        let stepX = ax * (out.x / Double(W)), stepY = ay * (out.y / Double(H))
        let origin = c - ax * (out.x / 2) - ay * (out.y / 2) + stepX * 0.5 + stepY * 0.5 - SIMD2(0.5, 0.5)
        let w = width, h = height
        result.withUnsafeMutableBufferPointer { dst in
            source.withUnsafeBufferPointer { src in
                DispatchQueue.concurrentPerform(iterations: H) { y in
                    var p = origin + stepY * Double(y)
                    var d = y * W * 3
                    for _ in 0..<W {
                        let fx = min(max(p.x, 0), Double(w - 1)), fy = min(max(p.y, 0), Double(h - 1))
                        let x0 = min(Int(fx), w - 2 < 0 ? 0 : w - 2), y0 = min(Int(fy), h - 2 < 0 ? 0 : h - 2)
                        let tx = fx - Double(x0), ty = fy - Double(y0)
                        let i00 = (y0 * w + x0) * 3, i10 = i00 + (w > 1 ? 3 : 0)
                        let i01 = i00 + (h > 1 ? w * 3 : 0), i11 = i01 + (w > 1 ? 3 : 0)
                        for ch in 0..<3 {
                            let top = Double(src[i00 + ch]) * (1 - tx) + Double(src[i10 + ch]) * tx
                            let bottom = Double(src[i01 + ch]) * (1 - tx) + Double(src[i11 + ch]) * tx
                            dst[d + ch] = UInt16(min(65535, max(0, (top * (1 - ty) + bottom * ty).rounded())))
                        }
                        d += 3
                        p += stepX
                    }
                }
            }
        }
        return RenderedImage(width: W, height: H, pixels: result, orientation: .up)
    }
}
