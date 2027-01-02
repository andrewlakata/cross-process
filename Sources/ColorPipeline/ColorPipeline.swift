import Foundation
import Lenses
import Metal
import RawDecode
import simd

/// The develop settings the pipeline understands so far.
public struct DevelopSettings: Equatable, Sendable {
    /// Stops, -5...5, on top of the baseline.
    public var exposureEV: Float
    /// Added to every render, so the exposure slider's 0 gives a normal
    /// brightness. Raw files are exposed to protect highlights, so a straight
    /// rendering is dark; measured on a ColorChecker against Lightroom's
    /// default rendering of the same Nikon Z 9 frames.
    public var baselineExposureEV: Float
    /// -100...100.
    public var contrast: Float
    /// -100...100 each: the tone curve's shadows and highlights, and its
    /// white and black ends.
    public var highlights: Float = 0
    public var shadows: Float = 0
    public var whites: Float = 0
    public var blacks: Float = 0
    public var whiteBalance: WhiteBalanceSetting
    /// Rebuild clipped channels from the ones that did not clip.
    public var highlightRecovery: Bool
    /// A creative look, and how strongly to apply it (0...2, 1 as designed).
    public var look: Look?
    public var lookAmount: Float
    /// Straighten and crop, applied to the upright photo; nil for none. Not
    /// part of the scene: the view draws it, and renders read back whole
    /// are cut with `RenderedImage.cropped`.
    public var crop: CropGeometry?
    /// Quarter turns clockwise, 0...3, on top of the camera's orientation:
    /// the render comes out turned by both. The crop is on the photo as
    /// turned.
    public var rotation = 0
    /// Selective color and the tone curve, last of all.
    public var colorMixer = ColorMixer()
    public var toneCurve = ToneCurve()
    /// Split toning, after Selective Color and Black & White.
    public var splitToning = SplitToning()
    /// Sharpening, first of all: on the scene image, before exposure and tone.
    public var sharpening = Sharpening()
    /// Luminance and colour noise reduction, for raws.
    public var noiseReduction = NoiseReduction()
    /// Lens corrections to apply, from what the session knows of the lens
    /// (`DevelopSession.lens`): before everything, as the scene is read.
    public var lens = LensCorrectionOptions()
    /// Black and white, by luminance after the look and Selective Color (so
    /// its luminance sliders act as colour filters). A black and white look
    /// is grey whatever this says.
    public var blackAndWhite = false
    /// -100 (grey) ... 100: OKLab chroma, keeping hue and lightness, with
    /// Selective Color.
    public var saturation: Float = 0
    /// -100...100: like saturation, but most on muted colours and gentle on
    /// skin (see `ColorMixer.vibranceGain`).
    public var vibrance: Float = 0

    public static let defaultBaselineExposureEV: Float = 1.25

    public init(exposureEV: Float = 0, contrast: Float = 0, whiteBalance: WhiteBalanceSetting = .asShot,
                highlightRecovery: Bool = true, look: Look? = nil, lookAmount: Float = 1,
                baselineExposureEV: Float = defaultBaselineExposureEV) {
        self.exposureEV = exposureEV
        self.baselineExposureEV = baselineExposureEV
        self.contrast = contrast
        self.whiteBalance = whiteBalance
        self.highlightRecovery = highlightRecovery
        self.look = look
        self.lookAmount = lookAmount
    }

    /// Film grain: 0...100 (0 is none), its size as an ISO (20...6400), and
    /// how much it fades toward black and white (0...100). `grainSeed`
    /// picks the photo's own pattern (see `Grain.seed(forName:)`).
    public var grainAmount: Float = 0
    public var grainSize: Float = Grain.defaultSize
    public var grainMidtonesBias: Float = Grain.defaultMidtonesBias
    public var grainSeed: UInt32 = 0

    /// The tone sliders as the display transform takes them.
    public var tones: SIMD4<Double> {
        DisplayTransform.tones(shadows: Double(shadows), highlights: Double(highlights),
                               whites: Double(whites), blacks: Double(blacks))
    }

    /// The exposure the pipeline applies: slider plus baseline.
    public var totalExposureEV: Float { exposureEV + baselineExposureEV }
}

/// Display-referred output: Display P3 primaries, sRGB transfer curve,
/// 16 bits per channel, interleaved RGB.
public struct RenderedImage: Sendable {
    public var width: Int
    public var height: Int
    public var pixels: [UInt16]
    public var orientation: RawOrientation

    /// The same image turned upright, as the preview shows it.
    public func upright() -> RenderedImage {
        guard orientation != .up else { return self }
        let turned = orientation == .rotatedLeft || orientation == .rotatedRight
        let W = turned ? height : width, H = turned ? width : height
        var out = [UInt16](repeating: 0, count: W * H * 3)
        for y in 0..<H {
            for x in 0..<W {
                let (sx, sy): (Int, Int) = switch orientation {
                case .up: (x, y)
                case .upsideDown: (width - 1 - x, height - 1 - y)
                // As ViewPlacement: the sensor's right edge is the top.
                case .rotatedLeft: (width - 1 - y, x)
                case .rotatedRight: (y, height - 1 - x)
                }
                let s = (sy * width + sx) * 3, d = (y * W + x) * 3
                out[d] = pixels[s]; out[d + 1] = pixels[s + 1]; out[d + 2] = pixels[s + 2]
            }
        }
        return RenderedImage(width: W, height: H, pixels: out, orientation: .up)
    }
}

public enum ColorPipelineError: Error, CustomStringConvertible {
    case noMetalDevice
    case shaderCompilation(String)
    case gpu(String)

    public var description: String {
        switch self {
        case .noMetalDevice: "No Metal device available"
        case .shaderCompilation(let m): "Shader compilation failed: \(m)"
        case .gpu(let m): "GPU error: \(m)"
        }
    }
}

