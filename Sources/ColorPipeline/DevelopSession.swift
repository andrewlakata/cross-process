import CoreGraphics
import Foundation
import Lenses
import Metal
import RawDecode
import simd

/// A scene-linear image on the GPU: white balanced, highlights rebuilt,
/// demosaiced (or binned), still in camera RGB, stored as float16.
/// Everything after it (exposure, contrast, look, display transform) is the
/// develop step, cheap enough to rerun on every slider move.
public final class SceneImage: @unchecked Sendable {
    public let texture: MTLTexture
    /// 1 at full resolution; n when each pixel bins n × n photosites.
    public let factor: Int
    /// The white balance applied to the CFA; develop uses its camera matrix.
    public let balance: WhiteBalanceSolution
    public let orientation: RawOrientation
    let ceiling: Double
    let key: SceneKey
    /// The session that built it: a scene image never stands in for another photo's.
    let source: UUID
    /// A finished image (a JPEG), already through a display transform: it
    /// develops so that no edits give it back as it was.
    public let displayReferred: Bool
    /// The lens's corrections, from the session that built it.
    public let lens: LensProfile?

    public var width: Int { texture.width }
    public var height: Int { texture.height }

    init(texture: MTLTexture, factor: Int, balance: WhiteBalanceSolution, orientation: RawOrientation,
         ceiling: Double, key: SceneKey, source: UUID, displayReferred: Bool = false, lens: LensProfile? = nil) {
        self.displayReferred = displayReferred
        self.lens = lens
        self.texture = texture
        self.factor = factor
        self.balance = balance
        self.orientation = orientation
        self.ceiling = ceiling
        self.key = key
        self.source = source
    }
}

/// The settings a scene image depends on. Anything else is develop-time.
struct SceneKey: Equatable {
    var whiteBalance: WhiteBalanceSetting
    var recoverHighlights: Bool
    var noiseReduction: NoiseReduction

    init(_ settings: DevelopSettings) {
        whiteBalance = settings.whiteBalance
        recoverHighlights = settings.highlightRecovery
        noiseReduction = settings.noiseReduction
    }

    /// Whether the prepared CFA for one serves the other: noise reduction
    /// comes after it.
    func sharesCFA(_ other: SceneKey) -> Bool {
        whiteBalance == other.whiteBalance && recoverHighlights == other.recoverHighlights
    }
}

/// One raw file resident on the GPU, the render engine behind the develop
/// view and export. The photosites are uploaded once. The prepared CFA (black
/// level, white balance, highlight recovery) is kept until white balance or
/// recovery changes, and the screen-sized scene image until that or the
/// preview size changes; two of each, for a before/after compare. Moving any
/// other slider only reruns develop.
///
/// Thread-safe: scene images can be built on a background queue while the
/// main thread draws the last one.
public final class DevelopSession: @unchecked Sendable {
    public let pipeline: ColorPipeline
    /// The raw's description; its photosites live on the GPU only.
    public let info: RawSensorData
    /// What's known of its lens's corrections (`LensProfile.find`); nil for
    /// none, and for a finished image.
    public let lens: LensProfile?

    /// A raw's photosites, or a finished image's pixels (linear Rec. 2020).
    private let photosites: MTLBuffer?
    private let image: MTLTexture?
    /// Made from a finished image (a JPEG) rather than a raw.
    public var isDisplayImage: Bool { image != nil }
    private let id = UUID()
    private let lock = NSLock()
    /// The most recently used first; two, so a before/after compare with
    /// different white balance does not rebuild on every toggle.
    private var prepared: [(key: SceneKey, cfa: MTLBuffer, balance: WhiteBalanceSolution, ceiling: Double)] = []
    /// The raw's noise (`ColorPipeline.noiseLevel`), once measured.
    private var noise: Float?
    private var cachedScenes: [SceneImage] = []
    private static let cacheLimit = 2
    /// How many times the CFA has been prepared; tests check the caching.
    private(set) var preparations = 0

