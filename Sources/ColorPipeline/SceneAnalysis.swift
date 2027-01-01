import Metal
import simd

/// Reading a scene image back for the white balance picker and the Auto
/// buttons. A raw's scene holds camera RGB scaled by its white balance
/// multipliers; a finished image's holds linear Rec. 2020.
extension ColorPipeline {
    /// The scene's pixels in a rectangle (clamped to the image), as RGB.
    func pixels(of scene: SceneImage, x: Int, y: Int, width: Int, height: Int) throws -> [SIMD3<Float>] {
        let x0 = min(max(0, x), scene.width - 1), y0 = min(max(0, y), scene.height - 1)
        let w = min(width, scene.width - x0), h = min(height, scene.height - y0)
        guard w > 0, h > 0,
              let shared = device.makeBuffer(length: w * h * 8, options: .storageModeShared),
              let commands = queue.makeCommandBuffer(),
              let blit = commands.makeBlitCommandEncoder()
        else { throw ColorPipelineError.gpu("could not read back") }
        blit.copy(from: scene.texture, sourceSlice: 0, sourceLevel: 0, sourceOrigin: MTLOrigin(x: x0, y: y0, z: 0),
                  sourceSize: MTLSize(width: w, height: h, depth: 1),
                  to: shared, destinationOffset: 0, destinationBytesPerRow: w * 8, destinationBytesPerImage: w * h * 8)
        blit.endEncoding()
        try run(commands)
        let halves = shared.contents().bindMemory(to: Float16.self, capacity: w * h * 4)
        return (0..<w * h).map { SIMD3(Float(halves[$0 * 4]), Float(halves[$0 * 4 + 1]), Float(halves[$0 * 4 + 2])) }
    }

    /// Every `step`th pixel of the scene, across and down.
    func samples(of scene: SceneImage, longEdge: Int = 800) throws -> [SIMD3<Float>] {
        let all = try pixels(of: scene, x: 0, y: 0, width: scene.width, height: scene.height)
        let step = max(1, max(scene.width, scene.height) / longEdge)
        guard step > 1 else { return all }
        var out: [SIMD3<Float>] = []
        out.reserveCapacity((scene.width / step + 1) * (scene.height / step + 1))
        for y in stride(from: 0, to: scene.height, by: step) {
            for x in stride(from: 0, to: scene.width, by: step) { out.append(all[y * scene.width + x]) }
        }
        return out
    }

    /// Whether a scene pixel is clipped (a clipped channel no longer tells
    /// the light's colour).
    private static func clipped(_ p: SIMD3<Float>, _ scene: SceneImage) -> Bool {
        Double(p.max()) >= 0.97 * scene.ceiling
    }

    /// The white balance that makes the area around `uv` (0...1 on the
    /// scene texture) neutral, `radius` scene pixels each way; nil if the
    /// area is all clipped or black.
    public func neutralWhiteBalance(_ scene: SceneImage, at uv: SIMD2<Double>, radius: Int) throws
        -> WhiteBalanceSetting? {
        let cx = Int(uv.x * Double(scene.width)), cy = Int(uv.y * Double(scene.height))
        let r = max(1, radius)
        let area = try pixels(of: scene, x: cx - r, y: cy - r, width: 2 * r + 1, height: 2 * r + 1)
            .filter { !Self.clipped($0, scene) && $0.min() > 0 }
        guard !area.isEmpty else { return nil }
        let mean = SIMD3<Double>(area.reduce(SIMD3<Float>.zero, +)) / Double(area.count)
        return whiteBalance(neutral: mean, scene)
    }

    /// The white balance that makes a scene colour neutral.
    private func whiteBalance(neutral mean: SIMD3<Double>, _ scene: SceneImage) -> WhiteBalanceSetting? {
        if scene.displayReferred { return WhiteBalanceSolution.shift(neutralizing: mean) }
        guard let matrix = scene.balance.xyzToCamera else { return nil }
        // Undo the multipliers: camera RGB as the sensor saw it.
        return WhiteBalanceSolution.setting(neutralCameraRGB: mean / scene.balance.multipliers, xyzToCamera: matrix)
    }

