// render: develop a raw file to a 16-bit TIFF.
//
// Default: the Metal color pipeline, written as Display P3.
// --baseline: LibRaw's own decode, linear, kept as the reference to compare against.

import ColorPipeline
import CoreGraphics
import Foundation
import ImageIO
import Lenses
import Metal
import RawDecode
import UniformTypeIdentifiers

let usage = """
    usage: render <input raw> <output.tif> [options]

      --exposure <stops>   exposure, -5...5 (pipeline only)
      --contrast <n>       contrast, -100...100 (pipeline only)
      --highlights <n>     --shadows <n>   --whites <n>   --blacks <n>
                           tone, -100...100 each (pipeline only)
      --grain <n>          film grain amount, 0...100 (pipeline only)
      --grain-size <iso>   grain size as a film ISO, 20...6400 (default 1600)
      --grain-bias <n>     how much grain fades toward black and white, 0...100 (default 100)
      --crop <w:h>         the largest centered crop of this shape, e.g. 4:5 or 65:24
      --straighten <deg>   turn the photo clockwise, -45...45, cropping to stay on it
      --rotate <n>         quarter turns clockwise on top of the camera's orientation
                           (negative for counterclockwise)
      --curve "<x,y ...>"  a tone curve on all channels (also --curve-red, -green, -blue)
      --mix <band:h,s,l>   selective color for one band (red, orange, yellow, green,
                           aqua, blue, purple, magenta), each -100...100
      --split <hh,hs,sh,ss,bal>  split toning: highlight hue and saturation, shadow
                           hue and saturation, balance (e.g. 45,30,220,25,0)
      --sharpen <amount[,radius]>  sharpening: amount 0...150, radius 0.5...3 (default 1)
      --nr <luminance[,color]>     noise reduction, each 0...100 (a raw's only)
      --lens <profile|vignette|all>  lens corrections: distortion and fringing, vignetting, or both
      --vignette-amount <0...100>    how much of the vignetting to correct (default 100)
      --bw                 black and white
      --wb <setting>       asshot | daylight | cloudy | shade | tungsten | fluorescent | flash
                           | <kelvin> | <kelvin>,<tint>  (pipeline only)
      --pick <x,y,w,h>     set white balance from a neutral area, as fractions of the
                           sensor frame before rotation (pipeline only)
      --baseline           LibRaw's linear decode instead of the pipeline
      --half               half-size output (baseline only)
      --baseline-ev <n>    baseline exposure under --exposure (default 1.25)
      --no-recovery        leave clipped highlights flat (pipeline only)
      --look <folder>      apply a converted look preset folder (pipeline only)
      --look-amount <n>    look strength, 0...2 (default 1)
      --standard           the built-in Standard look
      --standard-chroma <n>, --standard-curve <x:y,…>,
      --standard-contrast <n>, --standard-saturation <n>
                           Standard with other settings, for tuning
      --no-look-curve      skip the look's own tone curve
      --simulate-clip <f>  for testing recovery: clip the sensor at fraction f of its
                           range, as if the photo were overexposed (pipeline only)
      --space <name>       rec2020 | displayP3 | sRGB (baseline only, linear)
      --bench              also time the live render engine: scene builds and
                           develop frames at a 3000-pixel preview (pipeline only)
    """

func fail(_ message: String, code: Int32 = 2) -> Never {
    FileHandle.standardError.write(Data((message + "\n").utf8))
    exit(code)
}

var args = Array(CommandLine.arguments.dropFirst())
var baseline = false
var halfSize = false
var bench = false
var space = RawColorSpace.rec2020
var settings = DevelopSettings()
var positional: [String] = []
var pick: [Double]? = nil
var simulateClip: Float? = nil
var lookFolder: String? = nil
var standard: Look.StandardSettings? = nil
var lookCurve = true
var cropShape: Double? = nil
var straighten = 0.0

func parseWhiteBalance(_ text: String) -> WhiteBalanceSetting? {
    if let preset = WhiteBalanceSetting.presets.first(where: {
        $0.name.lowercased().replacingOccurrences(of: " ", with: "") == text.lowercased()
    }) {
        return preset.setting
    }
    let parts = text.split(separator: ",").map { Double($0) }
    guard let kelvin = parts.first ?? nil, parts.count <= 2 else { return nil }
    let tint = parts.count == 2 ? (parts[1] ?? 0) : 0
    return .custom(temperatureKelvin: kelvin, tint: tint)
}

