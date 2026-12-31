import Foundation
import Metal
import RawDecode
import simd
import Testing
@testable import ColorPipeline

/// The live render engine: what it caches, and that the preview and the view
/// show what export writes.
@Suite(.serialized) struct DevelopSessionTests {
    let pipeline: ColorPipeline

    init() throws { pipeline = try ColorPipeline() }

    /// An RGGB field; each color's fraction of full scale may vary across x.
    func field(width: Int = 48, height: Int = 32, wb: [Float] = [0.5, 1, 1.5],
               color: (Int) -> SIMD3<Float> = { _ in SIMD3(0.30, 0.18, 0.08) }) -> RawSensorData {
        let black: Float = 512, white: Float = 16383
        var sites = [UInt16](repeating: 0, count: width * height)
        for y in 0..<height {
            for x in 0..<width {
                let c = color(x)
                let f: Float = switch (y & 1, x & 1) {
                case (0, 0): c.x
                case (1, 1): c.z
                default: c.y
                }
                sites[y * width + x] = UInt16((black + f * (white - black)).rounded())
            }
        }
        return RawSensorData(width: width, height: height, photosites: sites,
                             cfa: [.red, .green, .green, .blue],
                             blackLevels: [black, black, black, black], whiteLevel: white,
                             cameraWhiteBalance: wb, xyzToCamera: nil, metadata: RawMetadata())
    }

    func pixel(_ image: RenderedImage, x: Int, y: Int) -> SIMD3<Float> {
        let i = (y * image.width + x) * 3
        return SIMD3(Float(image.pixels[i]), Float(image.pixels[i + 1]), Float(image.pixels[i + 2])) / 65535
    }

    @Test func developOnlySlidersReuseTheScene() throws {
        let session = try DevelopSession(pipeline: pipeline, raw: field())
        let scene = try session.scene(settings: DevelopSettings(), factor: 2)
        let moved = DevelopSettings(exposureEV: 1.3, contrast: 40, lookAmount: 0.4)
        #expect(session.isCurrent(scene, settings: moved, factor: 2))
        #expect(try session.scene(settings: moved, factor: 2) === scene)

        // A new preview size rebins, but keeps the prepared CFA.
        #expect(!session.isCurrent(scene, settings: moved, factor: 3))
        _ = try session.scene(settings: moved, factor: 3)
        #expect(session.preparations == 1)

        // White balance and recovery change the CFA itself.
        let warmer = DevelopSettings(whiteBalance: .custom(temperatureKelvin: 7000, tint: 5))
        #expect(!session.isCurrent(scene, settings: warmer, factor: 2))
        _ = try session.scene(settings: warmer, factor: 2)
        var noRecovery = DevelopSettings()
        noRecovery.highlightRecovery = false
        _ = try session.scene(settings: noRecovery, factor: 2)
        #expect(session.preparations == 3)
    }

    /// A photo kept ready beside the open one: trimmed, its scene still
    /// shows at once, and a slider that needs the CFA prepares it again.
    @Test func aTrimmedSessionKeepsItsScene() throws {
        let session = try DevelopSession(pipeline: pipeline, raw: field())
        let scene = try session.scene(settings: DevelopSettings(), factor: 2)
        session.trim()
        #expect(try session.scene(settings: DevelopSettings(exposureEV: 1), factor: 2) === scene)
        #expect(session.preparations == 1)
        _ = try session.scene(settings: DevelopSettings(), factor: 3)
        #expect(session.preparations == 2)
    }

    @Test(arguments: [2, 3, 4])
    func binnedPreviewMatchesFullResolution(factor: Int) throws {
        let session = try DevelopSession(pipeline: pipeline, raw: field())
        let settings = DevelopSettings(exposureEV: 0.4, contrast: 20)
        let full = try session.export(settings: settings)
        let preview = try session.developed(try session.scene(settings: settings, factor: factor), settings: settings)
        #expect(preview.width == 48 / factor && preview.height == 32 / factor)
        let want = pixel(full, x: 24, y: 16)
        for (x, y) in [(0, 0), (preview.width / 2, preview.height / 2), (preview.width - 1, preview.height - 1)] {
            let got = pixel(preview, x: x, y: y)
            #expect(simd_reduce_max(abs(got - want)) < 1e-3, "factor \(factor), pixel \(x),\(y): \(got) vs \(want)")
        }
    }

