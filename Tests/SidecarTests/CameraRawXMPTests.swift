import Foundation
import Testing
@testable import Sidecar

@Suite struct CameraRawXMPTests {
    func text(_ v: CameraRawXMP.Value??) -> String? {
        if case .text(let t)?? = v { return t }
        return nil
    }

    @Test func mapsTheSlidersToLightroomsNames() {
        var s = EditSettings()
        s.exposureEV = 0.5
        s.contrast = 20
        s.highlights = -40.4
        s.vibrance = 30
        s.saturation = -10
        s.blackAndWhite = true
        s.whiteBalance = .custom(temperatureKelvin: 5200.4, tint: 7)
        s.whiteBalancePreset = "Daylight"
        s.colorMixer = ColorMixerSettings(hue: [10, 0, 0, 0, 0, -20, 0, 0], saturation: Array(repeating: 0, count: 8),
                                          luminance: [0, 0, 0, 0, 0, -30, 0, 0])
        let crs = CameraRawXMP.properties(s, frame: nil).crs
        #expect(text(crs["Exposure2012"]) == "+0.50")
        #expect(text(crs["Contrast2012"]) == "+20")
        #expect(text(crs["Highlights2012"]) == "-40")
        #expect(text(crs["Shadows2012"]) == "0")
        #expect(text(crs["Vibrance"]) == "+30")
        #expect(text(crs["Saturation"]) == "-10")
        #expect(text(crs["ConvertToGrayscale"]) == "True")
        #expect(text(crs["WhiteBalance"]) == "Daylight")
        #expect(text(crs["Temperature"]) == "5200")
        #expect(text(crs["Tint"]) == "+7")
        #expect(text(crs["HueAdjustmentRed"]) == "+10")
        #expect(text(crs["HueAdjustmentBlue"]) == "-20")
        #expect(text(crs["GrayMixerBlue"]) == "-30")
        #expect(text(crs["HasCrop"]) == "False")
        #expect(crs["CameraProfile"]! == nil)
        if case .list(let points)?? = crs["ToneCurvePV2012"] { #expect(points == ["0, 0", "255, 255"]) } else { Issue.record("no curve") }
    }

    @Test func splitToningUsesLightroomsNumbers() {
        var s = EditSettings()
        s.splitToning = SplitToningSettings(highlightHue: 45.4, highlightSaturation: 30, shadowHue: 220,
                                            shadowSaturation: 15, balance: -25)
        let crs = CameraRawXMP.properties(s, frame: nil).crs
        #expect(text(crs["SplitToningHighlightHue"]) == "45")
        #expect(text(crs["SplitToningHighlightSaturation"]) == "30")
        #expect(text(crs["SplitToningShadowHue"]) == "220")
        #expect(text(crs["SplitToningShadowSaturation"]) == "15")
        #expect(text(crs["SplitToningBalance"]) == "-25")
        // None: zeros, so another app's earlier toning is cleared.
        #expect(text(CameraRawXMP.properties(EditSettings(), frame: nil).crs["SplitToningShadowSaturation"]) == "0")
    }

    @Test func splitToningIsSavedAndMerged() throws {
        var s = EditSettings()
        s.splitToning = SplitToningSettings(highlightHue: 40, highlightSaturation: 20, shadowHue: 200,
                                            shadowSaturation: 10, balance: 5)
        let back = try JSONDecoder().decode(EditSettings.self, from: JSONEncoder().encode(s))
        #expect(back == s)
        #expect(EditSettings().merging(s).splitToning == s.splitToning)
        #expect(s.merging(EditSettings()).splitToning == s.splitToning)
    }

    @Test func namesLightroomsOwnProfilesOnly() {
        var s = EditSettings()
        s.look = LookReference(name: "Camera Standard", path: "/Library/x/Nikon Z 9 Camera Standard.dcp")
        #expect(text(CameraRawXMP.properties(s, frame: nil).crs["CameraProfile"]) == "Camera Standard")
        s.look = LookReference(name: "Warm 400", path: "/Users/x/Looks/Warm 400")
        #expect(CameraRawXMP.properties(s, frame: nil).crs["CameraProfile"]! == nil)
    }

    @Test func curvePointsAreBytesAndAtMostSixteen() {
        #expect(CameraRawXMP.curvePoints([[0, 0], [0.25, 0.3], [1, 1]]) == ["0, 0", "64, 77", "255, 255"])
        let many = (0...40).map { [Double($0) / 40, Double($0) / 40] }
        let out = CameraRawXMP.curvePoints(many)
        #expect(out.count == 16 && out.first == "0, 0" && out.last == "255, 255")
    }

    @Test func grainSizeKeepsTheDefaultAtLightroomsDefault() {
        #expect(CameraRawXMP.grainSize(iso: 1600) == 25)
        #expect(CameraRawXMP.grainSize(iso: 20) == 0)
        #expect(CameraRawXMP.grainSize(iso: 6400) == 100)
    }

    // MARK: Crop, read back the way darktable's Lightroom import does

    /// darktable's lightroom.c, from the crop corners to its upright crop
    /// (left, top, right, bottom in the turned frame, 0...1).
    func darktableImport(_ box: (left: Double, top: Double, right: Double, bottom: Double), angle: Double,
                         frame: CameraRawXMP.Frame) -> (Double, Double, Double, Double) {
        let w = Double(frame.width), h = Double(frame.height)
        var cx = (box.left - 0.5) * w, cw = (box.right - 0.5) * w
        var cy = (box.top - 0.5) * h, ch = (box.bottom - 0.5) * h
        let r = angle * .pi / 180
        func rot(_ x: inout Double, _ y: inout Double) {
            let (a, b) = (x, y)
            x = a * cos(r) + b * sin(r)
            y = -a * sin(r) + b * cos(r)
        }
        rot(&cx, &cy)
        rot(&cw, &ch)
        let newW = w * cos(abs(r)) + h * sin(abs(r)), newH = w * sin(abs(r)) + h * cos(abs(r))
        cx = cx / newW + 0.5; cw = cw / newW + 0.5; cy = cy / newH + 0.5; ch = ch / newH + 0.5
        // EXIF orientation to darktable's flip bits: 3 = FLIP_X|FLIP_Y, 6 = FLIP_Y|SWAP, 8 = FLIP_X|SWAP.
        let flipX = frame.orientation == 3 || frame.orientation == 8
        let flipY = frame.orientation == 3 || frame.orientation == 6
        let swapXY = frame.orientation == 6 || frame.orientation == 8
        if flipX { (cx, cw) = (1 - cw, 1 - cx) }
        if flipY { (cy, ch) = (1 - ch, 1 - cy) }
        if swapXY { (cx, cy, cw, ch) = (cy, cx, ch, cw) }
        return (cx, cy, cw, ch)
    }

    @Test(arguments: [1, 3, 6, 8], [0.0, 7.5, -12])
    func cropRoundTripsThroughDarktable(orientation: Int, angle: Double) throws {
        let frame = CameraRawXMP.Frame(width: 6000, height: 4000, orientation: orientation)
        let crop = Crop(x: 0.15, y: 0.2, width: 0.5, height: 0.45, angleDegrees: angle)
        let box = try #require(CameraRawXMP.cropBox(crop, frame: frame))
        let (l, t, r, b) = darktableImport(box, angle: -angle, frame: frame)
        #expect(l < r && t < b)

        let turned = orientation == 6 || orientation == 8
        let upright = turned ? SIMD2(4000.0, 6000) : SIMD2(6000.0, 4000)
        let a = angle * .pi / 180
        let framed = SIMD2(upright.x * cos(abs(a)) + upright.y * sin(abs(a)),
                           upright.x * sin(abs(a)) + upright.y * cos(abs(a)))
        // The same size in pixels…
        #expect(abs((r - l) * framed.x - crop.width * upright.x) < 0.5)
        #expect(abs((b - t) * framed.y - crop.height * upright.y) < 0.5)
        // …at the same place: turn darktable's center back onto the photo.
        let c = SIMD2((l + r) / 2 - 0.5, (t + b) / 2 - 0.5) * framed
        // darktable turned it by CropAngle (-angle); undo that.
        let back = SIMD2(c.x * cos(a) + c.y * sin(a), -c.x * sin(a) + c.y * cos(a))
        let expected = (SIMD2(crop.x + crop.width / 2, crop.y + crop.height / 2) - 0.5) * upright
        #expect(abs(back.x - expected.x) < 0.5 && abs(back.y - expected.y) < 0.5)
    }

    // MARK: The file

    func folder() throws -> URL {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("crs-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    @Test func writesBesideTheRatingAndKeepsItUpToDate() throws {
        let dir = try folder()
        defer { try? FileManager.default.removeItem(at: dir) }
        let raw = dir.appendingPathComponent("DSC_0001.NEF")
        try XMPSidecar.write(PhotoRating(stars: 3), for: raw)

        var s = EditSettings()
        s.exposureEV = 1
        s.crop = Crop(x: 0.1, y: 0.1, width: 0.8, height: 0.8)
        s.toneCurve = ToneCurveSettings(master: [[0, 0.1], [1, 1]])
        let frame = CameraRawXMP.Frame(width: 6000, height: 4000, orientation: 1)
        #expect(try CameraRawXMP.write(s, frame: frame, for: raw) == .written)
        #expect(XMPSidecar.readRating(for: raw).stars == 3)

        var xml = try String(contentsOf: XMPSidecar.url(for: raw), encoding: .utf8)
        // Foundation quotes new attributes with ' and keeps " where it was.
        xml = xml.replacingOccurrences(of: "'", with: "\"")
        #expect(xml.contains("crs:Exposure2012=\"+1.00\""))
        #expect(xml.contains("crs:HasCrop=\"True\""))
        #expect(xml.contains("crs:CropAngle=\"0.00\""))
        #expect(xml.contains("tiff:ImageWidth=\"6000\""))

        // darktable reaches the first point as child, next, child, next,
        // counting the whitespace between elements (libxml keeps it).
        #expect(xml.contains("<crs:ToneCurvePV2012>\n    <rdf:Seq>\n     <rdf:li>0, 26</rdf:li>"))

        // Edited again: crop gone, curve straight, rating still there.
        s.crop = nil
        s.toneCurve = nil
        try CameraRawXMP.write(s, frame: nil, for: raw)
        xml = try String(contentsOf: XMPSidecar.url(for: raw), encoding: .utf8).replacingOccurrences(of: "'", with: "\"")
        #expect(xml.contains("crs:HasCrop=\"False\""))
        #expect(!xml.contains("ImageWidth") && !xml.contains("CropLeft"))
        #expect(xml.components(separatedBy: "ToneCurvePV2012>").count == 3)   // one list, opened and closed
        #expect(xml.contains("<rdf:li>0, 0</rdf:li>"))
        #expect(XMPSidecar.readRating(for: raw).stars == 3)
    }

    @Test func neverOverwritesLightroomsOwnEdits() throws {
        let dir = try folder()
        defer { try? FileManager.default.removeItem(at: dir) }
        let raw = dir.appendingPathComponent("DSC_0002.NEF")
        let lightroom = """
            <x:xmpmeta xmlns:x="adobe:ns:meta/">
             <rdf:RDF xmlns:rdf="http://www.w3.org/1999/02/22-rdf-syntax-ns#">
              <rdf:Description rdf:about="" xmlns:crs="http://ns.adobe.com/camera-raw-settings/1.0/"
                crs:Version="15.0" crs:Exposure2012="+0.70"/>
             </rdf:RDF>
            </x:xmpmeta>
            """
        let target = dir.appendingPathComponent("DSC_0002.xmp")
        try lightroom.write(to: target, atomically: true, encoding: .utf8)
        var s = EditSettings()
        s.exposureEV = -1
        #expect(try CameraRawXMP.write(s, frame: nil, for: raw) == .keptAnotherAppsSettings)
        #expect(try String(contentsOf: target, encoding: .utf8) == lightroom)
    }
}

@Suite struct SharpeningXMPTests {
    func text(_ v: CameraRawXMP.Value??) -> String? {
        if case .text(let t)?? = v { return t }
        return nil
    }

    @Test func sharpeningUsesLightroomsNumbers() {
        var s = EditSettings()
        s.sharpening = SharpeningSettings(amount: 40.4, radius: 1.2)
        let crs = CameraRawXMP.properties(s, frame: nil).crs
        #expect(text(crs["Sharpness"]) == "40")
        #expect(text(crs["SharpenRadius"]) == "+1.2")
        // None written as none, so Lightroom doesn't add its own.
        let plain = CameraRawXMP.properties(EditSettings(), frame: nil).crs
        #expect(text(plain["Sharpness"]) == "0")
        #expect(text(plain["SharpenRadius"]) == "+1.0")
    }

    @Test func noiseReductionUsesLightroomsNumbers() {
        var s = EditSettings()
        s.noiseReduction = NoiseReductionSettings(luminance: 30, color: 45.6)
        let crs = CameraRawXMP.properties(s, frame: nil).crs
        #expect(text(crs["LuminanceSmoothing"]) == "30")
        #expect(text(crs["ColorNoiseReduction"]) == "46")
        // Not set is the standard, colour 25, as Lightroom starts a raw.
        let plain = CameraRawXMP.properties(EditSettings(), frame: nil).crs
        #expect(text(plain["LuminanceSmoothing"]) == "0")
        #expect(text(plain["ColorNoiseReduction"]) == "25")
        // Turned off is written as off.
        s.noiseReduction = NoiseReductionSettings(luminance: 0, color: 0)
        let off = CameraRawXMP.properties(s, frame: nil).crs
        #expect(text(off["LuminanceSmoothing"]) == "0")
        #expect(text(off["ColorNoiseReduction"]) == "0")
    }

    @Test func lensCorrectionsUseLightroomsSwitches() {
        var s = EditSettings()
        s.lensCorrection = LensCorrectionSettings(profile: false, vignette: true, vignetteAmount: 60)
        let crs = CameraRawXMP.properties(s, frame: nil).crs
        #expect(text(crs["LensProfileEnable"]) == "1")
        #expect(text(crs["LensProfileDistortionScale"]) == "0")
        #expect(text(crs["LensProfileVignettingScale"]) == "60")
        #expect(text(crs["AutoLateralCA"]) == "0")
        let plain = CameraRawXMP.properties(EditSettings(), frame: nil).crs
        #expect(text(plain["LensProfileEnable"]) == "0")
        var merged = EditSettings()
        merged.lensCorrection = LensCorrectionSettings(profile: true, vignette: false, vignetteAmount: 100)
        #expect(EditSettings().merging(merged).lensCorrection?.profile == true)
    }

    @Test func sharpeningIsMerged() {
        var s = EditSettings()
        s.sharpening = SharpeningSettings(amount: 60, radius: 0.8)
        #expect(EditSettings().merging(s).sharpening == s.sharpening)
        #expect(s.merging(EditSettings()).sharpening == s.sharpening)
    }

    @Test func aRotationTurnsTheOrientationOtherEditorsShow() {
        let frame = CameraRawXMP.Frame(width: 6000, height: 4000, orientation: 1)
        var s = EditSettings()
        #expect(CameraRawXMP.properties(s, frame: frame).tiff["Orientation"]! == nil)
        s.rotation = 1
        #expect(text(CameraRawXMP.properties(s, frame: frame).tiff["Orientation"]) == "6")
        s.rotation = 3
        #expect(text(CameraRawXMP.properties(s, frame: frame).tiff["Orientation"]) == "8")
        // Shot upright (6) and turned back left: level again.
        let upright = CameraRawXMP.Frame(width: 6000, height: 4000, orientation: 6)
        #expect(text(CameraRawXMP.properties(s, frame: upright).tiff["Orientation"]) == "1")
    }

    @Test func aCropOnATurnedPhotoLandsOnTheSensor() {
        // Turned right, the top half of the photo is the sensor's left half.
        var s = EditSettings()
        s.rotation = 1
        s.crop = Crop(x: 0, y: 0, width: 1, height: 0.5)
        let (crs, tiff) = CameraRawXMP.properties(s, frame: CameraRawXMP.Frame(width: 6000, height: 4000, orientation: 1))
        #expect(text(tiff["Orientation"]) == "6")
        #expect(abs(Double(text(crs["CropLeft"]) ?? "") ?? 9 - 0) < 1e-6)
        #expect(abs((Double(text(crs["CropRight"]) ?? "") ?? 9) - 0.5) < 1e-6)
        #expect(abs((Double(text(crs["CropTop"]) ?? "") ?? 9) - 0) < 1e-6)
        #expect(abs((Double(text(crs["CropBottom"]) ?? "") ?? 9) - 1) < 1e-6)
    }
}