func describe(_ wb: WhiteBalanceSetting) -> String {
    switch wb {
    case .asShot: "as shot"
    case .custom(let k, let t): "\(Int(k.rounded())) K, tint \(Int(t.rounded()))"
    case .shift(let k, let t): "temperature \(Int(k.rounded())), tint \(Int(t.rounded()))"
    }
}

@MainActor func floatValue(_ flag: String) -> Float {
    guard let text = args.first, let value = Float(text) else { fail("\(flag) needs a number\n\n\(usage)") }
    args.removeFirst()
    return value
}

while !args.isEmpty {
    let arg = args.removeFirst()
    switch arg {
    case "--baseline": baseline = true
    case "--half": halfSize = true
    case "--bench": bench = true
    case "--baseline-ev": settings.baselineExposureEV = floatValue(arg)
    case "--no-recovery": settings.highlightRecovery = false
    case "--look":
        guard let path = args.first else { fail(usage) }
        args.removeFirst()
        lookFolder = path
    case "--look-amount": settings.lookAmount = floatValue(arg)
    case "--standard": standard = Look.StandardSettings.tuned
    case "--standard-chroma":
        standard = standard ?? .tuned
        standard!.chroma = Double(floatValue(arg))
    case "--standard-contrast":
        standard = standard ?? .tuned
        standard!.contrast = Double(floatValue(arg))
    case "--standard-saturation":
        standard = standard ?? .tuned
        standard!.saturation = Double(floatValue(arg))
    case "--standard-curve":
        // Points "x:y,x:y,…" between (0,0) and (1,1).
        guard let text = args.first else { fail(usage) }
        args.removeFirst()
        standard = standard ?? .tuned
        standard!.lightness = [SIMD2(0, 0)] + text.split(separator: ",").map {
            let p = $0.split(separator: ":").compactMap { Double($0) }
            return SIMD2(p[0], p[1])
        } + [SIMD2(1, 1)]
    case "--no-look-curve": lookCurve = false
    case "--simulate-clip": simulateClip = floatValue(arg)
    case "--exposure": settings.exposureEV = floatValue(arg)
    case "--contrast": settings.contrast = floatValue(arg)
    case "--highlights": settings.highlights = floatValue(arg)
    case "--shadows": settings.shadows = floatValue(arg)
    case "--whites": settings.whites = floatValue(arg)
    case "--blacks": settings.blacks = floatValue(arg)
    case "--grain": settings.grainAmount = floatValue(arg)
    case "--grain-size": settings.grainSize = floatValue(arg)
    case "--grain-bias": settings.grainMidtonesBias = floatValue(arg)
    case "--crop":
        let parts = (args.first ?? "").split(separator: ":").compactMap { Double($0) }
        guard parts.count == 2, parts[0] > 0, parts[1] > 0 else { fail("--crop: give a shape like 4:5\n\n\(usage)") }
        cropShape = parts[0] / parts[1]
        args.removeFirst()
    case "--curve", "--curve-red", "--curve-green", "--curve-blue":
        // Points "x,y x,y ...", 0...1, on display-encoded values.
        let points = (args.first ?? "").split(separator: " ").compactMap { pair -> SIMD2<Double>? in
            let xy = pair.split(separator: ",").compactMap { Double($0) }
            return xy.count == 2 ? SIMD2(xy[0], xy[1]) : nil
        }.sorted { $0.x < $1.x }
        guard points.count >= 2 else { fail("\(arg): give points like \"0,0 0.25,0.2 1,1\"\n\n\(usage)") }
        let channel: ToneCurve.Channel = switch arg {
        case "--curve-red": .red
        case "--curve-green": .green
        case "--curve-blue": .blue
        default: .master
        }
        settings.toneCurve[channel] = points
        args.removeFirst()
    case "--mix":
        // "band:hue,saturation,luminance", e.g. blue:0,-20,-40
        let parts = (args.first ?? "").split(separator: ":")
        let values = parts.count == 2 ? parts[1].split(separator: ",").compactMap { Double($0) } : []
        guard parts.count == 2, values.count == 3,
              let band = ColorMixer.Band.allCases.first(where: { $0.title.lowercased() == parts[0].lowercased() })
        else { fail("--mix: give a band and three values, like blue:0,-20,-40\n\n\(usage)") }
        settings.colorMixer.hue[band.rawValue] = values[0]
        settings.colorMixer.saturation[band.rawValue] = values[1]
        settings.colorMixer.luminance[band.rawValue] = values[2]
        args.removeFirst()
    case "--split":
        let v = (args.first ?? "").split(separator: ",").compactMap { Double($0) }
        guard v.count == 5 else { fail("--split: give five numbers, like 45,30,220,25,0\n\n\(usage)") }
        settings.splitToning.highlightHue = v[0]
        settings.splitToning.highlightSaturation = v[1]
        settings.splitToning.shadowHue = v[2]
        settings.splitToning.shadowSaturation = v[3]
        settings.splitToning.balance = v[4]
        args.removeFirst()
    case "--sharpen":
        let v = (args.first ?? "").split(separator: ",").compactMap { Double($0) }
        guard (1...2).contains(v.count), Sharpening.amountRange.contains(v[0]),
              v.count == 1 || Sharpening.radiusRange.contains(v[1])
        else { fail("--sharpen: give an amount 0...150 and optionally a radius 0.5...3, like 40,1\n\n\(usage)") }
        settings.sharpening = Sharpening(amount: v[0], radius: v.count == 2 ? v[1] : Sharpening.defaultRadius)
        args.removeFirst()
    case "--nr":
        let v = (args.first ?? "").split(separator: ",").compactMap { Double($0) }
        guard (1...2).contains(v.count), v.allSatisfy(NoiseReduction.range.contains)
        else { fail("--nr: give luminance and optionally colour noise reduction, 0...100, like 40,25\n\n\(usage)") }
        settings.noiseReduction = NoiseReduction(luminance: v[0], color: v.count == 2 ? v[1] : 0)
        args.removeFirst()
    case "--lens":
        guard let choice = args.first else { fail("--lens: give profile, vignette or all\n\n\(usage)") }
        args.removeFirst()
        switch choice {
        case "profile": settings.lens.profile = true
        case "vignette": settings.lens.vignette = true
        case "all": settings.lens.profile = true; settings.lens.vignette = true
        default: fail("--lens: give profile, vignette or all\n\n\(usage)")
        }
    case "--vignette-amount": settings.lens.vignetteAmount = Double(floatValue(arg))
    case "--bw": settings.blackAndWhite = true
    case "--rotate":
        guard let text = args.first, let turns = Int(text) else { fail("--rotate: give quarter turns\n\n\(usage)") }
        args.removeFirst()
        settings.rotation = ((turns % 4) + 4) % 4
    case "--straighten":
        guard let text = args.first, let degrees = Double(text), abs(degrees) <= 45 else {
            fail("--straighten: give degrees, -45...45\n\n\(usage)")
        }
        straighten = degrees
        args.removeFirst()
    case "--wb":
        guard let text = args.first, let wb = parseWhiteBalance(text) else { fail("--wb: unknown setting\n\n\(usage)") }
        args.removeFirst()
        settings.whiteBalance = wb
    case "--pick":
        guard let text = args.first else { fail(usage) }
        let parts = text.split(separator: ",").compactMap { Double($0) }
        guard parts.count == 4 else { fail("--pick needs x,y,w,h") }
        args.removeFirst()
        pick = parts
    case "--space":
        guard let value = args.first, let parsed = RawColorSpace(rawValue: value) else { fail(usage) }
        args.removeFirst()
        space = parsed
    case "-h", "--help":
        print(usage)
        exit(0)
    default:
        positional.append(arg)
    }
}
guard positional.count == 2 else { fail(usage) }
let input = URL(fileURLWithPath: positional[0])
settings.grainSeed = Grain.seed(forName: input.lastPathComponent)
let output = URL(fileURLWithPath: positional[1])

