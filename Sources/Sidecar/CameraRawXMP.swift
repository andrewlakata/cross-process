import Foundation

/// A photo's edits as Adobe Camera Raw settings (`crs:`), the XMP develop
/// settings other raw editors read: Lightroom, Camera Raw and Bridge read
/// them all; darktable imports exposure, blacks, crop, the master tone curve,
/// the eight-colour HSL sliders, grain and the rating from them (when its
/// darkroom opens a photo it has no history for); Capture One reads only the
/// rating and other metadata. Written beside the photo's own sidecar, which
/// stays the record of everything (looks, highlight recovery, …).
///
/// Lightroom's controls do not render the same as this app's, so a photo
/// opened elsewhere starts from the same intent, not the same pixels.
public enum CameraRawXMP {
    public static let crsNS = "http://ns.adobe.com/camera-raw-settings/1.0/"
    public static let tiffNS = "http://ns.adobe.com/tiff/1.0/"

    /// What a crop needs: the visible image in the sensor's orientation and
    /// the EXIF orientation that turns it upright (1, 3, 6 or 8), as the
    /// camera recorded it.
    public struct Frame: Equatable, Sendable {
        public var width: Int
        public var height: Int
        public var orientation: Int
        public init(width: Int, height: Int, orientation: Int) {
            self.width = width
            self.height = height
            self.orientation = orientation
        }

        /// The same frame with `quarterTurns` more turns clockwise: the
        /// orientation other editors show it in once turned in this app.
        public func turned(by quarterTurns: Int) -> Frame {
            let cycle = [1, 6, 3, 8]
            guard let i = cycle.firstIndex(of: orientation) else { return self }
            return Frame(width: width, height: height, orientation: cycle[(((i + quarterTurns) % 4) + 4) % 4])
        }
    }

    public enum Value: Equatable {
        case text(String)
        /// An ordered list (rdf:Seq), such as a tone curve's points.
        case list([String])
        /// Text in an element of its own rather than an attribute.
        case element(String)
    }

    /// Every property this app writes, so stale ones (a crop since removed)
    /// are taken out; others in the file are left alone.
    static let owned: [String] = {
        var names = ["Version", "ProcessVersion", "HasSettings", "WhiteBalance", "Temperature", "Tint",
                     "Exposure2012", "Contrast2012", "Highlights2012", "Shadows2012", "Whites2012", "Blacks2012",
                     "Vibrance", "Saturation", "ConvertToGrayscale", "CameraProfile",
                     "ToneCurveName2012", "ToneCurvePV2012", "ToneCurvePV2012Red", "ToneCurvePV2012Green",
                     "ToneCurvePV2012Blue", "GrainAmount", "GrainSize", "GrainFrequency",
                     "HasCrop", "CropTop", "CropLeft", "CropBottom", "CropRight", "CropAngle",
                     "Sharpness", "SharpenRadius", "LuminanceSmoothing", "ColorNoiseReduction",
                     "LensProfileEnable", "LensProfileDistortionScale", "LensProfileVignettingScale", "AutoLateralCA"]
        for kind in ["HueAdjustment", "SaturationAdjustment", "LuminanceAdjustment", "GrayMixer"] {
            names += bands.map { kind + $0 }
        }
        return names
    }()

    /// Selective color's bands, in its order.
    static let bands = ["Red", "Orange", "Yellow", "Green", "Aqua", "Blue", "Purple", "Magenta"]

    /// Lightroom's white balance presets, by the names this app uses.
    static let whiteBalanceNames: Set<String> = ["Daylight", "Cloudy", "Shade", "Tungsten", "Fluorescent", "Flash"]