    @Test func binFactorKeepsAtLeastTheLongEdge() {
        #expect(DevelopSession.binFactor(width: 8256, height: 5504, fitting: 3000) == 2)
        #expect(DevelopSession.binFactor(width: 8256, height: 5504, fitting: 2000) == 4)
        #expect(DevelopSession.binFactor(width: 5504, height: 8256, fitting: 2700) == 3)
        #expect(DevelopSession.binFactor(width: 8256, height: 5504, fitting: 9000) == 1)
        #expect(DevelopSession.binFactor(width: 8256, height: 5504, fitting: 0) == 1)
    }

    /// The develop view, drawn one drawable pixel per scene pixel, shows the
    /// same colors export writes.
    @Test func viewMatchesExport() throws {
        let raw = field { x in SIMD3(0.02, 0.015, 0.01) + Float(x) / 48 * SIMD3(0.5, 0.35, 0.2) }
        let session = try DevelopSession(pipeline: pipeline, raw: raw)
        let settings = DevelopSettings(exposureEV: 0.3, contrast: 15)
        let scene = try session.scene(settings: settings, factor: 1)
        let exported = try session.developed(scene, settings: settings)

        let descriptor = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .rgba16Float, width: scene.width,
                                                                  height: scene.height, mipmapped: false)
        descriptor.usage = [.shaderWrite]
        descriptor.storageMode = .shared
        let target = try #require(pipeline.device.makeTexture(descriptor: descriptor))
        let commands = try #require(pipeline.queue.makeCommandBuffer())
        let placement = ViewPlacement(sceneWidth: scene.width, sceneHeight: scene.height, orientation: .up,
                                      drawableWidth: scene.width, drawableHeight: scene.height)
        try pipeline.encodeView(scene, settings: settings, placement: placement, into: target, commands: commands)
        try pipeline.run(commands)