/// Times the live render engine the way the develop view uses it.
func runBench(pipeline: ColorPipeline, raw: RawSensorData, settings: DevelopSettings) throws {
    let clock = ContinuousClock()
    func ms(_ d: Duration) -> String {
        String(format: "%.1f ms", Double(d.components.seconds) * 1000 + Double(d.components.attoseconds) / 1e15)
    }
    var t = clock.now
    let session = try DevelopSession(pipeline: pipeline, raw: raw)
    print("bench: upload \(ms(clock.now - t))")
    let factor = session.binFactor(fitting: 3000)
    t = clock.now
    let scene = try session.scene(settings: settings, factor: factor)
    print("bench: first scene \(scene.width) × \(scene.height) (1/\(factor)), prepare + bin: \(ms(clock.now - t))")
    t = clock.now
    _ = try session.scene(settings: settings, factor: factor + 1)
    print("bench: rebin for a new preview size: \(ms(clock.now - t))")
    var warmer = settings
    warmer.whiteBalance = .custom(temperatureKelvin: 6500, tint: 10)
    t = clock.now
    _ = try session.scene(settings: warmer, factor: factor)
    print("bench: white balance change, prepare + bin: \(ms(clock.now - t))")

    // Develop frames into a drawable-sized float16 texture, as the view does.
    let descriptor = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .rgba16Float, width: 3000, height: 2000,
                                                              mipmapped: false)
    descriptor.usage = [.shaderWrite]
    descriptor.storageMode = .private
    guard let target = pipeline.device.makeTexture(descriptor: descriptor) else { fail("bench: no texture", code: 1) }
    let placement = ViewPlacement(sceneWidth: scene.width, sceneHeight: scene.height, orientation: scene.orientation,
                                  drawableWidth: 3000, drawableHeight: 2000, margin: 32)
    for withLook in [false, true] where !withLook || settings.look != nil {
        var frame = settings
        if !withLook { frame.look = nil }
        var gpu: [Double] = [], wall: [Double] = []
        for i in 0..<30 {
            frame.exposureEV = settings.exposureEV + Float(i % 5) * 0.1
            let start = clock.now
            guard let commands = pipeline.queue.makeCommandBuffer() else { fail("bench: no command buffer", code: 1) }
            try pipeline.encodeView(scene, settings: frame, placement: placement, into: target, commands: commands)
            commands.commit()
            commands.waitUntilCompleted()
            gpu.append((commands.gpuEndTime - commands.gpuStartTime) * 1000)
            let d = clock.now - start
            wall.append(Double(d.components.seconds) * 1000 + Double(d.components.attoseconds) / 1e15)
        }
        let g = gpu.dropFirst(5).sorted(), w = wall.dropFirst(5).sorted()
        print(String(format: "bench: develop frame 3000 × 2000%@: GPU %.2f ms median, %.2f ms worst; encode to done %.2f ms",
                     withLook ? " with look" : "", g[g.count / 2], g.last!, w[w.count / 2]))
    }
    t = clock.now
    _ = try session.export(settings: settings)
    print("bench: full-resolution export through the same engine: \(ms(clock.now - t))")
}

