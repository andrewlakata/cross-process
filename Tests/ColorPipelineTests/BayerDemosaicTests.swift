import Foundation
import RawDecode
import simd
import Testing
@testable import ColorPipeline

/// The Bayer demosaic through the 6x6 pattern table: a flat color, sampled
/// through each of the four Bayer layouts, comes back as it went in.
@Suite(.serialized) struct BayerDemosaicTests {
    let pipeline: ColorPipeline
    init() throws { pipeline = try ColorPipeline() }

    static let black: Float = 600, white: Float = 16383
    static let layouts: [[RawSensorData.Channel]] = [
        [.red, .green, .green, .blue], [.green, .red, .blue, .green],
        [.green, .blue, .red, .green], [.blue, .green, .green, .red],
    ]

    @Test(arguments: 0..<4)
    func aFlatColorComesBackExactly(layout: Int) throws {
        let color = SIMD3<Float>(0.62, 0.41, 0.18), cfa = Self.layouts[layout]
        let w = 24, h = 18
        let sites = (0..<(w * h)).map { i in
            let v = color[Int(cfa[((i / w) & 1) * 2 + ((i % w) & 1)].rawValue)]
            return UInt16((Self.black + v * (Self.white - Self.black)).rounded())
        }
        let raw = RawSensorData(width: w, height: h, photosites: sites, cfa: cfa,
                                blackLevels: [Float](repeating: Self.black, count: 4), whiteLevel: Self.white,
                                cameraWhiteBalance: [1, 1, 1], xyzToCamera: nil, metadata: RawMetadata())
        let worst = try pipeline.sceneRGB(raw).rgb.map { simd_reduce_max(abs($0 - color)) }.max()!
        #expect(worst < 0.002, "worst error \(worst)")
    }
}
