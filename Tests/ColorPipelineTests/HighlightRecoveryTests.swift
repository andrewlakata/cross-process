import Foundation
import RawDecode
import simd
import Testing
@testable import ColorPipeline

@Suite(.serialized) struct HighlightRecoveryTests {
    let pipeline: ColorPipeline
    init() throws { pipeline = try ColorPipeline() }

    static let black: Float = 512, white: Float = 16383
    static let width = 96, height = 24

    /// A warm surface (red twice the mean of green and blue) lit by a ramp
    /// from left to right, bright enough on the right that red saturates.
    /// Returns the raw and the true, unclipped normalized value per photosite.
    static func warmRamp(color: SIMD3<Double> = SIMD3(1.0, 0.6, 0.4),
                         from: Double = 0.3, to: Double = 1.5,
                         wb: [Float] = [1, 1, 1]) -> (RawSensorData, [Double]) {
        var sites = [UInt16](repeating: 0, count: width * height)
        var truth = [Double](repeating: 0, count: width * height)
        for y in 0..<height {
            for x in 0..<width {
                let light = from + (to - from) * Double(x) / Double(width - 1)
                let c = (y & 1, x & 1) == (0, 0) ? 0 : ((y & 1, x & 1) == (1, 1) ? 2 : 1)
                let v = color[c] * light
                truth[y * width + x] = v
                sites[y * width + x] = UInt16((black + Float(min(v, 1)) * (white - black)).rounded())
            }
        }
        let raw = RawSensorData(width: width, height: height, photosites: sites,
                                cfa: [.red, .green, .green, .blue],
                                blackLevels: [black, black, black, black], whiteLevel: white,
                                cameraWhiteBalance: wb, xyzToCamera: nil, metadata: RawMetadata())
        return (raw, truth)
    }

    static func isClipped(_ truth: Double) -> Bool { truth >= Double(ColorPipeline.clipFraction) }

    @Test func clippedRedIsRebuiltFromGreenAndBlue() throws {
        let (raw, truth) = Self.warmRamp()
        let rebuilt = try pipeline.reconstructedCFA(raw)
        var worst = 0.0, checked = 0
        // Stay away from the frame edges and the clipping boundary itself.
        for y in 2..<(Self.height - 2) {
            for x in 2..<(Self.width - 2) where y % 2 == 0 && x % 2 == 0 {
                let i = y * Self.width + x
                guard Self.isClipped(truth[i]), truth[i] > 1.05 else { continue }
                worst = max(worst, abs(Double(rebuilt[i]) - truth[i]) / truth[i])
                checked += 1
            }
        }
        #expect(checked > 50)
        #expect(worst < 0.03, "worst relative error \(worst)")
    }

    @Test func unclippedPhotositesAreUntouched() throws {
        let (raw, truth) = Self.warmRamp()
        let rebuilt = try pipeline.reconstructedCFA(raw)
        for i in truth.indices where truth[i] < 0.95 {
            #expect(abs(Double(rebuilt[i]) - truth[i]) < 1e-3)
        }
    }

    @Test func rebuiltValuesNeverDropBelowTheClipLevel() throws {
        // Red with a white balance multiplier of 2: a clipped red is at least 2× the clip.
        // Green and blue are dim enough here to stay unclipped, so red is rebuilt
        // from them, and their low values would pull it under what the sensor proved.
        let (raw, truth) = Self.warmRamp(color: SIMD3(1.0, 0.3, 0.2), wb: [2, 1, 1.2])
        let rebuilt = try pipeline.reconstructedCFA(raw)
        var checked = 0
        for y in 0..<Self.height {
            for x in 0..<Self.width where y % 2 == 0 && x % 2 == 0 {
                let i = y * Self.width + x
                guard Self.isClipped(truth[i]) else { continue }
                #expect(rebuilt[i] >= 2 * ColorPipeline.clipFraction - 1e-4)
                checked += 1
            }
        }
        #expect(checked > 20)
    }

    @Test func fullyBlownAreasStayNeutral() throws {
        // Everything saturates: there is no color left to recover.
        let (raw, _) = Self.warmRamp(from: 3, to: 4)
        let rebuilt = try pipeline.reconstructedCFA(raw)
        #expect(rebuilt.allSatisfy { $0 == ColorPipeline.clipFraction })
    }

    @Test func fullyBlownAreasAreAtLeastAsBrightAsEveryChannelsClip() throws {
        // With red's multiplier at 2, a fully blown area is at least 2× the clip
        // level in every channel, so it is not darker than its recovered edges.
        let (raw, _) = Self.warmRamp(from: 3, to: 4, wb: [2, 1, 1.5])
        let rebuilt = try pipeline.reconstructedCFA(raw)
        #expect(rebuilt.allSatisfy { abs($0 - 2 * ColorPipeline.clipFraction) < 1e-5 })
    }

    @Test func recoveryOffCapsAtTheClipLevel() throws {
        let (raw, _) = Self.warmRamp(wb: [1.8, 1, 1.4])
        let rebuilt = try pipeline.reconstructedCFA(raw, settings: DevelopSettings(highlightRecovery: false))
        #expect(rebuilt.max()! <= 1)
    }