func writeTIFF(width: Int, height: Int, pixels: [UInt16], colorSpace: CGColorSpace,
               orientation: Int, to url: URL) throws {
    let data = pixels.withUnsafeBufferPointer { Data(buffer: $0) }
    guard let provider = CGDataProvider(data: data as CFData),
          let image = CGImage(
              width: width, height: height,
              bitsPerComponent: 16, bitsPerPixel: 48, bytesPerRow: width * 6,
              space: colorSpace,
              bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.none.rawValue
                  | CGBitmapInfo.byteOrder16Little.rawValue),
              provider: provider, decode: nil, shouldInterpolate: false,
              intent: .defaultIntent),
          let dest = CGImageDestinationCreateWithURL(url as CFURL, UTType.tiff.identifier as CFString, 1, nil)
    else {
        throw CocoaError(.fileWriteUnknown)
    }
    let properties = [kCGImagePropertyOrientation: orientation] as CFDictionary
    CGImageDestinationAddImage(dest, image, properties)
    guard CGImageDestinationFinalize(dest) else { throw CocoaError(.fileWriteUnknown) }
}

func linearSpace(_ space: RawColorSpace) -> CGColorSpace {
    let name: CFString = switch space {
    case .rec2020: CGColorSpace.linearITUR_2020
    case .displayP3: CGColorSpace.linearDisplayP3
    case .sRGB: CGColorSpace.linearSRGB
    }
    return CGColorSpace(name: name)!
}

func describe(_ m: RawMetadata) {
    print("\(m.make) \(m.model)  \(m.lens)")
    let shutter = m.shutterSeconds >= 1 || m.shutterSeconds <= 0
        ? "\(m.shutterSeconds) s" : "1/\(Int((1 / m.shutterSeconds).rounded())) s"
    print("ISO \(Int(m.iso))  \(shutter)  f/\(m.aperture)  \(Int(m.focalLengthMillimeters)) mm")
}