        var halves = [Float16](repeating: 0, count: scene.width * scene.height * 4)
        halves.withUnsafeMutableBytes {
            target.getBytes($0.baseAddress!, bytesPerRow: scene.width * 8,
                            from: MTLRegionMake2D(0, 0, scene.width, scene.height), mipmapLevel: 0)
        }
        var worst: Float = 0
        for y in 0..<scene.height {
            for x in 0..<scene.width {
                let i = (y * scene.width + x) * 4
                let linear = SIMD3(Float(halves[i]), Float(halves[i + 1]), Float(halves[i + 2]))
                let shown = SIMD3(TransferFunction.encodeSRGB(linear.x), TransferFunction.encodeSRGB(linear.y),
                                  TransferFunction.encodeSRGB(linear.z))
                worst = max(worst, simd_reduce_max(abs(shown - pixel(exported, x: x, y: y))))
            }
        }
        // Float16 output: about 1/2000 relative, well under one 8-bit step.
        #expect(worst < 2e-3, "worst \(worst)")
    }

    /// A cropped view draws the crop only: around it is background, though
    /// the photo goes on there.
    @Test func aCroppedViewDrawsNothingOutsideTheCrop() throws {
        let raw = field { _ in SIMD3(0.3, 0.3, 0.3) }
        let session = try DevelopSession(pipeline: pipeline, raw: raw)
        let settings = DevelopSettings()
        let scene = try session.scene(settings: settings, factor: 1)
        let (w, h) = (scene.width * 2, scene.height * 2)
        let descriptor = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .rgba16Float, width: w, height: h,
                                                                  mipmapped: false)
        descriptor.usage = [.shaderWrite]
        descriptor.storageMode = .shared
        let target = try #require(pipeline.device.makeTexture(descriptor: descriptor))
        let commands = try #require(pipeline.queue.makeCommandBuffer())
        let background = SIMD3<Float>(0, 0, 1)
        let crop = CropGeometry(center: SIMD2(0.5, 0.5), size: SIMD2(0.5, 0.5), angle: -3.3)
        let placement = ViewPlacement(sceneWidth: scene.width, sceneHeight: scene.height, orientation: .up,
                                      region: (0, 0, w, h), margin: 10, background: background, crop: crop)
        try pipeline.encodeView(scene, settings: settings, placement: placement, into: target, commands: commands)
        try pipeline.run(commands)
        var halves = [Float16](repeating: 0, count: w * h * 4)
        halves.withUnsafeMutableBytes {
            target.getBytes($0.baseAddress!, bytesPerRow: w * 8, from: MTLRegionMake2D(0, 0, w, h), mipmapLevel: 0)
        }
        func blue(_ x: Int, _ y: Int) -> Bool {
            let i = (y * w + x) * 4
            return halves[i] == 0 && halves[i + 2] == 1
        }
        let r = placement.imageRect
        // Beside the crop, where the photo carries on: background.
        let besideX = Int(r.minX) - 2, midY = Int(r.midY)
        #expect(besideX >= 0 && blue(besideX, midY))
        #expect(r.minX >= 8 && r.minY >= 8)
        #expect(blue(Int(r.midX), Int(r.minY) - 2))
        // Inside the crop: the photo.
        #expect(!blue(Int(r.midX), midY))
    }

    @Test func aSceneNeverStandsInForAnotherPhoto() throws {
        let first = try DevelopSession(pipeline: pipeline, raw: field())
        let second = try DevelopSession(pipeline: pipeline, raw: field())
        let scene = try first.scene(settings: DevelopSettings(), factor: 2)
        #expect(first.isCurrent(scene, settings: DevelopSettings(), factor: 2))
        #expect(!second.isCurrent(scene, settings: DevelopSettings(), factor: 2))
    }

    @Test func beforeAndAfterStayCachedTogether() throws {
        let session = try DevelopSession(pipeline: pipeline, raw: field())
        let after = DevelopSettings(exposureEV: 0.5, whiteBalance: .custom(temperatureKelvin: 4200, tint: -8))
        let before = DevelopSettings()
        for _ in 0..<3 {
            _ = try session.scene(settings: after, factor: 2)
            _ = try session.scene(settings: before, factor: 2)
        }
        #expect(session.preparations == 2)
        // A window resize rebins both without preparing again.
        _ = try session.scene(settings: after, factor: 3)
        _ = try session.scene(settings: before, factor: 3)
        #expect(session.preparations == 2)
    }

    /// Side by side: two placements in one drawable, each writing only its half.
    @Test func compareDrawsEachSideInItsOwnHalf() throws {
        let session = try DevelopSession(pipeline: pipeline, raw: field())
        let bright = DevelopSettings(exposureEV: 1), dark = DevelopSettings(exposureEV: -2)
        let scene = try session.scene(settings: bright, factor: 2)
        let w = 64, h = 24
        let descriptor = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .rgba16Float, width: w, height: h,
                                                                  mipmapped: false)
        descriptor.usage = [.shaderWrite]
        descriptor.storageMode = .shared
        let target = try #require(pipeline.device.makeTexture(descriptor: descriptor))
        let commands = try #require(pipeline.queue.makeCommandBuffer())
        for (settings, x) in [(dark, 0), (bright, w / 2)] {
            let placement = ViewPlacement(sceneWidth: scene.width, sceneHeight: scene.height, orientation: .up,
                                          region: (x, 0, w / 2, h))
            try pipeline.encodeView(scene, settings: settings, placement: placement, into: target, commands: commands)
        }
        try pipeline.run(commands)
        var halves = [Float16](repeating: 0, count: w * h * 4)
        halves.withUnsafeMutableBytes {
            target.getBytes($0.baseAddress!, bytesPerRow: w * 8, from: MTLRegionMake2D(0, 0, w, h), mipmapLevel: 0)
        }
        func green(_ x: Int, _ y: Int) -> Float { Float(halves[(y * w + x) * 4 + 1]) }
        #expect(green(16, 12) < 0.5 * green(48, 12), "\(green(16, 12)) vs \(green(48, 12))")
        #expect(abs(green(2, 12) - green(28, 12)) < 1e-3)   // the left half is uniform up to its edge
        #expect(abs(green(34, 12) - green(61, 12)) < 1e-3)  // and so is the right
    }

    @Test func aBottomMarginLeavesRoomBelowAFittedImage() {
        let fitted = ViewPlacement(sceneWidth: 40, sceneHeight: 40, orientation: .up, region: (0, 0, 100, 100),
                                   margin: 10, bottomMargin: 30)
        // 10 above, 30 below, centered across.
        #expect(fitted.imageRect == CGRect(x: 20, y: 10, width: 60, height: 60))
        // Zoomed in, the image is centered in the whole view as before.
        let zoomed = ViewPlacement(sceneWidth: 40, sceneHeight: 40, orientation: .up, region: (0, 0, 100, 100),
                                   margin: 10, bottomMargin: 30, scale: 1)
        #expect(zoomed.imageRect == CGRect(x: 30, y: 30, width: 40, height: 40))
    }

    @Test func placementInARegionOffsetsTheImage() {
        let p = ViewPlacement(sceneWidth: 40, sceneHeight: 20, orientation: .up, region: (50, 0, 50, 40))
        #expect(p.imageRect == CGRect(x: 50, y: 7.5, width: 50, height: 25))
        let c = p.sceneCoordinate(x: 50, y: 8)
        #expect(abs(c.x - 0.01) < 1e-5 && abs(c.y - 0.04) < 1e-5, "\(c)")
    }

    @Test func placementFitsAndTurnsTheImageUpright() {
        // A 40 × 20 sensor image that displays turned 90° clockwise: 20 × 40.
        let p = ViewPlacement(sceneWidth: 40, sceneHeight: 20, orientation: .rotatedRight,
                              drawableWidth: 60, drawableHeight: 40)
        #expect(p.imageRect == CGRect(x: 20, y: 0, width: 20, height: 40))
        // The displayed top-left is the sensor's bottom-left.
        let topLeft = p.sceneCoordinate(x: 20, y: 0)
        #expect(abs(topLeft.x - 0.0125) < 1e-5 && abs(topLeft.y - 0.975) < 1e-5, "\(topLeft)")
        // Outside the image rectangle: the background.
        let beside = p.sceneCoordinate(x: 5, y: 20)
        #expect(beside.x < 0 || beside.x > 1 || beside.y < 0 || beside.y > 1)

        let left = ViewPlacement(sceneWidth: 40, sceneHeight: 20, orientation: .rotatedLeft,
                                 drawableWidth: 20, drawableHeight: 40)
        // Turned counterclockwise, the displayed top-left is the sensor's top-right.
        let corner = left.sceneCoordinate(x: 0, y: 0)
        #expect(corner.x > 0.98 && corner.y < 0.03, "\(corner)")

        let flipped = ViewPlacement(sceneWidth: 40, sceneHeight: 20, orientation: .upsideDown,
                                    drawableWidth: 40, drawableHeight: 20)
        let c = flipped.sceneCoordinate(x: 0, y: 0)
        #expect(c.x > 0.98 && c.y > 0.97, "\(c)")
    }

    @Test func zoomedPlacementDrawsAtTheGivenScale() {
        // 4000×3000 scene at 1 drawable pixel per scene pixel in 1000×800.
        let p = ViewPlacement(sceneWidth: 4000, sceneHeight: 3000, orientation: .up,
                              region: (0, 0, 1000, 800), margin: 16, scale: 1)
        #expect(p.imageRect.width == 4000)
        #expect(p.center == SIMD2(0.5, 0.5))
        // The region's center samples the image's center.
        let mid = p.sceneCoordinate(x: 500, y: 400)
        #expect(abs(mid.x - 0.5) < 1e-3 && abs(mid.y - 0.5) < 1e-3)
        // One drawable pixel is one scene pixel.
        let next = p.sceneCoordinate(x: 501, y: 400)
        #expect(abs((next.x - mid.x) * 4000 - 1) < 1e-2)
    }

    @Test func zoomedPlacementStaysAgainstTheEdges() {
        let p = ViewPlacement(sceneWidth: 4000, sceneHeight: 3000, orientation: .up,
                              region: (0, 0, 1000, 800), scale: 1, center: SIMD2(0, 1))
        // Panned past the top-left corner: the corner sits at the region's corner.
        #expect(p.imageRect.minX == 0)
        #expect(p.imageRect.maxY == 800)
        #expect(abs(p.center.x - 0.125) < 1e-9)
        let corner = p.sceneCoordinate(x: 0, y: 799)
        #expect(corner.x >= 0 && corner.x < 1e-3 && corner.y > 0.999 && corner.y <= 1)
    }

    @Test func zoomedOutPlacementIsCentered() {
        let p = ViewPlacement(sceneWidth: 400, sceneHeight: 300, orientation: .up,
                              region: (100, 0, 1000, 800), scale: 1, center: SIMD2(0, 0))
        #expect(p.imageRect == CGRect(x: 400, y: 250, width: 400, height: 300))
    }

    @Test func zoomFollowsTheUprightImage() {
        // A portrait frame stored sideways: panning to the upright top shows the sensor's right edge.
        let p = ViewPlacement(sceneWidth: 4000, sceneHeight: 3000, orientation: .rotatedLeft,
                              region: (0, 0, 1000, 800), scale: 1, center: SIMD2(0.5, 0))
        #expect(p.imageRect.minY == 0 && p.imageRect.height == 4000)
        let top = p.sceneCoordinate(x: 500, y: 0)
        #expect(top.x > 0.999)
    }

    /// A thumbnail turns the same way as the preview.
    @Test(arguments: [RawOrientation.up, .upsideDown, .rotatedLeft, .rotatedRight])
    func uprightMatchesThePreview(_ orientation: RawOrientation) {
        let w = 5, h = 3
        var pixels: [UInt16] = []
        for y in 0..<h { for x in 0..<w { pixels += [UInt16(x), UInt16(y), 0] } }
        let image = RenderedImage(width: w, height: h, pixels: pixels, orientation: orientation).upright()
        let placement = ViewPlacement(sceneWidth: w, sceneHeight: h, orientation: orientation,
                                      region: (0, 0, image.width, image.height), scale: 1)
        for y in 0..<image.height {
            for x in 0..<image.width {
                let uv = placement.sceneCoordinate(x: x, y: y)
                let sx = Int((uv.x * Float(w)).rounded(.down)), sy = Int((uv.y * Float(h)).rounded(.down))
                let d = (y * image.width + x) * 3
                #expect(Int(image.pixels[d]) == sx && Int(image.pixels[d + 1]) == sy)
            }
        }
    }

    @Test func thumbnailMatchesTheScaledPreview() throws {
        let raw = field()
        let session = try DevelopSession(pipeline: pipeline, raw: raw)
        let small = try session.thumbnail(settings: DevelopSettings(), longEdge: raw.width / 4)
        #expect(small.width == raw.width / 4 && small.height == raw.height / 4)
        #expect(session.preparations == 1)
        // The preview's scene cache is untouched.
        let scene = try session.scene(settings: DevelopSettings(), factor: 2)
        #expect(scene.factor == 2 && session.preparations == 1)
    }
}