    /// The `crs:` properties for these settings (nil removes one), and the
    /// `tiff:` ones a crop or a rotation needs. `frame` is as the camera
    /// recorded it; the settings' rotation turns it.
    public static func properties(_ s: EditSettings, frame: Frame?) -> (crs: [String: Value?], tiff: [String: Value?]) {
        let frame = frame?.turned(by: s.rotation ?? 0)
        var crs: [String: Value?] = Dictionary(uniqueKeysWithValues: owned.map { ($0, nil) })
        var tiff: [String: Value?] = ["ImageWidth": nil, "ImageLength": nil, "Orientation": nil]
        func put(_ name: String, _ text: String) { crs[name] = .text(text) }
        func int(_ v: Double?) -> String {
            let r = Int((v ?? 0).rounded())
            return r > 0 ? "+\(r)" : "\(r)"
        }

        put("Version", "15.0")
        put("ProcessVersion", "11.0")
        put("HasSettings", "True")

        switch s.whiteBalance {
        case .custom(let kelvin, let tint)?:
            let name = s.whiteBalancePreset.flatMap { whiteBalanceNames.contains($0) ? $0 : nil } ?? "Custom"
            put("WhiteBalance", name)
            put("Temperature", "\(Int(kelvin.rounded()))")
            put("Tint", int(tint))
        default:
            put("WhiteBalance", "As Shot")
        }

        put("Exposure2012", String(format: "%+.2f", s.exposureEV ?? 0))
        put("Contrast2012", int(s.contrast))
        put("Highlights2012", int(s.highlights))
        put("Shadows2012", int(s.shadows))
        put("Whites2012", int(s.whites))
        put("Blacks2012", int(s.blacks))
        put("Vibrance", int(s.vibrance))
        put("Saturation", int(s.saturation))

        let grey = s.blackAndWhite == true
        put("ConvertToGrayscale", grey ? "True" : "False")
        // Lightroom's own camera profiles go by name; looks made for this
        // app have no Lightroom equivalent and are left out.
        if let look = s.look, look.path.lowercased().hasSuffix(".dcp") { put("CameraProfile", look.name) }

        let mixer = s.colorMixer
        for (i, band) in bands.enumerated() {
            put("HueAdjustment" + band, int(mixer?.hue[safe: i]))
            put("SaturationAdjustment" + band, int(mixer?.saturation[safe: i]))
            put("LuminanceAdjustment" + band, int(mixer?.luminance[safe: i]))
            // In black and white, Lightroom's colour filters are its gray mixer.
            if grey { put("GrayMixer" + band, int(mixer?.luminance[safe: i])) }
        }

        // Lightroom's Split Toning: the same numbers. (Its Color Grading
        // reads these too, as the shadow and highlight wheels.)
        // Hues and saturations are written unsigned, as Lightroom writes them.
        let split = s.splitToning
        func plain(_ v: Double?) -> String { "\(Int((v ?? 0).rounded()))" }
        put("SplitToningShadowHue", plain(split?.shadowHue))
        put("SplitToningShadowSaturation", plain(split?.shadowSaturation))
        put("SplitToningHighlightHue", plain(split?.highlightHue))
        put("SplitToningHighlightSaturation", plain(split?.highlightSaturation))
        put("SplitToningBalance", int(split?.balance))

        // Lightroom's Sharpening Amount and Radius. Written at 0 too: left
        // out, Lightroom would sharpen by its own default.
        put("Sharpness", plain(s.sharpening?.amount))
        let radius: Double = s.sharpening?.radius ?? 1
        put("SharpenRadius", String(format: "%+.1f", radius))
        // Lightroom's Noise Reduction, written as it is, colour 25 when not
        // set (the app's standard and Lightroom's own default for a raw).
        let noise = s.noiseReduction ?? .standard
        put("LuminanceSmoothing", plain(noise.luminance))
        put("ColorNoiseReduction", plain(noise.color))

        // Lightroom's profile corrections: one switch, with distortion and
        // vignetting each scaled (0 is none) and fringing on its own switch.
        let lens = s.lensCorrection
        let distortion = lens?.profile == true, vignette = lens?.vignette == true
        put("LensProfileEnable", distortion || vignette ? "1" : "0")
        put("LensProfileDistortionScale", distortion ? "100" : "0")
        put("LensProfileVignettingScale", vignette ? plain(lens?.vignetteAmount) : "0")
        put("AutoLateralCA", distortion ? "1" : "0")

        let curves: [(String, [[Double]]?)] = [("ToneCurvePV2012", s.toneCurve?.master), ("ToneCurvePV2012Red", s.toneCurve?.red),
                                              ("ToneCurvePV2012Green", s.toneCurve?.green), ("ToneCurvePV2012Blue", s.toneCurve?.blue)]
        let straight = [["0, 0"], ["255, 255"]].flatMap { $0 }
        for (name, points) in curves {
            crs[name] = .list(points.map(curvePoints) ?? straight)
        }
        put("ToneCurveName2012", curves.contains { $0.1 != nil } ? "Custom" : "Linear")

        if let amount = s.grainAmount, amount > 0 {
            put("GrainAmount", "\(Int(amount.rounded()))")
            put("GrainSize", "\(grainSize(iso: s.grainSize ?? 1600))")
            put("GrainFrequency", "50")
        } else {
            put("GrainAmount", "0")
        }

        if let crop = s.crop, let frame, frame.width > 0, frame.height > 0,
           let box = cropBox(crop, frame: frame) {
            put("HasCrop", "True")
            put("CropLeft", String(format: "%.6f", box.left))
            put("CropTop", String(format: "%.6f", box.top))
            put("CropRight", String(format: "%.6f", box.right))
            put("CropBottom", String(format: "%.6f", box.bottom))
            // darktable turns the corners by +CropAngle to square the crop, so
            // a positive CropAngle is a photo turned counterclockwise.
            let angle = abs(crop.angleDegrees) < 0.005 ? 0 : -crop.angleDegrees
            put("CropAngle", String(format: "%.2f", angle))
            // darktable needs the image size to place the crop.
            tiff["ImageWidth"] = .text("\(frame.width)")
            tiff["ImageLength"] = .text("\(frame.height)")
            tiff["Orientation"] = .text("\(frame.orientation)")
        } else {
            put("HasCrop", "False")
            // Turned in this app: other editors show it turned as well.
            if let frame, (s.rotation ?? 0) % 4 != 0 { tiff["Orientation"] = .text("\(frame.orientation)") }
        }
        return (crs, tiff)
    }