    @Test func pullingExposureRevealsRecoveredDetail() throws {
        // In the clipped part of the ramp, recovery keeps the red channel
        // rising with the light instead of flattening at the clip level.
        let (raw, truth) = Self.warmRamp()
        let settings = DevelopSettings(exposureEV: -1.5, baselineExposureEV: 0)
        func redAt(_ image: RenderedImage, x: Int) -> Float {
            Float(image.pixels[((Self.height / 2) * Self.width + x) * 3]) / 65535
        }
        let firstClipped = (0..<Self.width).first { Self.isClipped(truth[(Self.height / 2) * Self.width + $0]) }!
        let a = firstClipped + 12, b = Self.width - 6
        let on = try pipeline.render(raw, settings: settings)
        var offSettings = settings
        offSettings.highlightRecovery = false
        let off = try pipeline.render(raw, settings: offSettings)
        let riseOn = redAt(on, x: b) - redAt(on, x: a)
        let riseOff = redAt(off, x: b) - redAt(off, x: a)
        // Without recovery, displayed red only creeps up from the green mixed in
        // by the output conversion; with it, red keeps following the light.
        #expect(riseOn > riseOff + 0.03, "on \(riseOn), off \(riseOff)")
    }

    /// Two surfaces whose red clips, side by side: a warm orange on the left and
    /// a pinkish red on the right, with very different red-to-green ratios. One
    /// image-wide ratio would rebuild at least one of them badly.
    static func twoReds() -> (RawSensorData, [Double]) {
        let w = 1024, h = 256
        let left = SIMD3<Double>(1.0, 0.6, 0.4), right = SIMD3<Double>(1.0, 0.25, 0.55)
        var sites = [UInt16](repeating: 0, count: w * h)
        var truth = [Double](repeating: 0, count: w * h)
        for y in 0..<h {
            let light = 0.3 + 1.2 * Double(y) / Double(h - 1)
            for x in 0..<w {
                let color = x < w / 2 ? left : right
                let c = (y & 1, x & 1) == (0, 0) ? 0 : ((y & 1, x & 1) == (1, 1) ? 2 : 1)
                let v = color[c] * light
                truth[y * w + x] = v
                sites[y * w + x] = UInt16((black + Float(min(v, 1)) * (white - black)).rounded())
            }
        }
        let raw = RawSensorData(width: w, height: h, photosites: sites, cfa: [.red, .green, .green, .blue],
                                blackLevels: [black, black, black, black], whiteLevel: white,
                                cameraWhiteBalance: [1, 1, 1], xyzToCamera: nil, metadata: RawMetadata())
        return (raw, truth)
    }

    @Test func eachSurfaceIsRebuiltWithItsOwnColor() throws {
        let (raw, truth) = Self.twoReds()
        let rebuilt = try pipeline.reconstructedCFA(raw)
        let w = raw.width
        for (name, columns) in [("orange", 8..<(w / 2 - 320)), ("pink", (w / 2 + 320)..<(w - 8))] {
            var worst = 0.0, checked = 0
            for y in 2..<(raw.height - 2) where y % 2 == 0 {
                for x in columns where x % 2 == 0 {
                    let i = y * w + x
                    guard truth[i] > 1.05 else { continue }
                    worst = max(worst, abs(Double(rebuilt[i]) - truth[i]) / truth[i])
                    checked += 1
                }
            }
            #expect(checked > 1000, "\(name)")
            #expect(worst < 0.03, "\(name): worst relative error \(worst)")
        }
    }
}

@Suite struct HighlightRatioFieldTests {
    @Test func tilesWithoutSamplesUseTheWholeImageRatio() {
        // 8x1 tiles; only tile 0 has samples of red/green, log ratio 0.5.
        var sums = [Double](repeating: 0, count: 8 * 9), counts = sums
        sums[1] = 0.5 * 1000; counts[1] = 1000
        let field = HighlightRatioField(tilesX: 8, tilesY: 1, sums: sums, counts: counts)
        #expect(abs(field.logRatios[1] - 0.5) < 1e-6)
        #expect(abs(field.logRatios[7 * 9 + 1] - 0.5) < 1e-6)
    }

    @Test func wellSampledTilesKeepTheirOwnRatio() {
        // Left four tiles say 0.2, right four say 0.9, each with plenty of samples.
        var sums = [Double](repeating: 0, count: 8 * 9), counts = sums
        for t in 0..<8 {
            counts[t * 9 + 1] = 2000
            sums[t * 9 + 1] = (t < 4 ? 0.2 : 0.9) * 2000
        }
        let field = HighlightRatioField(tilesX: 8, tilesY: 1, sums: sums, counts: counts)
        #expect(abs(field.logRatios[0 * 9 + 1] - 0.2) < 0.01)
        #expect(abs(field.logRatios[7 * 9 + 1] - 0.9) < 0.01)
        // Near the boundary the field blends smoothly between the two.
        #expect(field.logRatios[3 * 9 + 1] > 0.2 && field.logRatios[4 * 9 + 1] < 0.9)
    }

    @Test func missingPairsGoThroughTheThirdChannel() {
        // Red/blue and blue/green measured; red/green never was.
        var sums = [Double](repeating: 0, count: 9), counts = sums
        sums[2] = 0.3 * 100; counts[2] = 100   // log(R/B)
        sums[7] = 0.4 * 100; counts[7] = 100   // log(B/G)
        let field = HighlightRatioField(tilesX: 1, tilesY: 1, sums: sums, counts: counts)
        #expect(abs(field.logRatios[1] - 0.7) < 1e-6)
    }
}
