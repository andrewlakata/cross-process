import Foundation
import simd
import Testing
@testable import ColorPipeline
import RawDecode

@Suite("Sharpening")
struct SharpeningTests {
    let pipeline: ColorPipeline

    init() throws { pipeline = try ColorPipeline() }

    /// A grey raw, dark left of `edge` and light from it on.
    func step(dark: Float, light: Float, edge: Int = 16, width: Int = 32, height: Int = 16) -> RawSensorData {
        let black: Float = 512, white: Float = 16383
        var sites = [UInt16](repeating: 0, count: width * height)
        for y in 0..<height {
            for x in 0..<width {
                let f = x < edge ? dark : light
                sites[y * width + x] = UInt16((black + f * (white - black)).rounded())
            }
        }
        return RawSensorData(width: width, height: height, photosites: sites, cfa: [.red, .green, .green, .blue],
                             blackLevels: [black, black, black, black], whiteLevel: white,
                             cameraWhiteBalance: [1, 1, 1], xyzToCamera: nil, metadata: RawMetadata())
    }

    func pixel(_ image: RenderedImage, x: Int, y: Int) -> SIMD3<Float> {
        let i = (y * image.width + x) * 3
        return SIMD3(Float(image.pixels[i]), Float(image.pixels[i + 1]), Float(image.pixels[i + 2])) / 65535
    }

    func sharpened(_ amount: Double, radius: Double = 1) -> DevelopSettings {
        var s = DevelopSettings()
        s.sharpening = Sharpening(amount: amount, radius: radius)
        return s
    }

    @Test func offChangesNothing() throws {
        let raw = step(dark: 0.05, light: 0.3)
        let plain = try pipeline.render(raw, settings: DevelopSettings())
        let zero = try pipeline.render(raw, settings: sharpened(0, radius: 2))
        #expect(plain.pixels == zero.pixels)
    }

    @Test func aFlatFieldStaysFlat() throws {
        let raw = step(dark: 0.2, light: 0.2)
        let plain = try pipeline.render(raw, settings: DevelopSettings())
        let sharp = try pipeline.render(raw, settings: sharpened(150, radius: 3))
        for (x, y) in [(0, 0), (5, 3), (16, 8), (31, 15)] {
            #expect(simd_reduce_max(abs(pixel(sharp, x: x, y: y) - pixel(plain, x: x, y: y))) < 1e-3)
        }
    }

    @Test func edgesGetCrisperAndStayGrey() throws {
        let raw = step(dark: 0.05, light: 0.3)
        let plain = try pipeline.render(raw, settings: DevelopSettings())
        let sharp = try pipeline.render(raw, settings: sharpened(100))
        let y = 8
        // Beside the edge: the dark side darker, the light side lighter.
        #expect(pixel(sharp, x: 15, y: y).y < pixel(plain, x: 15, y: y).y - 0.01)
        #expect(pixel(sharp, x: 16, y: y).y > pixel(plain, x: 16, y: y).y + 0.01)
        // Away from it, nothing.
        for x in [2, 29] {
            #expect(simd_reduce_max(abs(pixel(sharp, x: x, y: y) - pixel(plain, x: x, y: y))) < 1e-3)
        }
        // All three channels move together: no colour fringe of its own (the
        // demosaic leaves a little colour right at the edge; it isn't made worse).
        let p = pixel(sharp, x: 16, y: y), q = pixel(plain, x: 16, y: y)
        #expect(abs((p.x - p.z) / p.y - (q.x - q.z) / q.y) < 0.05, "\(p) vs \(q)")
        let near = pixel(sharp, x: 18, y: y)
        #expect(near.max() - near.min() < 2e-3, "\(near)")
    }

    @Test func moreAmountSharpensMore() throws {
        let raw = step(dark: 0.05, light: 0.3)
        let some = pixel(try pipeline.render(raw, settings: sharpened(40)), x: 16, y: 8).y
        let more = pixel(try pipeline.render(raw, settings: sharpened(120)), x: 16, y: 8).y
        #expect(more > some)
    }

    @Test func aBinnedPreviewFadesRadiiItCannotDraw() {
        let s = Sharpening(amount: 100, radius: 1)
        #expect(s.scaled(factor: 1) == (1.5, 1))
        let binned = s.scaled(factor: 4)
        #expect(binned.radius == 0.5)
        #expect(binned.strength < 0.5)
    }

    @Test func theMaskComparesWithTheNeighbours() {
        // A pixel brighter than its neighbours gets brighter; a flat one doesn't change.
        let up = Sharpening.change(centre: 0.3, axis: [0.2, 0.2, 0.2, 0.2], diagonal: [0.2, 0.2, 0.2, 0.2],
                                   strength: 1, floor: 0.01)
        #expect(up > 0)
        #expect(Sharpening.change(centre: 0.2, axis: [0.2, 0.2, 0.2, 0.2], diagonal: [0.2, 0.2, 0.2, 0.2],
                                  strength: 1, floor: 0.01) == 0)
    }
}