    /// Points as Lightroom writes them: "x, y", 0...255. At most 16, which
    /// Lightroom and darktable both take.
    static func curvePoints(_ points: [[Double]]) -> [String] {
        var out = points.filter { $0.count == 2 }.map { p in
            "\(Int((min(max(p[0], 0), 1) * 255).rounded())), \(Int((min(max(p[1], 0), 1) * 255).rounded()))"
        }
        if out.count > 16 { out = (0..<16).map { out[$0 * (out.count - 1) / 15] } }
        return out
    }

    /// This app's grain size (an ISO, 20...6400, 1600 by default) as
    /// Lightroom's 0...100 (25 by default), on a log scale either side.
    static func grainSize(iso: Double) -> Int {
        let v = min(max(iso, 20), 6400)
        let size = v <= 1600 ? 25 * log(v / 20) / log(1600.0 / 20) : 25 + 75 * log(v / 1600) / log(6400.0 / 1600)
        return Int(size.rounded())
    }

    /// The crop as Lightroom stores it: its top-left and bottom-right
    /// corners, 0...1 across the image in the sensor's orientation (before
    /// the EXIF orientation turns it upright), with `CropAngle` turning it.
    /// This app's crop is on the upright photo.
    static func cropBox(_ crop: Crop, frame: Frame) -> (left: Double, top: Double, right: Double, bottom: Double)? {
        let sensor = SIMD2(Double(frame.width), Double(frame.height))
        let turned = frame.orientation == 6 || frame.orientation == 8
        let upright = turned ? SIMD2(sensor.y, sensor.x) : sensor
        let center = SIMD2(crop.x + crop.width / 2, crop.y + crop.height / 2) * upright
        let half = SIMD2(crop.width, crop.height) * upright / 2
        // The crop's own axes on the photo (y down): the photo turns
        // clockwise by the angle, so the crop turns the other way on it.
        let a = -crop.angleDegrees * .pi / 180
        let ax = SIMD2(cos(a), sin(a)), ay = SIMD2(-sin(a), cos(a))
        let corners = [(-1.0, -1.0), (1, -1), (1, 1), (-1, 1)].map { center + ax * half.x * $0.0 + ay * half.y * $0.1 }
        // Upright pixels to sensor pixels.
        func toSensor(_ p: SIMD2<Double>) -> SIMD2<Double> {
            switch frame.orientation {
            case 3: return sensor - p
            case 6: return SIMD2(p.y, sensor.y - p.x)     // shown turned 90° clockwise
            case 8: return SIMD2(sensor.x - p.y, p.x)     // shown turned 90° counterclockwise
            default: return p
            }
        }
        let onSensor = corners.map(toSensor)
        // A quarter turn keeps the angle; the corner that is top-left in the
        // crop's own axes on the sensor image is the first pair.
        let mid = onSensor.reduce(.zero, +) / 4
        func along(_ p: SIMD2<Double>) -> (Double, Double) {
            let d = p - mid
            return ((d * ax).sum(), (d * ay).sum())
        }
        guard let topLeft = onSensor.min(by: { along($0).0 + along($0).1 < along($1).0 + along($1).1 }),
              let bottomRight = onSensor.max(by: { along($0).0 + along($0).1 < along($1).0 + along($1).1 })
        else { return nil }
        return (topLeft.x / sensor.x, topLeft.y / sensor.y, bottomRight.x / sensor.x, bottomRight.y / sensor.y)
    }

    public enum Outcome: Equatable { case written, keptAnotherAppsSettings }

    /// Writes the settings into the photo's XMP sidecar (`DSC_1902.xmp`),
    /// changing only the properties above. A sidecar that already holds
    /// develop settings from another app (Lightroom, Camera Raw) is left as
    /// it is, so those edits are never overwritten; settings this app wrote
    /// carry `crossprocess:CameraRawSettings` and are kept up to date.
    @discardableResult
    public static func write(_ settings: EditSettings, frame: Frame?, for raw: URL) throws -> Outcome {
        let (crs, tiff) = properties(settings, frame: frame)
        var outcome = Outcome.written
        try XMPSidecar.update(for: raw) { editor in
            if editor.value(of: "CameraRawSettings", ns: XMPSidecar.appNS) == nil, ownedBySomeoneElse(editor) {
                outcome = .keptAnotherAppsSettings
                return false
            }
            for (name, value) in crs.sorted(by: { $0.key < $1.key }) { editor.set(name, prefix: "crs", ns: crsNS, to: value) }
            for (name, value) in tiff.sorted(by: { $0.key < $1.key }) { editor.set(name, prefix: "tiff", ns: tiffNS, to: value) }
            editor.set("CameraRawSettings", prefix: "crossprocess", ns: XMPSidecar.appNS, to: .text("True"))
            return true
        }
        return outcome
    }

    /// Any develop setting at all: Lightroom writes many; one is enough.
    static func ownedBySomeoneElse(_ editor: XMPSidecar.Editor) -> Bool {
        owned.contains { editor.value(of: $0, ns: crsNS) != nil }
    }
}

extension Array {
    subscript(safe i: Int) -> Element? { indices.contains(i) ? self[i] : nil }
}