    public init(pipeline: ColorPipeline, raw: RawSensorData, lens: LensProfile? = nil) throws {
        self.pipeline = pipeline
        self.lens = lens
        photosites = try pipeline.uploadPhotosites(raw)
        image = nil
        var info = raw
        info.photosites = []
        self.info = info
    }

    /// A finished image (a JPEG): its pixels uploaded once, upright.
    public init(pipeline: ColorPipeline, image: DisplayImage) throws {
        self.pipeline = pipeline
        photosites = nil
        self.image = try pipeline.uploadImage(image)
        info = RawSensorData(describing: image)
        lens = nil
    }

    /// Lets go of what only slider moves need (the prepared CFA, a float per
    /// photosite) and keeps the photosites and the latest scene image, so a
    /// photo kept ready beside the open one shows at once and costs less.
    public func trim() {
        lock.lock()
        defer { lock.unlock() }
        prepared.removeAll()
        cachedScenes = Array(cachedScenes.prefix(1))
    }

    /// The bin factor for a preview whose long edge covers `longEdge` pixels:
    /// the largest that still leaves at least that many, so the view only
    /// ever scales the scene image down, by less than 2×.
    public static func binFactor(width: Int, height: Int, fitting longEdge: Int) -> Int {
        guard longEdge > 0 else { return 1 }
        return max(1, max(width, height) / longEdge)
    }

    public func binFactor(fitting longEdge: Int) -> Int {
        Self.binFactor(width: info.width, height: info.height, fitting: longEdge)
    }

    /// Whether `scene(settings:factor:)` would return `scene` unchanged:
    /// built by this session, for these settings, at this size.
    /// Whether this session built the scene image (it shows this photo).
    public func built(_ scene: SceneImage?) -> Bool { scene?.source == id }

    public func isCurrent(_ scene: SceneImage?, settings: DevelopSettings, factor: Int) -> Bool {
        guard let scene else { return false }
        return scene.source == id && scene.key == SceneKey(settings) && scene.factor == factor
    }

    /// The scene image for these settings at 1/factor size, built on the GPU
    /// if the cached one does not match. Blocks until the GPU is done.
    public func scene(settings: DevelopSettings, factor: Int) throws -> SceneImage {
        lock.lock()
        defer { lock.unlock() }
        if let i = cachedScenes.firstIndex(where: { isCurrent($0, settings: settings, factor: factor) }) {
            let scene = cachedScenes.remove(at: i)
            cachedScenes.insert(scene, at: 0)
            return scene
        }
        let scene = try makeScene(settings, factor: factor)
        // Same settings at another size replace the old one rather than
        // crowding out the other side of a compare.
        cachedScenes.removeAll { $0.key == scene.key }
        cachedScenes.insert(scene, at: 0)
        cachedScenes = Array(cachedScenes.prefix(Self.cacheLimit))
        return scene
    }

    /// A full-resolution render for export. Not cached: at 45 MP the scene
    /// image alone is 366 MB.
    public func export(settings: DevelopSettings) throws -> RenderedImage {
        lock.lock()
        let scene: SceneImage
        do {
            scene = try makeScene(settings, factor: 1)
        } catch {
            lock.unlock()
            throw error
        }
        lock.unlock()
        return try pipeline.developed(scene, settings: settings)
    }

    /// A small render whose long edge covers `longEdge` pixels, for a
    /// thumbnail. Not cached, so it never displaces the preview's scene; the
    /// prepared CFA is shared with the preview when the settings match.
    public func thumbnail(settings: DevelopSettings, longEdge: Int) throws -> RenderedImage {
        lock.lock()
        let scene: SceneImage
        do {
            scene = try makeScene(settings, factor: binFactor(fitting: longEdge))
        } catch {
            lock.unlock()
            throw error
        }
        lock.unlock()
        return try pipeline.developed(scene, settings: settings)
    }

    /// Develops a scene image and reads it back; the preview at preview size.
    public func developed(_ scene: SceneImage, settings: DevelopSettings) throws -> RenderedImage {
        try pipeline.developed(scene, settings: settings)
    }