/// Raw sensor data to a display-ready image on the GPU:
/// black level and white balance multipliers → highlight recovery → demosaic →
/// camera matrix with CAT16 adaptation → exposure → look (scene stage) →
/// AgX-style display transform → look (display stage) → Display P3 → encoding.
public final class ColorPipeline: @unchecked Sendable {
    /// Bumped whenever rendering changes, so old sidecars can keep their look.
    public static let version = 10

    public let device: MTLDevice
    public let queue: MTLCommandQueue
    let prepare: MTLComputePipelineState
    let highlightStats: MTLComputePipelineState
    let highlightOpposed: MTLComputePipelineState
    let demosaic: MTLComputePipelineState
    let xtransGreen: MTLComputePipelineState
    let xtransRGB: MTLComputePipelineState
    let bin: MTLComputePipelineState
    let shrinkImage: MTLComputePipelineState
    let develop: MTLComputePipelineState
    let developView: MTLComputePipelineState
    let noiseEstimate: MTLComputePipelineState
    let noiseForward: MTLComputePipelineState
    let noisePass: MTLComputePipelineState
    let noiseInverse: MTLComputePipelineState
    private let lookLock = NSLock()
    private var lookCache: (look: Look?, buffers: LookBuffers)?

    public init() throws {
        guard let device = MTLCreateSystemDefaultDevice(),
              let queue = device.makeCommandQueue() else {
            throw ColorPipelineError.noMetalDevice
        }
        let library: MTLLibrary
        do {
            library = try device.makeLibrary(source: shaderSource, options: nil)
        } catch {
            throw ColorPipelineError.shaderCompilation(String(describing: error))
        }
        func state(_ name: String) throws -> MTLComputePipelineState {
            guard let fn = library.makeFunction(name: name) else {
                throw ColorPipelineError.shaderCompilation("missing kernel \(name)")
            }
            return try device.makeComputePipelineState(function: fn)
        }
        self.device = device
        self.queue = queue
        prepare = try state("prepare_cfa")
        highlightStats = try state("hl_stats")
        highlightOpposed = try state("hl_opposed")
        demosaic = try state("demosaic_mhc")
        xtransGreen = try state("xtrans_green")
        xtransRGB = try state("xtrans_rgb")
        bin = try state("bin_cfa")
        shrinkImage = try state("shrink_image")
        develop = try state("develop")
        developView = try state("develop_view")
        noiseEstimate = try state("nr_noise")
        noiseForward = try state("nr_forward")
        noisePass = try state("nr_pass")
        noiseInverse = try state("nr_inverse")
    }

    /// A full-resolution render, read back to the CPU. The same path as a
    /// develop session's export, so the command-line tool and tests exercise
    /// exactly what the app shows.
    public func render(_ raw: RawSensorData, settings: DevelopSettings = DevelopSettings(),
                       lens: LensProfile? = nil) throws -> RenderedImage {
        try DevelopSession(pipeline: self, raw: raw, lens: lens).export(settings: settings)
    }

