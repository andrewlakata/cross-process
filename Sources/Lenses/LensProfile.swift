import Foundation

/// What is known of one photo's lens: its corrections from the raw itself
/// (a Nikon's distortion) and from Lensfun (distortion for lenses the raw
/// says nothing of, colour fringing, vignetting), in this image's own
/// units, ready to become a `LensCorrection`.
public struct LensProfile: Equatable, Sendable {
    public enum Source: String, Sendable { case camera, lensfun }

    /// The lens as the camera names it (or Lensfun, when it names it better).
    public var lensName: String
    public var distortionSource: Source?
    public var tcaSource: Source?
    public var vignettingSource: Source?

    /// Source over output radius, in half-diagonals, before the zoom that fills the frame.
    var distortion: [Double]?
    /// Whether `distortion` takes the output radius as it is (a Nikon's)
    /// or scaled by the fill zoom first (Lensfun's).
    var distortionScalesInside = false
    var tca: (red: SIMD3<Double>, blue: SIMD3<Double>)?
    var vignetting: SIMD3<Double>?
    /// Long side over short.
    var aspect: Double

    public static func == (a: Self, b: Self) -> Bool {
        a.lensName == b.lensName && a.distortion == b.distortion && a.vignetting == b.vignetting
            && a.tca?.red == b.tca?.red && a.tca?.blue == b.tca?.blue && a.aspect == b.aspect
            && a.distortionSource == b.distortionSource
    }

    /// A profile made by hand (tests): distortion as source over output
    /// radius in half-diagonals, vignetting as the falloff's k1, k2, k3.
    public init(lensName: String, distortion: [Double]? = nil, vignetting: SIMD3<Double>? = nil, aspect: Double) {
        self.lensName = lensName
        self.distortion = distortion
        self.vignetting = vignetting
        self.aspect = aspect
        distortionSource = distortion == nil ? nil : .camera
        vignettingSource = vignetting == nil ? nil : .lensfun
    }

    public var hasProfile: Bool { distortion != nil || tca != nil }
    public var hasVignetting: Bool { vignetting != nil }

    /// Everything known of the photo's lens; nil when nothing is.
    /// `url` is read for corrections the raw carries; the rest is the
    /// raw's own description of the shot.
    public static func find(url: URL?, make: String, model: String, lens: String,
                            focal: Double, aperture: Double, width: Int, height: Int,
                            database: LensDatabase? = .shared) -> LensProfile? {
        guard width > 0, height > 0 else { return nil }
        let aspect = Double(max(width, height)) / Double(min(width, height))
        var profile = LensProfile(lensName: lens.trimmingCharacters(in: .whitespaces), aspect: aspect)

        if make.lowercased().hasPrefix("nikon"), let url, let nikon = NikonLensData.read(url) {
            let d = nikon.distortion
            profile.distortion = [1, 0, d.c3, d.c2, d.c1]
            profile.distortionSource = .camera
        }

        if let db = database, focal > 0 {
            let camera = db.camera(make: make, model: model)
            if let found = db.lens(named: lens, cameraMake: make, camera: camera) {
                if profile.lensName.isEmpty || !profile.lensName.contains(where: \.isLetter) || profile.lensName.hasPrefix(" ") {
                    profile.lensName = found.model.last ?? found.model[0]
                }
                let cropCamera = camera?.crop ?? 1
                // This image's half-diagonal over each unit Lensfun measures in.
                let halfDiagonal = 21.6333 / cropCamera
                let calibrationDiagonal = 21.6333 / found.crop
                let k = halfDiagonal / (calibrationDiagonal / (found.aspect * found.aspect + 1).squareRoot())
                let kv = halfDiagonal / calibrationDiagonal
                if profile.distortion == nil, let p = found.distortion(at: focal) {
                    profile.distortion = (0..<5).map { p[$0] * pow(k, Double($0)) }
                    profile.distortionScalesInside = true
                    profile.distortionSource = .lensfun
                }
                if let (r, b) = found.tca(at: focal), (r != SIMD3(1, 0, 0) || b != SIMD3(1, 0, 0)) {
                    let scale = SIMD3(1, k, k * k)
                    profile.tca = (r * scale, b * scale)
                    profile.tcaSource = .lensfun
                }
                if aperture > 0, let v = found.vignetting(at: focal, aperture: aperture) {
                    profile.vignetting = v * SIMD3(kv * kv, pow(kv, 4), pow(kv, 6))
                    profile.vignettingSource = .lensfun
                }
            }
        }
        guard profile.distortion != nil || profile.tca != nil || profile.vignetting != nil else { return nil }
        return profile
    }

    /// The pipeline's correction for these options; nil for none.
    public func correction(_ options: LensCorrectionOptions) -> LensCorrection? {
        var c = LensCorrection()
        if options.profile {
            if let d = distortion {
                if distortionScalesInside {
                    // Lensfun scales the output first, then distorts: s·D(s·r). Find s so it fills.
                    var s = 1.0
                    for _ in 0..<6 {
                        let scaled = (0..<5).map { s * d[$0] * pow(s, Double($0)) }
                        s /= LensCorrection.fill({ r in scaled[0] + r * (scaled[1] + r * (scaled[2] + r * (scaled[3] + r * scaled[4]))) }, aspect: aspect)
                    }
                    c.geometry = (0..<5).map { s * d[$0] * pow(s, Double($0)) }
                } else {
                    let fill = LensCorrection.fill({ r in d[0] + r * (d[1] + r * (d[2] + r * (d[3] + r * d[4]))) }, aspect: aspect)
                    c.geometry = d.map { $0 / fill }
                }
            }
            if let tca { (c.red, c.blue) = tca }
        }
        if options.vignette, let vignetting, options.vignetteAmount > 0 {
            c.vignette = vignetting
            c.vignetteAmount = min(max(options.vignetteAmount, 0), 100) / 100
        }
        return c.isIdentity ? nil : c
    }

    /// A line for the panel: the lens and where its corrections come from.
    public var summary: String {
        var parts: [String] = []
        if let s = distortionSource { parts.append("distortion " + (s == .camera ? "from the camera" : "from Lensfun")) }
        if tcaSource != nil { parts.append("fringing from Lensfun") }
        if vignettingSource != nil { parts.append("vignetting from Lensfun") }
        return parts.joined(separator: ", ")
    }
}