    private func makeScene(_ settings: DevelopSettings, factor: Int) throws -> SceneImage {
        let key = SceneKey(settings)
        if let image {
            // Nothing to prepare: white balance is a matrix in develop, and
            // the image only needs shrinking for a preview.
            let texture = factor == 1 ? image : try pipeline.shrink(image, factor: factor)
            return SceneImage(texture: texture, factor: factor, balance: .forImage(settings.whiteBalance),
                              orientation: .up, ceiling: 1, key: key, source: id, displayReferred: true)
        }
        guard let photosites else { throw ColorPipelineError.gpu("no image") }
        if let i = prepared.firstIndex(where: { $0.key.sharesCFA(key) }) {
            prepared.insert(prepared.remove(at: i), at: 0)
        } else {
            // Free the oldest CFA before allocating a new one.
            if prepared.count >= Self.cacheLimit { prepared.removeLast() }
            let balance = WhiteBalanceSolution(xyzToCamera: info.xyzToCamera,
                                               asShotMultipliers: info.cameraWhiteBalance,
                                               setting: settings.whiteBalance)
            let cfa = try pipeline.prepareCFA(info, photosites: photosites, multipliers: balance.multipliers,
                                              recoverHighlights: settings.highlightRecovery)
            let ceiling = ColorPipeline.highlightCeiling(multipliers: balance.multipliers,
                                                         recoverHighlights: settings.highlightRecovery)
            prepared.insert((key, cfa, balance, ceiling), at: 0)
            preparations += 1
        }
        let p = prepared[0]
        let texture = try pipeline.sceneTexture(cfa: p.cfa, info: info, factor: factor)
        if settings.noiseReduction.isOn {
            // Measured once: white balance hardly changes it.
            let level = try noise ?? pipeline.noiseLevel(cfa: p.cfa, info: info, ceiling: p.ceiling)
            noise = level
            try pipeline.denoise(texture, settings.noiseReduction, noise: level, factor: factor)
        }
        return SceneImage(texture: texture, factor: factor, balance: p.balance, orientation: info.orientation,
                          ceiling: p.ceiling, key: key, source: id, lens: lens)
    }
}

/// Where a scene image sits in a drawable: aspect-fit inside a margin within
/// a region of it (the whole drawable, or one side of a compare), turned
/// upright by the camera's orientation. Maps each drawable pixel to the scene
/// texture coordinate the develop view samples.
public struct ViewPlacement: Sendable {
    /// Drawable pixel (x, y, 1) to texture u and v; the pixel center's 0.5
    /// is folded into the offsets.
    var u: SIMD4<Float>
    var v: SIMD4<Float>
    /// Linear Display P3, around the image.
    var background: SIMD4<Float>
    /// The drawable pixels this placement writes: x0, y0, x1, y1.
    var region: SIMD4<UInt32>
    /// The image's rectangle in the drawable, in pixels.
    public let imageRect: CGRect
    /// The point of the upright image (0...1 on each axis) at the region's
    /// center, after keeping the image against the region's edges.
    public let center: SIMD2<Double>

    public init(sceneWidth: Int, sceneHeight: Int, orientation: RawOrientation,
                drawableWidth: Int, drawableHeight: Int, margin: Double = 0,
                background: SIMD3<Float> = .zero) {
        self.init(sceneWidth: sceneWidth, sceneHeight: sceneHeight, orientation: orientation,
                  region: (0, 0, drawableWidth, drawableHeight), margin: margin, background: background)
    }

