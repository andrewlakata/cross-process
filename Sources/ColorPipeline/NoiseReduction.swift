import Foundation
import Metal
import RawDecode

/// Noise reduction for raws: Luminance smooths the fine grain of high-ISO
/// photos, Color the blotches of false colour in their shadows; 0 leaves
/// each alone. Lightroom's scale, 0...100.
///
/// It works on the scene image as it's built (camera RGB, linear), split
/// into luminance and two colour differences. Each is averaged with its
/// neighbours by an edge-avoiding à-trous wavelet: a few passes at doubling
/// spacing, every neighbour counted less the more it differs, measured
/// against the photo's own noise. So the sliders mean the same at ISO 100
/// and 12800: the noise is measured on the raw (differences between
/// neighbouring photosites of one colour, in square-root terms, where photon
/// noise is alike at every brightness), not guessed from the ISO.
public struct NoiseReduction: Equatable, Sendable {
    public var luminance: Double
    public var color: Double

    public static let range = 0.0...100.0

    public init(luminance: Double = 0, color: Double = 0) {
        self.luminance = luminance
        self.color = color
    }

    public var isOn: Bool { luminance > 0 || color > 0 }

    /// What a raw starts with: colour 25, luminance 0, as in Lightroom, so
    /// shadows and high ISOs aren't speckled with false colour.
    public static let standard = NoiseReduction(luminance: 0, color: 25)

    /// Added under the square root: the read noise floor, in scene units
    /// (1 is the white point), so the shadows' noise isn't overrated.
    static let offset: Float = 0.002
    /// Luminance noise in the demosaiced image, per unit of photosite noise.
    static let demosaicedShare: Float = 0.6
    /// Wavelet levels for each, at the full size: spacing 1, 2, 4 for
    /// luminance (fine grain); up to 16 for colour (wide blotches).
    static let luminanceLevels = 3
    static let colorLevels = 5
    /// Ranges at 100, in multiples of the noise.
    static let luminanceRange: Float = 2
    static let colorRange: Float = 5
    static let edgeRange: Float = 3

    /// One pass's settings: level `level` of the full-size wavelet on a
    /// scene binned by `factor`, given the noise at full size. Nil where the
    /// level is finer than the binning (that averaging is done already).
    func pass(level: Int, factor: Int, noise: Float) -> (dilation: Int, luma: Float, chroma: Float, edge: Float)? {
        let spacing = 1 << level
        guard spacing >= factor else { return nil }
        let sigma = noise * Self.demosaicedShare / Float(1 << level)
        let finest = noise * Self.demosaicedShare / Float(max(factor, 1))
        // Square roots: an edge-avoiding average only starts to bite as its
        // range nears the noise, so a straight line would waste the slider's
        // lower half.
        let luma = level < Self.luminanceLevels ? Float((luminance / 100).squareRoot()) * Self.luminanceRange * sigma : 0
        let chroma = level < Self.colorLevels
            ? Float((color / 100).squareRoot()) * Self.colorRange * sigma * Float(2).squareRoot() : 0
        guard luma > 0 || chroma > 0 else { return nil }
        return (spacing / max(factor, 1), luma, chroma, Self.edgeRange * finest)
    }
}

struct NoiseEstimateParams {
    var width: UInt32, height: UInt32, step: UInt32, period: UInt32
    var cols: UInt32, offset: Float, ceiling: Float, pad: Float = 0
}

struct NoisePassParams {
    var lumaRange: Float, chromaRange: Float, edgeRange: Float, offset: Float
    var dilation: Int32, pad0: Int32 = 0, pad1: Int32 = 0, pad2: Int32 = 0
}