do {
    let clock = ContinuousClock()
    let start = clock.now
    let data = try RawDecoder.load(input)
    let loaded = clock.now

    if baseline {
        let image = try RawDecoder.decodeLinear(data, colorSpace: space, halfSize: halfSize)
        let decoded = clock.now
        try writeTIFF(width: image.width, height: image.height, pixels: image.pixels,
                      colorSpace: linearSpace(space), orientation: 1, to: output)
        describe(image.metadata)
        print("\(image.width) × \(image.height), LibRaw baseline, linear \(space.rawValue)")
        print("read \(loaded - start), decode \(decoded - loaded), write \(clock.now - decoded)")
    } else {
        if let standard {
            settings.look = Look.makeStandard(standard)
            print("look: Standard")
        } else if let lookFolder {
            var look = try Look.load(folder: URL(fileURLWithPath: lookFolder))
            look.useToneCurve = look.useToneCurve && lookCurve
            settings.look = look
            print("look: \(look.name)\(look.useToneCurve ? " with its tone curve" : "")")
        }
        var raw = try RawDecoder.sensorData(data)
        if let f = simulateClip {
            // One white level for all positions, at fraction f of the smallest range.
            let black = raw.blackLevels.max()!
            let white = (black + f * (raw.whiteLevel - black)).rounded()
            raw.photosites = raw.photosites.map { min($0, UInt16(white)) }
            raw.whiteLevel = white
        }
        let unpacked = clock.now
        if let pick {
            guard let rgb = raw.averageCameraRGB(x: pick[0], y: pick[1], width: pick[2], height: pick[3]),
                  let matrix = raw.xyzToCamera,
                  let picked = WhiteBalanceSolution.setting(neutralCameraRGB: rgb, xyzToCamera: matrix)
            else { fail("--pick: no usable neutral in that area", code: 1) }
            settings.whiteBalance = picked
            print("picked white balance: \(describe(picked))")
        }
        let pipeline = try ColorPipeline()
        let ready = clock.now
        var lens: LensProfile?
        if settings.lens.isOn {
            let m = raw.metadata
            lens = LensProfile.find(url: input, make: m.make, model: m.model, lens: m.lens,
                                    focal: Double(m.focalLengthMillimeters), aperture: Double(m.aperture),
                                    width: raw.width, height: raw.height)
            print("lens: \(lens.map { "\($0.lensName): \($0.summary)" } ?? "nothing known of \(m.lens)")")
        }
        var image = try pipeline.render(raw, settings: settings, lens: lens)
        if cropShape != nil || straighten != 0 {
            image = image.upright()
            let size = SIMD2(Double(image.width), Double(image.height))
            let crop = CropGeometry.largest(aspect: cropShape ?? size.x / size.y, angle: straighten, image: size)
            image = image.cropped(crop)
            print("crop: \(image.width) × \(image.height), turned \(straighten)°")
        }
        let rendered = clock.now
        try writeTIFF(width: image.width, height: image.height, pixels: image.pixels,
                      colorSpace: CGColorSpace(name: CGColorSpace.displayP3)!,
                      orientation: image.orientation.exifValue, to: output)
        describe(raw.metadata)
        if raw.xyzToCamera == nil { print("warning: no camera matrix; colors are uncalibrated") }
        let asShot = WhiteBalanceSolution(xyzToCamera: raw.xyzToCamera,
                                          asShotMultipliers: raw.cameraWhiteBalance, setting: .asShot)
        var clipped = [0, 0, 0], sites = [0, 0, 0]
        for y in 0..<raw.height {
            for x in 0..<raw.width {
                let pos = raw.patternIndex(x: x, y: y), c = Int(raw.cfa[pos].rawValue)
                let level = raw.blackLevels[pos] + ColorPipeline.clipFraction * (raw.whiteLevel - raw.blackLevels[pos])
                sites[c] += 1
                if Float(raw.photosites[y * raw.width + x]) >= level { clipped[c] += 1 }
            }
        }
        print("clipped R/G/B: " + (0..<3).map { String(format: "%.3f%%", 100 * Double(clipped[$0]) / Double(max(1, sites[$0]))) }
            .joined(separator: " / "))
        if let (k, t) = asShot.temperatureTint {
            print("as shot: \(describe(.custom(temperatureKelvin: k, tint: t)))   rendered: \(describe(settings.whiteBalance))")
        }
        print("\(image.width) × \(image.height), pipeline v\(ColorPipeline.version), Display P3")
        if bench { try runBench(pipeline: pipeline, raw: raw, settings: settings) }
        print("read \(loaded - start), unpack \(unpacked - loaded), GPU setup \(ready - unpacked), render \(rendered - ready), write \(clock.now - rendered)")
    }
    print("wrote \(output.path)")
} catch {
    fail("render: \(error)", code: 1)
}