    /// Placement inside `region` (x, y, width, height) of the drawable.
    ///
    /// With no `scale` the image fits inside the margin, with `bottomMargin`
    /// (if given) in place of it at the bottom, for controls drawn over the
    /// view there. With a scale, it is
    /// drawn at `scale` drawable pixels per scene pixel, with `center` (a
    /// point of the upright image, 0...1) at the region's center; an image
    /// larger than the region is kept against its edges, and a smaller one
    /// is centered.
    ///
    /// With a `crop`, the crop is what is drawn (and what `center` and
    /// `imageRect` refer to): the upright photo turned and cut to it.
    public init(sceneWidth: Int, sceneHeight: Int, orientation: RawOrientation,
                region: (x: Int, y: Int, width: Int, height: Int), margin: Double = 0,
                bottomMargin: Double? = nil, background: SIMD3<Float> = .zero, scale: Double? = nil,
                center: SIMD2<Double> = SIMD2(0.5, 0.5), crop: CropGeometry? = nil) {
        let turned = orientation == .rotatedLeft || orientation == .rotatedRight
        let photo = SIMD2(Double(turned ? sceneHeight : sceneWidth), Double(turned ? sceneWidth : sceneHeight))
        let crop = crop ?? .whole
        let drawn = crop.pixelSize(image: photo)
        let iw = drawn.x, ih = drawn.y
        let W = Double(region.width), H = Double(region.height)
        let bottom = bottomMargin ?? margin
        let fit = max(1e-6, min((W - 2 * margin) / iw, (H - margin - bottom) / ih))
        let k = scale.map { max(1e-6, $0) } ?? fit
        var at = SIMD2(0.5, 0.5)
        if scale != nil {
            for (axis, size, span) in [(0, iw * k, W), (1, ih * k, H)] where size > span {
                let half = span / 2 / size
                at[axis] = min(max(center[axis], half), 1 - half)
            }
        }
        self.center = at
        // Fitted, the image is centered in the space between the margins.
        let middle = scale == nil ? (margin + H - bottom) / 2 : H / 2
        let ox = Double(region.x) + W / 2 - at.x * iw * k, oy = Double(region.y) + middle - at.y * ih * k
        self.region = SIMD4(UInt32(max(0, region.x)), UInt32(max(0, region.y)),
                            UInt32(max(0, region.x + region.width)), UInt32(max(0, region.y + region.height)))
        imageRect = CGRect(x: ox, y: oy, width: iw * k, height: ih * k)
        // The crop's own coordinates (0...1 across it): s = a·x + b, t = c·y + d.
        let a = 1 / (iw * k), b = (0.5 - ox) / (iw * k)
        let c = 1 / (ih * k), d = (0.5 - oy) / (ih * k)
        // On the upright photo (0...1): its center plus the crop's turned axes.
        let (ax, ay) = CropGeometry.axes(angle: crop.angle)
        let mid = crop.center * photo
        let Su = SIMD3(ax.x * iw * a, ay.x * ih * c, mid.x + ax.x * iw * (b - 0.5) + ay.x * ih * (d - 0.5)) / photo.x
        let Sv = SIMD3(ax.y * iw * a, ay.y * ih * c, mid.y + ax.y * iw * (b - 0.5) + ay.y * ih * (d - 0.5)) / photo.y
        let one = SIMD3<Double>(0, 0, 1)
        let (U, V): (SIMD3<Double>, SIMD3<Double>) = switch orientation {
        case .up: (Su, Sv)
        case .upsideDown: (one - Su, one - Sv)
        // Display turns the sensor image 90° counterclockwise: the sensor's
        // right edge is the top.
        case .rotatedLeft: (one - Sv, Su)
        case .rotatedRight: (Sv, one - Su)
        }
        u = SIMD4(SIMD3<Float>(U), 0)
        v = SIMD4(SIMD3<Float>(V), 0)
        self.background = SIMD4(background, 1)
    }

    /// The scene texture coordinate the view samples for a drawable pixel;
    /// outside 0...1 the pixel shows the background.
    public func sceneCoordinate(x: Int, y: Int) -> SIMD2<Float> {
        let at = SIMD3<Float>(Float(x), Float(y), 1)
        return SIMD2(simd_dot(SIMD3(u.x, u.y, u.z), at), simd_dot(SIMD3(v.x, v.y, v.z), at))
    }
}