    /// An automatic white balance: the light, among real ones (along the
    /// daylight and tungsten curve, with a little tint either way), that
    /// turns the most of the photo's textured detail neutral. Smooth areas
    /// count for little, so a blue sky or a plain wall can't pass for grey;
    /// and the camera's own reading (`near`, as temperature and tint; for a
    /// finished image, its own balance) is preferred where the photo doesn't
    /// argue clearly for something else, since a large green or blue area
    /// would otherwise pull the balance toward its opposite.
    public func autoWhiteBalance(_ scene: SceneImage, near: (kelvin: Double, tint: Double)? = nil) throws
        -> WhiteBalanceSetting? {
        let w = scene.width, h = scene.height
        guard w > 8, h > 8 else { return nil }
        let all = try pixels(of: scene, x: 0, y: 0, width: w, height: h)
        // What a light of this colour looks like in the scene's own terms:
        // camera RGB for a raw, linear Rec. 2020 for a finished image.
        let response: (Chromaticity) -> SIMD3<Float>
        let toSource: SIMD3<Float>
        if scene.displayReferred {
            response = { SIMD3<Float>(ColorMath.rec2020ToXYZ.inverse * $0.xyz) }
            toSource = SIMD3(repeating: 1)
        } else {
            guard let f = scene.balance.xyzToCamera?.map(Double.init) else { return nil }
            let xyzToCam = simd_double3x3(rows: [SIMD3(f[0], f[1], f[2]), SIMD3(f[3], f[4], f[5]), SIMD3(f[6], f[7], f[8])])
            response = { SIMD3<Float>(xyzToCam * $0.xyz) }
            toSource = SIMD3<Float>(1 / scene.balance.multipliers)
        }
        // Samples, each weighted by the local change in brightness.
        var samples: [(color: SIMD3<Float>, weight: Float)] = []
        let step = max(1, Int((Double(w * h) / 40000).squareRoot()))
        func level(_ p: SIMD3<Float>) -> Float { log2(max(p.sum(), 1e-6)) }
        for y in stride(from: 1, to: h - 1, by: step) {
            for x in stride(from: 1, to: w - 1, by: step) {
                let i = y * w + x
                let p = all[i]
                guard !Self.clipped(p, scene), p.min() > 0 else { continue }
                let texture = abs(level(all[i + 1]) - level(all[i - 1])) + abs(level(all[i + w]) - level(all[i - w]))
                samples.append((p * toSource, min(texture, 1)))
            }
        }
        guard samples.count > 100 else { return nil }
        // The darkest tenth is mostly noise.
        let floor = samples.map { $0.color.sum() }.sorted()[samples.count / 10]
        samples.removeAll { $0.color.sum() <= floor }

        let prior = near ?? Planckian.temperatureTint(of: .d65)
        let priorMired = 1e6 / prior.kelvin
        func score(mired: Double, tint: Double) -> Double {
            let n = response(Planckian.chromaticity(kelvin: 1e6 / mired, tint: tint))
            guard n.min() > 0 else { return 0 }
            var support: Float = 0
            for s in samples {
                let b = s.color / n
                if abs(logf(b.x / b.y)) < 0.06, abs(logf(b.z / b.y)) < 0.06 { support += s.weight }
            }
            let dm = (mired - priorMired) / 70, dt = (tint - prior.tint) / 20
            return Double(support) * exp(-(dm * dm + dt * dt) / 2)
        }
        var best = (score: 0.0, mired: priorMired, tint: prior.tint)
        for mired in stride(from: 80.0, through: 420.0, by: 5) {
            for tint in stride(from: -20.0, through: 40.0, by: 5) {
                let s = score(mired: mired, tint: tint)
                if s > best.score { best = (s, mired, tint) }
            }
        }
        guard best.score > 0 else { return nil }
        // Finer, around the best.
        let coarse = best
        for mired in stride(from: coarse.mired - 4, through: coarse.mired + 4, by: 1) {
            for tint in stride(from: coarse.tint - 4, through: coarse.tint + 4, by: 1) {
                let s = score(mired: mired, tint: tint)
                if s > best.score { best = (s, mired, tint) }
            }
        }
        let kelvin = (1e6 / best.mired).rounded(), tint = best.tint.rounded()
        if scene.displayReferred {
            let light = Planckian.chromaticity(kelvin: kelvin, tint: tint)
            return WhiteBalanceSolution.shift(neutralizing: ColorMath.rec2020ToXYZ.inverse * light.xyz)
        }
        return .custom(temperatureKelvin: kelvin, tint: tint)
    }

    /// An automatic exposure, as the Exposure slider's value: the photo's
    /// typical brightness (the geometric mean, the way light meters average)
    /// brought to middle grey, held back so the brightest parts aren't
    /// pushed far past white. The value is what the slider needs with
    /// these settings' other exposure (the baseline, or a camera profile's).
    public func autoExposure(_ scene: SceneImage, settings: DevelopSettings) throws -> Float? {
        // What develop adds before the slider: a raw's baseline (or a camera
        // profile's); nothing for a finished image, whose exposure is the
        // slider alone (`applyDisplayReferred`).
        let baseline: Float
        if scene.displayReferred {
            baseline = 0
        } else if let profile = settings.look?.cameraProfile {
            baseline = Float(Self.profileBaselineEV + profile.baselineExposureOffset)
        } else {
            baseline = settings.baselineExposureEV
        }
        let row = scene.balance.cameraToWorking.transpose * ColorMath.rec2020ToXYZ.transpose.columns.1
        let weights = SIMD3<Float>(row)
        let all = try samples(of: scene)
        var lum = all.map { simd_dot($0, weights) }.filter { $0 > 1e-5 }
        guard lum.count > 100 else { return nil }
        lum.sort()
        // The darkest and brightest 2% left out of the mean.
        let inner = lum[(lum.count / 50)..<(lum.count - lum.count / 50)]
        let mean = exp2(inner.reduce(0) { $0 + log2($1) } / Float(inner.count))
        var ev = log2(0.18 / mean)
        // The 99.5th percentile no more than about 2.5 stops above white: a
        // raw's display transform rolls that off. A finished image has no
        // room past white, where it just clips, so there no further than white.
        let limit: Float
        if scene.displayReferred {
            // Each channel, as any one reaching white clips.
            let peaks = all.map { $0.max() }.sorted()
            limit = log2(1 / max(peaks[min(peaks.count - 1, peaks.count * 995 / 1000)], 1e-5))
        } else {
            let bright = lum[min(lum.count - 1, lum.count * 995 / 1000)]
            limit = log2(5.6 / bright)
        }
        ev = min(ev, limit)
        ev -= baseline
        // Twentieths of a stop; rounding never takes it past the limit.
        var rounded = (ev * 20).rounded() / 20
        if rounded + baseline > limit { rounded -= 0.05 }
        return min(max(rounded, -5), 5)
    }
}