    /// Scene-linear camera RGB at 1/factor of the sensor's size: a full
    /// demosaic at factor 1, binned photosites above it.
    func sceneTexture(cfa: MTLBuffer, info: RawSensorData, factor: Int) throws -> MTLTexture {
        let w = info.width, h = info.height
        let outW = factor == 1 ? w : max(1, w / factor), outH = factor == 1 ? h : max(1, h / factor)
        let descriptor = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .rgba16Float, width: outW, height: outH,
                                                                  mipmapped: false)
        descriptor.usage = [.shaderRead, .shaderWrite]
        descriptor.storageMode = .private
        guard let texture = device.makeTexture(descriptor: descriptor),
              let commands = queue.makeCommandBuffer(),
              let encoder = commands.makeComputeCommandEncoder()
        else {
            throw ColorPipelineError.gpu("could not allocate a \(outW) × \(outH) scene image")
        }
        let pattern = Self.pattern(info)
        encoder.setBuffer(cfa, offset: 0, index: 0)
        encoder.setTexture(texture, index: 0)
        pattern.withUnsafeBytes { encoder.setBytes($0.baseAddress!, length: $0.count, index: 3) }
        let grid = MTLSize(width: w, height: h, depth: 1)
        if factor == 1, info.isXTrans {
            // Green everywhere first, then red and blue against it.
            guard let green = device.makeBuffer(length: w * h * MemoryLayout<Float>.stride,
                                                options: .storageModePrivate) else {
                encoder.endEncoding()
                throw ColorPipelineError.gpu("could not allocate a \(w) × \(h) green plane")
            }
            var params = DemosaicParams(width: UInt32(w), height: UInt32(h))
            encoder.setBytes(&params, length: MemoryLayout<DemosaicParams>.stride, index: 2)
            encoder.setBuffer(green, offset: 0, index: 1)
            encoder.setComputePipelineState(xtransGreen)
            encoder.dispatchThreads(grid, threadsPerThreadgroup: Self.groupSize2D(xtransGreen))
            encoder.setBuffer(green, offset: 0, index: 4)
            encoder.setComputePipelineState(xtransRGB)
            encoder.dispatchThreads(grid, threadsPerThreadgroup: Self.groupSize2D(xtransRGB))
        } else if factor == 1 {
            var params = DemosaicParams(width: UInt32(w), height: UInt32(h))
            encoder.setComputePipelineState(demosaic)
            encoder.setBytes(&params, length: MemoryLayout<DemosaicParams>.stride, index: 2)
            encoder.dispatchThreads(grid, threadsPerThreadgroup: Self.groupSize2D(demosaic))
        } else {
            var params = BinParams(width: UInt32(w), height: UInt32(h), factor: UInt32(factor))
            encoder.setComputePipelineState(bin)
            encoder.setBytes(&params, length: MemoryLayout<BinParams>.stride, index: 2)
            encoder.dispatchThreads(MTLSize(width: outW, height: outH, depth: 1), threadsPerThreadgroup: Self.groupSize2D(bin))
        }
        encoder.endEncoding()
        try run(commands)
        return texture
    }

    /// Kernel parameters for developing a scene image with these settings.
    /// White balance comes from the scene, since it was applied to the CFA.
    func developParams(_ scene: SceneImage, settings: DevelopSettings) -> DevelopParams {
        let gain = Double(ColorMath.gain(exposureEV: settings.totalExposureEV))
        let display = DisplayTransform(contrast: Double(ColorMath.toneContrast(settings.contrast)),
                                       white: Self.displayWhite(gain: gain, ceiling: scene.ceiling),
                                       tones: settings.tones)
        func rows(_ m: simd_double3x3) -> (SIMD4<Float>, SIMD4<Float>, SIMD4<Float>) {
            let t = float3x3(m).transpose
            return (SIMD4(t.columns.0, 0), SIMD4(t.columns.1, 0), SIMD4(t.columns.2, 0))
        }
        let cam = rows(scene.balance.cameraToWorking * gain), ins = rows(DisplayTransform.inset)
        let out = rows(ColorMath.rec2020ToDisplayP3 * DisplayTransform.outset)
        let r2p = rows(Look.rec2020ToProPhoto), p2r = rows(Look.proPhotoToRec2020)
        let d2p = rows(Look.displayP3ToProPhoto), p2d = rows(Look.proPhotoToDisplayP3)
        var params = DevelopParams(
            cam0: cam.0, cam1: cam.1, cam2: cam.2, ins0: ins.0, ins1: ins.1, ins2: ins.2,
            out0: out.0, out1: out.1, out2: out.2, r2p0: r2p.0, r2p1: r2p.1, r2p2: r2p.2,
            p2r0: p2r.0, p2r1: p2r.1, p2r2: p2r.2, d2p0: d2p.0, d2p1: d2p.1, d2p2: d2p.2,
            p2d0: p2d.0, p2d1: p2d.1, p2d2: p2d.2,
            blackEV: Float(DisplayTransform.blackEV), range: Float(display.range),
            pivotT: Float(display.pivotT), pivotY: Float(display.pivotY),
            toeScale: Float(display.toeScale), shoulderScale: Float(display.shoulderScale),
            toeNorm: Float(display.toeNorm), shoulderNorm: Float(display.shoulderNorm),
            toePower: Float(DisplayTransform.toePower), shoulderPower: Float(DisplayTransform.shoulderPower),
            gamma: Float(DisplayTransform.curveGamma), count: UInt32(scene.width * scene.height))
        params.white = Float(display.white)
        params.pathToWhiteStops = Float(DisplayTransform.pathToWhiteStops)
        params.tones = SIMD4<Float>(display.tones)
        if !settings.colorMixer.isNeutral || settings.saturation != 0 || settings.vibrance != 0 {
            let m = settings.colorMixer
            params.saturation = settings.saturation
            params.vibrance = settings.vibrance
            func halves(_ v: [Double]) -> (SIMD4<Float>, SIMD4<Float>) {
                (SIMD4(v[0...3].map(Float.init)), SIMD4(v[4...7].map(Float.init)))
            }
            (params.mixHue0, params.mixHue1) = halves(m.hue)
            (params.mixSat0, params.mixSat1) = halves(m.saturation)
            (params.mixLum0, params.mixLum1) = halves(m.luminance)
            (params.p3lms0, params.p3lms1, params.p3lms2) = rows(ColorMixer.p3ToLMS)
            (params.lmsp30, params.lmsp31, params.lmsp32) = rows(ColorMixer.lmsToP3)
            params.useMixer = 1
        }
        if !settings.splitToning.isNeutral {
            let tone = settings.splitToning
            let (shadow, highlight) = tone.pushes
            params.splitTone = SIMD4(Float(shadow.x), Float(shadow.y), Float(highlight.x), Float(highlight.y))
            params.splitShape = SIMD4(Float(tone.pivot), Float(SplitToning.blend),
                                      Float(SplitToning.blackFade), Float(SplitToning.whiteFade))
            (params.p3lms0, params.p3lms1, params.p3lms2) = rows(ColorMixer.p3ToLMS)
            (params.lmsp30, params.lmsp31, params.lmsp32) = rows(ColorMixer.lmsToP3)
        }
        if !settings.toneCurve.isIdentity { params.useToneCurve = 1 }
        if let lens = scene.lens?.correction(settings.lens) {
            let g = lens.geometry.map(Float.init)
            params.lensGeo0 = SIMD4(g[0], g[1], g[2], g[3])
            params.lensGeo1 = SIMD4(g[4], 1, 0, 0)
            params.lensRed = SIMD4(SIMD3<Float>(lens.red), 0)
            params.lensBlue = SIMD4(SIMD3<Float>(lens.blue), 0)
            params.lensVig = SIMD4(SIMD3<Float>(lens.vignette), Float(lens.vignetteAmount))
        }
        if settings.sharpening.isOn {
            let (strength, radius) = settings.sharpening.scaled(factor: scene.factor)
            let y = SIMD3(0.2627002, 0.6779981, 0.0593017) * scene.balance.cameraToWorking
            params.sharpen = SIMD4(Float(strength), Float(radius), Float(Sharpening.shadowFloor / gain),
                                   Float(Sharpening.limit))
            params.lumWeights = SIMD4(SIMD3<Float>(y), 0)
        }
        if let grain = Grain(settings, fullWidth: scene.width * scene.factor, fullHeight: scene.height * scene.factor) {
            params.grain = SIMD4(Float(grain.amplitude), Float(grain.size), Float(grain.paperDelta),
                                 Float(grain.fullPixel))
            params.grainSpace = SIMD4(Float(grain.space.x), Float(grain.space.y),
                                      Float(grain.offset.x), Float(grain.offset.y))
            params.grainPixel.x = Float(grain.fullPixel) * Float(scene.factor)
        }
        if settings.blackAndWhite || settings.look?.monochrome == true { params.monochrome = 1 }
        if let profile = settings.look?.cameraProfile, !scene.displayReferred {
            applyProfile(profile, scene: scene, settings: settings, to: &params)
        } else if let look = settings.look, look.cameraProfile == nil, settings.lookAmount > 0 {
            params.amount = settings.lookAmount
            if let t = look.hsv {
                params.useHSV = 1
                params.hsvSRGB = t.srgbValues ? 1 : 0
                params.hueDiv = UInt32(t.hueDivisions)
                params.satDiv = UInt32(t.satDivisions)
                params.valDiv = UInt32(t.valDivisions)
            }
            if let t = look.rgb {
                params.useRGB = 1
                params.rgbSize = UInt32(t.size)
            }
            if let baked = look.bakedToneCurve() {
                params.useCurve = 1
                params.curveSamples = UInt32(baked.count)
            }
        }
        if scene.displayReferred { applyDisplayReferred(scene, settings: settings, to: &params) }
        return params
    }

    /// A finished image (a JPEG) is already through a display transform, so
    /// it takes the camera-profile path with no profile in it: exposure as
    /// a plain gain (no baseline), contrast and the four range sliders on
    /// display-encoded values, clipped to white. With every slider at zero
    /// that changes nothing, and the image comes back as it was. A look's
    /// tables then apply on top as they do on a raw's display values.
    func applyDisplayReferred(_ scene: SceneImage, settings: DevelopSettings, to params: inout DevelopParams) {
        let t = float3x3(scene.balance.cameraToWorking).transpose
        (params.cam0, params.cam1, params.cam2) = (SIMD4(t.columns.0, 0), SIMD4(t.columns.1, 0), SIMD4(t.columns.2, 0))
        params.profile = 1
        params.profileGain = exp2(settings.exposureEV)
        params.profileContrast = powf(2, max(-100, min(100, settings.contrast)) / 100)
        params.white = 1
        params.useLookTable = 0
        params.profileCurve = 0
    }

    /// Exposure for camera profiles, in stops, before the profile's own
    /// offset: where the camera's white-balanced RGB at 1.0 (green clipping)
    /// lands, so mid tones come out as bright as the camera's own JPEGs.
    public static let profileBaselineEV = 0.4

    /// A camera profile replaces the app's own rendering: the forward
    /// matrix instead of the camera matrix, then the profile's stages.
    func applyProfile(_ profile: CameraProfile, scene: SceneImage, settings: DevelopSettings,
                      to params: inout DevelopParams) {
        func rows(_ m: simd_double3x3) -> (SIMD4<Float>, SIMD4<Float>, SIMD4<Float>) {
            let t = float3x3(m).transpose
            return (SIMD4(t.columns.0, 0), SIMD4(t.columns.1, 0), SIMD4(t.columns.2, 0))
        }
        let kelvin = scene.balance.temperatureTint?.kelvin ?? 5500
        let toProPhoto = profile.cameraToProPhoto(kelvin: kelvin) ?? Look.rec2020ToProPhoto * scene.balance.cameraToWorking
        (params.cam0, params.cam1, params.cam2) = rows(Look.proPhotoToRec2020 * toProPhoto)
        params.profile = 1
        params.profileGain = Float(exp2(Double(settings.exposureEV) + Self.profileBaselineEV
                                        + profile.baselineExposureOffset))
        params.profileContrast = powf(2, max(-100, min(100, settings.contrast)) / 100)
        params.white = 1
        params.amount = 1
        params.useRGB = 0
        params.useCurve = 0
        var offset = 0
        if let first = profile.hueSatMaps.first {
            params.useHSV = 1
            params.hsvSRGB = first.srgbValues ? 1 : 0
            params.hueDiv = UInt32(first.hueDivisions)
            params.satDiv = UInt32(first.satDivisions)
            params.valDiv = UInt32(first.valDivisions)
            params.hsmWeight = Float(profile.firstLightWeight(kelvin: kelvin))
            params.hsm2Offset = profile.hueSatMaps.count > 1 ? UInt32(first.entries.count) : 0
            if profile.hueSatMaps.count < 2 { params.hsmWeight = 1 }
            offset = profile.hueSatMaps.reduce(0) { $0 + $1.entries.count }
        }
        if let t = profile.lookTable {
            params.useLookTable = 1
            params.lookOffset = UInt32(offset)
            params.lookSRGB = t.srgbValues ? 1 : 0
            params.lookHueDiv = UInt32(t.hueDivisions)
            params.lookSatDiv = UInt32(t.satDivisions)
            params.lookValDiv = UInt32(t.valDivisions)
        }
        if profile.toneCurve != nil {
            params.profileCurve = 1
            params.curveSamples = 1024
        }
    }

    /// The look's tables on the GPU, kept while the look stays the same, so
    /// dragging a slider does not re-upload them every frame. A one-entry
    /// placeholder keeps every buffer bound when there is no look.
    func lookBuffers(_ settings: DevelopSettings) throws -> LookBuffers {
        let look = settings.lookAmount > 0 || settings.look?.cameraProfile != nil ? settings.look : nil
        lookLock.lock()
        defer { lookLock.unlock() }
        if let cached = lookCache, cached.look == look { return cached.buffers }
        var hsvData: [SIMD4<Float>] = [.zero], rgbData: [SIMD4<Float>] = [.zero], curveData: [Float] = [0, 1]
        if let profile = look?.cameraProfile {
            let tables = profile.hueSatMaps + [profile.lookTable].compactMap { $0 }
            if !tables.isEmpty { hsvData = tables.flatMap { $0.entries.map { SIMD4($0, 0) } } }
            if profile.toneCurve != nil { curveData = profile.toneSamples() }
        } else if let look {
            if let t = look.hsv { hsvData = t.entries.map { SIMD4($0, 0) } }
            if let t = look.rgb { rgbData = t.values.map { SIMD4($0, 0) } }
            if let baked = look.bakedToneCurve() { curveData = baked }
        }
        func buffer<T>(_ array: [T]) -> MTLBuffer? {
            array.withUnsafeBytes { device.makeBuffer(bytes: $0.baseAddress!, length: $0.count, options: .storageModeShared) }
        }
        guard let hsv = buffer(hsvData), let rgb = buffer(rgbData), let curve = buffer(curveData) else {
            throw ColorPipelineError.gpu("could not allocate look tables")
        }
        let buffers = LookBuffers(hsv: hsv, rgb: rgb, curve: curve)
        lookCache = (look, buffers)
        return buffers
    }

    /// Develops a whole scene image to 16-bit sRGB-encoded Display P3.
    func developed(_ scene: SceneImage, settings: DevelopSettings) throws -> RenderedImage {
        let w = scene.width, h = scene.height, count = w * h
        var params = developParams(scene, settings: settings)
        let tables = try lookBuffers(settings)
        guard let outBuffer = device.makeBuffer(length: count * 3 * MemoryLayout<UInt16>.stride, options: .storageModeShared),
              let commands = queue.makeCommandBuffer(),
              let encoder = commands.makeComputeCommandEncoder()
        else {
            throw ColorPipelineError.gpu("could not allocate buffers for a \(w) × \(h) image")
        }
        encoder.setComputePipelineState(develop)
        encoder.setTexture(scene.texture, index: 0)
        encoder.setBuffer(outBuffer, offset: 0, index: 1)
        encoder.setBytes(&params, length: MemoryLayout<DevelopParams>.stride, index: 2)
        tables.bind(encoder)
        bindToneTable(settings, encoder)
        encoder.dispatchThreads(MTLSize(width: w, height: h, depth: 1), threadsPerThreadgroup: Self.groupSize2D(develop))
        encoder.endEncoding()
        try run(commands)
        let pointer = outBuffer.contents().bindMemory(to: UInt16.self, capacity: count * 3)
        return RenderedImage(width: w, height: h,
                             pixels: Array(UnsafeBufferPointer(start: pointer, count: count * 3)),
                             orientation: scene.orientation.turned(by: settings.rotation))
    }

    /// Encodes the develop view into a float16 drawable texture (which needs
    /// shader-write usage: an MTKView with framebufferOnly off), writing only
    /// the placement's region. Does not commit or wait, so it costs the
    /// caller almost nothing. Call it twice for a side-by-side compare.
    public func encodeView(_ scene: SceneImage, settings: DevelopSettings, placement: ViewPlacement,
                           into target: MTLTexture, commands: MTLCommandBuffer) throws {
        var params = developParams(scene, settings: settings)
        let r = placement.imageRect
        var view = ViewParams(u: placement.u, v: placement.v, background: placement.background,
                              region: placement.region,
                              clip: SIMD4(Float(r.minX), Float(r.minY), Float(r.maxX), Float(r.maxY)))
        let tables = try lookBuffers(settings)
        guard let encoder = commands.makeComputeCommandEncoder() else {
            throw ColorPipelineError.gpu("could not encode the develop view")
        }
        encoder.setComputePipelineState(developView)
        encoder.setTexture(scene.texture, index: 0)
        encoder.setTexture(target, index: 1)
        encoder.setBytes(&params, length: MemoryLayout<DevelopParams>.stride, index: 2)
        tables.bind(encoder)
        bindToneTable(settings, encoder)
        encoder.setBytes(&view, length: MemoryLayout<ViewParams>.stride, index: 6)
        let region = placement.region
        let width = Int(min(region.z, UInt32(target.width))) - Int(region.x)
        let height = Int(min(region.w, UInt32(target.height))) - Int(region.y)
        guard width > 0, height > 0 else { encoder.endEncoding(); return }
        encoder.dispatchThreads(MTLSize(width: width, height: height, depth: 1),
                                threadsPerThreadgroup: Self.groupSize2D(developView))
        encoder.endEncoding()
    }

    /// The brightest neutral the CFA can hold before exposure: where clipped
    /// photosites start (see prepare_cfa).
    static func highlightCeiling(multipliers: SIMD3<Double>, recoverHighlights: Bool) -> Double {
        recoverHighlights ? multipliers.max() * Double(clipFraction) : 1
    }

    /// The scene value the display transform maps to white. At or above normal
    /// exposure, fully clipped highlights land exactly on white. Below it, white
    /// stays put, so pulling exposure down reveals recovered highlight detail.
    static func displayWhite(gain: Double, ceiling: Double) -> Double {
        ceiling * max(1, gain)
    }

    /// Photosites at or above this fraction of the white level count as clipped.
    public static let clipFraction: Float = 0.99

    /// Normalized, white-balanced CFA values with clipped highlights rebuilt.
    func prepareCFA(_ raw: RawSensorData, photosites rawBuffer: MTLBuffer, multipliers: SIMD3<Double>,
                    recoverHighlights: Bool) throws -> MTLBuffer {
        let w = raw.width, h = raw.height, count = w * h
        let pattern = Self.pattern(raw, multipliers: SIMD3<Float>(multipliers))
        let tiles = HighlightRatioField.tiles(width: w, height: h)
        let tileCount = tiles.x * tiles.y
        var prepareParams = PrepareParams(
            width: UInt32(w), height: UInt32(h), clipFraction: Self.clipFraction,
            maxValue: recoverHighlights ? .greatestFiniteMagnitude : 1,
            clippedValue: Float(Self.highlightCeiling(multipliers: multipliers, recoverHighlights: recoverHighlights)))

        guard let values = device.makeBuffer(length: count * MemoryLayout<Float>.stride, options: .storageModePrivate),
              let mask = device.makeBuffer(length: count, options: .storageModePrivate),
              let sums = device.makeBuffer(length: tileCount * 9 * MemoryLayout<Float>.stride, options: .storageModeShared),
              let counts = device.makeBuffer(length: (tileCount * 9 + 1) * MemoryLayout<UInt32>.stride, options: .storageModeShared),
              let commands = queue.makeCommandBuffer(),
              let encoder = commands.makeComputeCommandEncoder()
        else {
            throw ColorPipelineError.gpu("could not allocate buffers for a \(w) × \(h) image")
        }
        let grid = MTLSize(width: w, height: h, depth: 1)
        encoder.setComputePipelineState(prepare)
        encoder.setBuffer(rawBuffer, offset: 0, index: 0)
        encoder.setBuffer(values, offset: 0, index: 1)
        encoder.setBuffer(mask, offset: 0, index: 2)
        encoder.setBytes(&prepareParams, length: MemoryLayout<PrepareParams>.stride, index: 3)
        pattern.withUnsafeBytes { encoder.setBytes($0.baseAddress!, length: $0.count, index: 4) }
        encoder.dispatchThreads(grid, threadsPerThreadgroup: Self.groupSize2D(prepare))

        var highlightParams = HighlightParams(
            width: UInt32(w), height: UInt32(h),
            tilesX: UInt32(tiles.x), tilesY: UInt32(tiles.y),
            tileSize: UInt32(HighlightRatioField.tileSize), minLevel: 0.05, floorScale: Self.clipFraction)
        if recoverHighlights {
            encoder.setComputePipelineState(highlightStats)
            encoder.setBuffer(values, offset: 0, index: 0)
            encoder.setBuffer(mask, offset: 0, index: 1)
            memset(sums.contents(), 0, sums.length)
            memset(counts.contents(), 0, counts.length)
            encoder.setBuffer(sums, offset: 0, index: 2)
            encoder.setBuffer(counts, offset: 0, index: 3)
            encoder.setBytes(&highlightParams, length: MemoryLayout<HighlightParams>.stride, index: 4)
            pattern.withUnsafeBytes { encoder.setBytes($0.baseAddress!, length: $0.count, index: 5) }
            encoder.dispatchThreads(grid, threadsPerThreadgroup: Self.groupSize2D(highlightStats))
        }
        encoder.endEncoding()
        try run(commands)
        guard recoverHighlights else { return values }

        let countPointer = counts.contents().bindMemory(to: UInt32.self, capacity: tileCount * 9 + 1)
        guard countPointer[tileCount * 9] > 0 else { return values }
        let sumPointer = sums.contents().bindMemory(to: Float.self, capacity: tileCount * 9)
        let field = HighlightRatioField(
            tilesX: tiles.x, tilesY: tiles.y,
            sums: (0..<tileCount * 9).map { Double(sumPointer[$0]) },
            counts: (0..<tileCount * 9).map { Double(countPointer[$0]) })

        guard let rebuilt = device.makeBuffer(length: count * MemoryLayout<Float>.stride, options: .storageModePrivate),
              let ratios = field.logRatios.withUnsafeBytes({
                  device.makeBuffer(bytes: $0.baseAddress!, length: $0.count, options: .storageModeShared)
              }),
              let pass = queue.makeCommandBuffer(),
              let enc = pass.makeComputeCommandEncoder()
        else {
            throw ColorPipelineError.gpu("could not allocate highlight buffers")
        }
        enc.setComputePipelineState(highlightOpposed)
        enc.setBuffer(values, offset: 0, index: 0)
        enc.setBuffer(mask, offset: 0, index: 1)
        enc.setBuffer(rebuilt, offset: 0, index: 2)
        enc.setBuffer(ratios, offset: 0, index: 3)
        enc.setBytes(&highlightParams, length: MemoryLayout<HighlightParams>.stride, index: 4)
        pattern.withUnsafeBytes { enc.setBytes($0.baseAddress!, length: $0.count, index: 5) }
        enc.dispatchThreads(grid, threadsPerThreadgroup: Self.groupSize2D(highlightOpposed))
        enc.endEncoding()
        try run(pass)
        return rebuilt
    }

    /// The shaders' `Pattern`: the color filter as a 6x6 tile (a Bayer 2x2
    /// repeats in it), with each position's color, black level, 1 / range
    /// and white balance multiplier.
    static func pattern(_ raw: RawSensorData, multipliers: SIMD3<Float> = .one) -> [UInt8] {
        var colors = [UInt8](), black = [Float](), invRange = [Float](), wb = [Float]()
        for y in 0..<6 {
            for x in 0..<6 {
                let k = raw.patternIndex(x: x, y: y)
                let color = raw.cfa[k].rawValue
                colors.append(color)
                black.append(raw.blackLevels[k])
                invRange.append(1 / max(1, raw.whiteLevel - raw.blackLevels[k]))
                wb.append(multipliers[Int(color)])
            }
        }
        var bytes = colors
        for values in [black, invRange, wb] { values.withUnsafeBytes { bytes += $0 } }
        return bytes
    }

    /// For tests: the CFA values after highlight recovery, copied to the CPU.
    func reconstructedCFA(_ raw: RawSensorData, settings: DevelopSettings = DevelopSettings()) throws -> [Float] {
        let balance = WhiteBalanceSolution(xyzToCamera: raw.xyzToCamera,
                                           asShotMultipliers: raw.cameraWhiteBalance,
                                           setting: settings.whiteBalance)
        let buffer = try prepareCFA(raw, photosites: try uploadPhotosites(raw), multipliers: balance.multipliers,
                                    recoverHighlights: settings.highlightRecovery)
        let count = raw.width * raw.height
        guard let shared = device.makeBuffer(length: count * MemoryLayout<Float>.stride, options: .storageModeShared),
              let commands = queue.makeCommandBuffer(),
              let blit = commands.makeBlitCommandEncoder()
        else { throw ColorPipelineError.gpu("could not read back") }
        blit.copy(from: buffer, sourceOffset: 0, to: shared, destinationOffset: 0, size: shared.length)
        blit.endEncoding()
        try run(commands)
        return Array(UnsafeBufferPointer(start: shared.contents().bindMemory(to: Float.self, capacity: count), count: count))
    }

    /// For tests: the scene image straight after demosaicing (factor 1) or
    /// binning, with no white balance or highlight recovery, copied to the CPU.
    func sceneRGB(_ raw: RawSensorData, factor: Int = 1) throws -> (width: Int, height: Int, rgb: [SIMD3<Float>]) {
        let cfa = try prepareCFA(raw, photosites: try uploadPhotosites(raw), multipliers: .one, recoverHighlights: false)
        let texture = try sceneTexture(cfa: cfa, info: raw, factor: factor)
        let w = texture.width, h = texture.height
        guard let shared = device.makeBuffer(length: w * h * 8, options: .storageModeShared),
              let commands = queue.makeCommandBuffer(),
              let blit = commands.makeBlitCommandEncoder()
        else { throw ColorPipelineError.gpu("could not read back") }
        blit.copy(from: texture, sourceSlice: 0, sourceLevel: 0, sourceOrigin: MTLOrigin(),
                  sourceSize: MTLSize(width: w, height: h, depth: 1),
                  to: shared, destinationOffset: 0, destinationBytesPerRow: w * 8, destinationBytesPerImage: w * h * 8)
        blit.endEncoding()
        try run(commands)
        let halves = shared.contents().bindMemory(to: Float16.self, capacity: w * h * 4)
        let rgb = (0..<w * h).map { SIMD3<Float>(Float(halves[$0 * 4]), Float(halves[$0 * 4 + 1]), Float(halves[$0 * 4 + 2])) }
        return (w, h, rgb)
    }

    /// A finished image's pixels as a half-float texture, kept on the GPU.
    func uploadImage(_ image: DisplayImage) throws -> MTLTexture {
        // Past the limit Metal stops the app rather than failing.
        guard max(image.width, image.height) <= ImageDecoder.maxEdge else {
            throw ColorPipelineError.gpu("a \(image.width) × \(image.height) image is larger than the GPU allows")
        }
        let descriptor = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .rgba16Float, width: image.width,
                                                                  height: image.height, mipmapped: false)
        descriptor.usage = [.shaderRead]
        descriptor.storageMode = .shared
        guard let texture = device.makeTexture(descriptor: descriptor) else {
            throw ColorPipelineError.gpu("could not upload a \(image.width) × \(image.height) image")
        }
        image.pixels.withUnsafeBytes {
            texture.replace(region: MTLRegionMake2D(0, 0, image.width, image.height), mipmapLevel: 0,
                            withBytes: $0.baseAddress!, bytesPerRow: image.width * 8)
        }
        return texture
    }

    /// A finished image at 1/factor size: each pixel its block's mean.
    func shrink(_ image: MTLTexture, factor: Int) throws -> MTLTexture {
        let w = max(1, image.width / factor), h = max(1, image.height / factor)
        let descriptor = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .rgba16Float, width: w, height: h,
                                                                  mipmapped: false)
        descriptor.usage = [.shaderRead, .shaderWrite]
        descriptor.storageMode = .private
        guard let out = device.makeTexture(descriptor: descriptor),
              let commands = queue.makeCommandBuffer(),
              let encoder = commands.makeComputeCommandEncoder()
        else { throw ColorPipelineError.gpu("could not allocate a \(w) × \(h) preview") }
        var f = UInt32(factor)
        encoder.setComputePipelineState(shrinkImage)
        encoder.setTexture(image, index: 0)
        encoder.setTexture(out, index: 1)
        encoder.setBytes(&f, length: 4, index: 0)
        encoder.dispatchThreads(MTLSize(width: w, height: h, depth: 1), threadsPerThreadgroup: Self.groupSize2D(shrinkImage))
        encoder.endEncoding()
        try run(commands)
        return out
    }

    func uploadPhotosites(_ raw: RawSensorData) throws -> MTLBuffer {
        guard let buffer = raw.photosites.withUnsafeBytes({
            device.makeBuffer(bytes: $0.baseAddress!, length: $0.count, options: .storageModeShared)
        }) else {
            throw ColorPipelineError.gpu("could not upload \(raw.width) × \(raw.height) photosites")
        }
        return buffer
    }

    func run(_ commands: MTLCommandBuffer) throws {
        commands.commit()
        commands.waitUntilCompleted()
        if let error = commands.error {
            throw ColorPipelineError.gpu(error.localizedDescription)
        }
    }

    static func groupSize2D(_ state: MTLComputePipelineState) -> MTLSize {
        let width = state.threadExecutionWidth
        return MTLSize(width: width, height: max(1, state.maxTotalThreadsPerThreadgroup / width), depth: 1)
    }
}

