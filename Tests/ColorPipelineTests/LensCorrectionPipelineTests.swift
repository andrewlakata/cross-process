import Foundation
import Lenses
import RawDecode
import Testing
@testable import ColorPipeline

@Suite(.serialized) struct LensCorrectionPipelineTests {
    let pipeline = try! ColorPipeline()

    /// An even grey field, 64 × 40, in a plain RGGB mosaic.
    func field() -> RawSensorData {
        let width = 64, height = 40, black: Float = 512, white: Float = 16383
        let sites = [UInt16](repeating: 3512, count: width * height)
        return RawSensorData(width: width, height: height, photosites: sites,
                             cfa: [.red, .green, .green, .blue],
                             blackLevels: [black, black, black, black], whiteLevel: white,
                             cameraWhiteBalance: [1, 1, 1], xyzToCamera: nil, metadata: RawMetadata())
    }

    func green(_ image: RenderedImage, x: Int, y: Int) -> Double {
        Double(image.pixels[(y * image.width + x) * 3 + 1]) / 65535
    }

    @Test func correctionsOffChangeNothing() throws {
        let lens = LensProfile(lensName: "Test", distortion: [1, 0, -0.05, 0, 0.02], vignetting: SIMD3(-0.5, 0, 0), aspect: 1.6)
        let plain = try pipeline.render(field())
        let off = try pipeline.render(field(), lens: lens)
        #expect(plain.pixels == off.pixels)
    }

    /// Brightened by the falloff at each radius: none at the centre, the
    /// most at the corners.
    @Test func vignetteCorrectionBrightensTheCorners() throws {
        let lens = LensProfile(lensName: "Test", vignetting: SIMD3(-0.5, 0, 0), aspect: 1.6)
        var settings = DevelopSettings()
        settings.lens = LensCorrectionOptions(vignette: true, vignetteAmount: 100)
        let plain = try pipeline.render(field(), settings: settings)
        let fixed = try pipeline.render(field(), settings: settings, lens: lens)
        let centre = green(fixed, x: 32, y: 20) / green(plain, x: 32, y: 20)
        let corner = green(fixed, x: 1, y: 1) / green(plain, x: 1, y: 1)
        #expect(abs(centre - 1) < 0.02)
        #expect(corner > 1.1, "corner gain (in the encoded output) \(corner)")
        var half = settings
        half.lens.vignetteAmount = 50
        let halfway = green(try pipeline.render(field(), settings: half, lens: lens), x: 1, y: 1) / green(plain, x: 1, y: 1)
        #expect(halfway > 1.02 && halfway < corner)
    }
}
