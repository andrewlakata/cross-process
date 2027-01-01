import ColorPipeline
import CoreGraphics
import Foundation
import ImageIO
import RawDecode
import Testing
import UniformTypeIdentifiers

/// JPEGs: with no edits a JPEG comes back as it was; the sliders then move
/// it the way they say.
@Suite struct DisplayImageTests {
    let pipeline: ColorPipeline
    init() throws { pipeline = try ColorPipeline() }

    /// A colourful sRGB test card, as a JPEG with the given EXIF orientation.
    static func writeJPEG(width: Int = 96, height: Int = 64, orientation: Int = 1) throws -> URL {
        var bytes = [UInt8](repeating: 255, count: width * height * 4)
        for y in 0..<height {
            for x in 0..<width {
                let i = (y * width + x) * 4
                bytes[i] = UInt8(x * 255 / (width - 1))
                bytes[i + 1] = UInt8(y * 255 / (height - 1))
                bytes[i + 2] = UInt8((x + y) % 2 == 0 ? 200 : 60)
                // A neutral grey ramp along the top rows.
                if y < 8 { bytes[i] = bytes[i]; bytes[i + 1] = bytes[i]; bytes[i + 2] = bytes[i] }
            }
        }
        let space = CGColorSpace(name: CGColorSpace.sRGB)!
        let context = CGContext(data: &bytes, width: width, height: height, bitsPerComponent: 8,
                                bytesPerRow: width * 4, space: space,
                                bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)!
        let image = context.makeImage()!
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("cp-jpeg-\(UUID().uuidString).jpg")
        let destination = CGImageDestinationCreateWithURL(url as CFURL, UTType.jpeg.identifier as CFString, 1, nil)!
        CGImageDestinationAddImage(destination, image, [
            kCGImageDestinationLossyCompressionQuality: 1.0,
            kCGImagePropertyOrientation: orientation,
        ] as CFDictionary)
        #expect(CGImageDestinationFinalize(destination))
        return url
    }

    /// The JPEG as macOS shows it: upright, in Display P3, 16 bits, sRGB curve.
    static func reference(_ url: URL) -> (width: Int, height: Int, pixels: [UInt16]) {
        let source = CGImageSourceCreateWithURL(url as CFURL, nil)!
        let image = CGImageSourceCreateThumbnailAtIndex(source, 0, [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: 4096,
        ] as CFDictionary)!
        let w = image.width, h = image.height
        var rgba = [UInt16](repeating: 0, count: w * h * 4)
        let context = CGContext(data: &rgba, width: w, height: h, bitsPerComponent: 16, bytesPerRow: w * 8,
                                space: CGColorSpace(name: CGColorSpace.displayP3)!,
                                bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue | CGBitmapInfo.byteOrder16Little.rawValue)!
        context.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
        var rgb = [UInt16]()
        rgb.reserveCapacity(w * h * 3)
        for i in 0..<(w * h) { rgb += rgba[(i * 4)..<(i * 4 + 3)] }
        return (w, h, rgb)
    }

    func render(_ url: URL, _ settings: DevelopSettings = DevelopSettings()) throws -> RenderedImage {
        let session = try DevelopSession(pipeline: pipeline, image: try ImageDecoder.decode(url))
        return try session.export(settings: settings)
    }

    @Test func noEditsGiveTheImageBack() throws {
        let url = try Self.writeJPEG()
        defer { try? FileManager.default.removeItem(at: url) }
        let ours = try render(url)
        let theirs = Self.reference(url)
        #expect(ours.width == theirs.width && ours.height == theirs.height)
        let worst = zip(ours.pixels, theirs.pixels).map { abs(Int($0) - Int($1)) }.max() ?? .max
        // Under one 8-bit step (257): half floats and ColorSync round a little differently.
        let at = zip(ours.pixels, theirs.pixels).map { abs(Int($0) - Int($1)) }.firstIndex(of: worst) ?? 0
        #expect(worst < 257, "worst difference \(worst) of 65535 at \(at / 3 % ours.width),\(at / 3 / ours.width) ch \(at % 3): ours \(ours.pixels[at]) theirs \(theirs.pixels[at]); first ours \(Array(ours.pixels[0..<6])) theirs \(Array(theirs.pixels[0..<6]))")
    }

    @Test(arguments: [6, 8, 3])
    func turnedJPEGsComeUpright(orientation: Int) throws {
        let url = try Self.writeJPEG(orientation: orientation)
        defer { try? FileManager.default.removeItem(at: url) }
        let ours = try render(url)
        let theirs = Self.reference(url)
        #expect(ours.orientation == .up)
        #expect(ours.width == theirs.width && ours.height == theirs.height)
        let worst = zip(ours.pixels, theirs.pixels).map { abs(Int($0) - Int($1)) }.max() ?? .max
        #expect(worst < 257)
        let header = try ImageDecoder.header(of: url)
        #expect(header.metadata.imageWidth == theirs.width && header.metadata.imageHeight == theirs.height)
    }