func float3x3(_ m: simd_double3x3) -> simd_float3x3 {
    simd_float3x3(columns: (SIMD3<Float>(m.columns.0), SIMD3<Float>(m.columns.1), SIMD3<Float>(m.columns.2)))
}

// Swift twins of the Metal parameter structs; layouts must match Shaders.swift.

struct PrepareParams {
    var width: UInt32
    var height: UInt32
    var pad0: UInt32 = 0
    var pad1: UInt32 = 0
    var clipFraction: Float
    var maxValue: Float
    var clippedValue: Float
    var pad4: Float = 0
}

struct HighlightParams {
    var width: UInt32
    var height: UInt32
    var tilesX: UInt32
    var tilesY: UInt32
    var tileSize: UInt32
    var minLevel: Float
    var floorScale: Float
    var pad3: Float = 0
}

struct DemosaicParams {
    var width: UInt32
    var height: UInt32
    var pad0: UInt32 = 0
    var pad1: UInt32 = 0
}

struct BinParams {
    var width: UInt32
    var height: UInt32
    var factor: UInt32
    var pad0: UInt32 = 0
}

struct ViewParams {
    var u: SIMD4<Float>
    var v: SIMD4<Float>
    var background: SIMD4<Float>
    var region: SIMD4<UInt32>
    var clip: SIMD4<Float>
}