extension ColorPipeline {
    /// The photo's noise: the typical difference between neighbouring
    /// photosites of one colour, in square-root units (median absolute
    /// difference, so edges and texture barely count).
    func noiseLevel(cfa: MTLBuffer, info: RawSensorData, ceiling: Double) throws -> Float {
        let period = info.isXTrans ? 6 : 2
        var step = max(1, Int((Double(info.width * info.height) / 250_000).squareRoot()))
        if step % 2 == 0 { step += 1 }   // odd, so every colour is sampled
        let cols = info.width / step, rows = info.height / step
        guard cols > 0, rows > 0,
              let out = device.makeBuffer(length: cols * rows * 4, options: .storageModeShared),
              let commands = queue.makeCommandBuffer(),
              let encoder = commands.makeComputeCommandEncoder()
        else { throw ColorPipelineError.gpu("could not measure the noise") }
        memset(out.contents(), 0xFF, out.length)   // -nan: skipped
        var params = NoiseEstimateParams(width: UInt32(info.width), height: UInt32(info.height), step: UInt32(step),
                                         period: UInt32(period), cols: UInt32(cols), offset: NoiseReduction.offset,
                                         ceiling: Float(ceiling * 0.95))
        encoder.setComputePipelineState(noiseEstimate)
        encoder.setBuffer(cfa, offset: 0, index: 0)
        encoder.setBuffer(out, offset: 0, index: 1)
        encoder.setBytes(&params, length: MemoryLayout<NoiseEstimateParams>.stride, index: 2)
        encoder.dispatchThreads(MTLSize(width: cols, height: rows, depth: 1),
                                threadsPerThreadgroup: Self.groupSize2D(noiseEstimate))
        encoder.endEncoding()
        try run(commands)
        let values = UnsafeBufferPointer(start: out.contents().bindMemory(to: Float.self, capacity: cols * rows),
                                         count: cols * rows)
        var usable = values.filter { $0 >= 0 }
        guard usable.count > 100 else { return 0 }
        let mid = usable.count / 2
        usable.withUnsafeMutableBufferPointer { b in
            // Partial sort to the median.
            var lo = 0, hi = b.count - 1
            while lo < hi {
                let pivot = b[(lo + hi) / 2]
                var i = lo, j = hi
                while i <= j {
                    while b[i] < pivot { i += 1 }
                    while b[j] > pivot { j -= 1 }
                    if i <= j { b.swapAt(i, j); i += 1; j -= 1 }
                }
                if mid <= j { hi = j } else if mid >= i { lo = i } else { break }
            }
        }
        // Median absolute difference to the noise of one photosite.
        return usable[mid] / 0.6745 / Float(2).squareRoot()
    }

    /// Reduces the noise of a scene image (binned by `factor`) in place.
    func denoise(_ scene: MTLTexture, _ nr: NoiseReduction, noise: Float, factor: Int) throws {
        let passes = (0..<max(NoiseReduction.luminanceLevels, NoiseReduction.colorLevels))
            .compactMap { nr.pass(level: $0, factor: factor, noise: noise) }
        guard noise > 0, !passes.isEmpty else { return }
        let descriptor = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .rgba16Float, width: scene.width,
                                                                  height: scene.height, mipmapped: false)
        descriptor.usage = [.shaderRead, .shaderWrite]
        descriptor.storageMode = .private
        guard var a = device.makeTexture(descriptor: descriptor), var b = device.makeTexture(descriptor: descriptor),
              let commands = queue.makeCommandBuffer(),
              let encoder = commands.makeComputeCommandEncoder()
        else { throw ColorPipelineError.gpu("could not allocate noise reduction for \(scene.width) × \(scene.height)") }
        let grid = MTLSize(width: scene.width, height: scene.height, depth: 1)
        encoder.setComputePipelineState(noiseForward)
        encoder.setTexture(scene, index: 0)
        encoder.setTexture(a, index: 1)
        encoder.dispatchThreads(grid, threadsPerThreadgroup: Self.groupSize2D(noiseForward))
        encoder.setComputePipelineState(noisePass)
        for pass in passes {
            var params = NoisePassParams(lumaRange: pass.luma, chromaRange: pass.chroma, edgeRange: pass.edge,
                                         offset: NoiseReduction.offset, dilation: Int32(pass.dilation))
            encoder.setTexture(a, index: 0)
            encoder.setTexture(b, index: 1)
            encoder.setBytes(&params, length: MemoryLayout<NoisePassParams>.stride, index: 0)
            encoder.dispatchThreads(grid, threadsPerThreadgroup: Self.groupSize2D(noisePass))
            swap(&a, &b)
        }
        encoder.setComputePipelineState(noiseInverse)
        encoder.setTexture(a, index: 0)
        encoder.setTexture(scene, index: 1)
        encoder.dispatchThreads(grid, threadsPerThreadgroup: Self.groupSize2D(noiseInverse))
        encoder.endEncoding()
        try run(commands)
    }
}