    /// The mean of the grey ramp along the top, as R, G, B.
    static func grey(_ image: RenderedImage) -> SIMD3<Double> {
        var sum = SIMD3<Double>.zero
        for y in 0..<8 {
            for x in 0..<image.width {
                let i = (y * image.width + x) * 3
                sum += SIMD3(Double(image.pixels[i]), Double(image.pixels[i + 1]), Double(image.pixels[i + 2]))
            }
        }
        return sum / Double(8 * image.width) / 65535
    }

    @Test func temperatureAndTintMoveFromZero() throws {
        let url = try Self.writeJPEG()
        defer { try? FileManager.default.removeItem(at: url) }
        let plain = Self.grey(try render(url))
        #expect(abs(plain.x - plain.z) < 0.01 && abs(plain.x - plain.y) < 0.01)
        let warm = Self.grey(try render(url, DevelopSettings(whiteBalance: .shift(temperature: 50, tint: 0))))
        let cool = Self.grey(try render(url, DevelopSettings(whiteBalance: .shift(temperature: -50, tint: 0))))
        let magenta = Self.grey(try render(url, DevelopSettings(whiteBalance: .shift(temperature: 0, tint: 50))))
        let green = Self.grey(try render(url, DevelopSettings(whiteBalance: .shift(temperature: 0, tint: -50))))
        #expect(warm.x > warm.z + 0.03, "warmer: more red than blue \(warm)")
        #expect(cool.z > cool.x + 0.03, "cooler: more blue than red \(cool)")
        #expect(magenta.y < min(magenta.x, magenta.z) - 0.01, "magenta: less green \(magenta)")
        #expect(green.y > max(green.x, green.z) + 0.01, "greener \(green)")
        // A shift of nothing is no change.
        let none = Self.grey(try render(url, DevelopSettings(whiteBalance: .shift(temperature: 0, tint: 0))))
        #expect(simd_distance(none, plain) < 1e-6)
    }

    @Test func exposureAndContrastAreRelativeToTheImage() throws {
        let url = try Self.writeJPEG()
        defer { try? FileManager.default.removeItem(at: url) }
        let plain = try render(url)
        let brighter = try render(url, DevelopSettings(exposureEV: 1))
        // Doubled linear light: an 18% grey goes to 36%.
        let p = Self.grey(plain).x, b = Self.grey(brighter).x
        #expect(b > p + 0.1)
        var contrast = DevelopSettings()
        contrast.contrast = 50
        let punchy = try render(url, contrast)
        let mean = { (i: RenderedImage) in i.pixels.reduce(0.0) { $0 + Double($1) } / Double(i.pixels.count) }
        let spread = { (i: RenderedImage) -> Double in
            let m = mean(i)
            return i.pixels.reduce(0.0) { $0 + (Double($1) - m) * (Double($1) - m) }
        }
        #expect(spread(punchy) > spread(plain))
    }

    @Test func previewsAreShrunk() throws {
        let url = try Self.writeJPEG(width: 400, height: 300)
        defer { try? FileManager.default.removeItem(at: url) }
        let session = try DevelopSession(pipeline: pipeline, image: try ImageDecoder.decode(url))
        let small = try session.thumbnail(settings: DevelopSettings(), longEdge: 100)
        #expect(max(small.width, small.height) <= 200 && max(small.width, small.height) >= 100)
        #expect(session.isDisplayImage)
    }

    /// A panorama wider than Metal's largest texture is scaled down to fit
    /// as it's decoded, so it opens instead of stopping the app.
    @Test func anImageWiderThanTheGPUAllowsIsScaledDown() throws {
        let url = try Self.writeJPEG(width: 20000, height: 40)
        defer { try? FileManager.default.removeItem(at: url) }
        let image = try ImageDecoder.decode(url)
        #expect(image.width == ImageDecoder.maxEdge)
        #expect(image.height == 33 || image.height == 32)
        let session = try DevelopSession(pipeline: pipeline, image: image)
        let scene = try session.scene(settings: DevelopSettings(), factor: 1)
        #expect(scene.width == ImageDecoder.maxEdge)
    }

    /// One that gets past decoding too big is refused with an error.
    @Test func anImageTooBigForTheGPUIsRefused() throws {
        let context = CGContext(data: nil, width: ImageDecoder.maxEdge + 1, height: 1, bitsPerComponent: 8,
                                bytesPerRow: 0, space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)!
        let image = try #require(ImageDecoder.image(from: context.makeImage()!))
        #expect(throws: (any Error).self) { try DevelopSession(pipeline: pipeline, image: image) }
    }

    /// While the next photo opens, the loupe still shows the last one; Auto
    /// and the picker tell them apart by which session built the scene.
    @Test func aSessionKnowsItsOwnScenes() throws {
        let url = try Self.writeJPEG()
        defer { try? FileManager.default.removeItem(at: url) }
        let first = try DevelopSession(pipeline: pipeline, image: try ImageDecoder.decode(url))
        let second = try DevelopSession(pipeline: pipeline, image: try ImageDecoder.decode(url))
        var settings = DevelopSettings()
        settings.whiteBalance = .shift(temperature: -100, tint: 8)
        let scene = try first.scene(settings: settings, factor: 1)
        #expect(first.built(scene))
        #expect(!second.built(scene))
        #expect(!first.built(nil))
    }
}

import simd