struct LookBuffers {
    var hsv: MTLBuffer
    var rgb: MTLBuffer
    var curve: MTLBuffer

    func bind(_ encoder: MTLComputeCommandEncoder) {
        encoder.setBuffer(hsv, offset: 0, index: 3)
        encoder.setBuffer(rgb, offset: 0, index: 4)
        encoder.setBuffer(curve, offset: 0, index: 5)
    }
}

struct DevelopParams {
    var cam0: SIMD4<Float>
    var cam1: SIMD4<Float>
    var cam2: SIMD4<Float>
    var ins0: SIMD4<Float>
    var ins1: SIMD4<Float>
    var ins2: SIMD4<Float>
    var out0: SIMD4<Float>
    var out1: SIMD4<Float>
    var out2: SIMD4<Float>
    var r2p0: SIMD4<Float>
    var r2p1: SIMD4<Float>
    var r2p2: SIMD4<Float>
    var p2r0: SIMD4<Float>
    var p2r1: SIMD4<Float>
    var p2r2: SIMD4<Float>
    var d2p0: SIMD4<Float>
    var d2p1: SIMD4<Float>
    var d2p2: SIMD4<Float>
    var p2d0: SIMD4<Float>
    var p2d1: SIMD4<Float>
    var p2d2: SIMD4<Float>
    var blackEV: Float
    var range: Float
    var pivotT: Float
    var pivotY: Float
    var toeScale: Float
    var shoulderScale: Float
    var toeNorm: Float
    var shoulderNorm: Float
    var toePower: Float
    var shoulderPower: Float
    var gamma: Float
    var count: UInt32
    var hueDiv: UInt32 = 1
    var satDiv: UInt32 = 2
    var valDiv: UInt32 = 1
    var rgbSize: UInt32 = 2
    var useHSV: UInt32 = 0
    var useRGB: UInt32 = 0
    var useCurve: UInt32 = 0
    var curveSamples: UInt32 = 2
    var amount: Float = 0
    var white: Float = 1
    var pathToWhiteStops: Float = 0
    var pad1: Float = 0
    var tones = SIMD4<Float>.zero
    var grain = SIMD4<Float>.zero
    var grainSpace = SIMD4<Float>.zero
    var grainPixel = SIMD4<Float>.zero
    var mixHue0 = SIMD4<Float>.zero
    var mixHue1 = SIMD4<Float>.zero
    var mixSat0 = SIMD4<Float>.zero
    var mixSat1 = SIMD4<Float>.zero
    var mixLum0 = SIMD4<Float>.zero
    var mixLum1 = SIMD4<Float>.zero
    var p3lms0 = SIMD4<Float>.zero
    var p3lms1 = SIMD4<Float>.zero
    var p3lms2 = SIMD4<Float>.zero
    var lmsp30 = SIMD4<Float>.zero
    var lmsp31 = SIMD4<Float>.zero
    var lmsp32 = SIMD4<Float>.zero
    var useMixer: UInt32 = 0
    var useToneCurve: UInt32 = 0
    /// The look table's value axis is sRGB-encoded.
    var hsvSRGB: UInt32 = 0
    /// A black and white look: grey whatever the amount.
    var monochrome: UInt32 = 0
    /// A camera profile (see `CameraProfile`): its hue/saturation maps sit
    /// in the HSV buffer (the second at `hsm2Offset`, weighted by
    /// 1 − `hsmWeight`), then its look table at `lookOffset`; its tone curve
    /// is the curve buffer, on a square-root axis.
    var profile: UInt32 = 0
    var hsm2Offset: UInt32 = 0
    var lookOffset: UInt32 = 0
    var lookSRGB: UInt32 = 0
    var lookHueDiv: UInt32 = 1
    var lookSatDiv: UInt32 = 2
    var lookValDiv: UInt32 = 1
    var useLookTable: UInt32 = 0
    var hsmWeight: Float = 1
    var profileGain: Float = 1
    var profileContrast: Float = 1
    var profileCurve: UInt32 = 0
    var saturation: Float = 0
    var vibrance: Float = 0
    var satPad1: Float = 0
    var satPad2: Float = 0
    var splitTone = SIMD4<Float>.zero
    var splitShape = SIMD4<Float>.zero
    var sharpen = SIMD4<Float>.zero
    var lumWeights = SIMD4<Float>.zero
    var lensGeo0 = SIMD4<Float>(1, 0, 0, 0)
    var lensGeo1 = SIMD4<Float>.zero
    var lensRed = SIMD4<Float>(1, 0, 0, 0)
    var lensBlue = SIMD4<Float>(1, 0, 0, 0)
    var lensVig = SIMD4<Float>.zero
}

/// The tone curve's table for the develop kernels (buffer 7): 4 × 256
/// floats, which fits setBytes' 4 KB.
func bindToneTable(_ settings: DevelopSettings, _ encoder: MTLComputeCommandEncoder) {
    var table = settings.toneCurve.isIdentity ? [Float](repeating: 0, count: 4) : settings.toneCurve.table()
    table.withUnsafeMutableBytes { encoder.setBytes($0.baseAddress!, length: $0.count, index: 7) }
}

