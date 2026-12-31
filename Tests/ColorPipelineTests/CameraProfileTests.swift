import Foundation
import RawDecode
import simd
import Testing
@testable import ColorPipeline

/// Builds DNG camera profiles (.dcp, little-endian "IIRC") from scratch, so
/// tests never need anyone's real profiles.
enum SyntheticProfile {
    enum Value {
        case text(String)
        case short(UInt16)
        case longs([UInt32])
        case rationals([Double])
        case floats([Float])
    }

    static func data(_ tags: [(UInt16, Value)]) -> Data {
        var head = Data("IIRC".utf8)
        func le<T: FixedWidthInteger>(_ v: T) -> Data { withUnsafeBytes(of: v.littleEndian) { Data($0) } }
        let sorted = tags.sorted { $0.0 < $1.0 }
        head += le(UInt32(8))
        var entries = le(UInt16(sorted.count)), payload = Data()
        let payloadStart = 8 + 2 + 12 * sorted.count + 4
        for (tag, value) in sorted {
            var bytes = Data(), type: UInt16 = 0, count = 0
            switch value {
            case .text(let s): bytes = Data(s.utf8) + Data([0]); type = 2; count = bytes.count
            case .short(let v): bytes = le(v); type = 3; count = 1
            case .longs(let v): for x in v { bytes += le(x) }; type = 4; count = v.count
            case .rationals(let v):
                for x in v { bytes += le(Int32((x * 10000).rounded())) + le(Int32(10000)) }
                type = 10; count = v.count
            case .floats(let v): for x in v { bytes += le(x.bitPattern) }; type = 11; count = v.count
            }
            entries += le(tag) + le(type) + le(UInt32(count))
            if bytes.count <= 4 {
                entries += bytes + Data(repeating: 0, count: 4 - bytes.count)
            } else {
                entries += le(UInt32(payloadStart + payload.count))
                payload += bytes
                if payload.count % 2 == 1 { payload += Data([0]) }
            }
        }
        return head + entries + le(UInt32(0)) + payload
    }

    static let proPhotoToXYZ: [Double] = {
        let m = Look.proPhotoToXYZD50
        return (0..<3).flatMap { r in (0..<3).map { c in m[c][r] } }
    }()

    /// A look table that turns hues by 10° and scales saturation by 1.2,
    /// and an S-ish tone curve; forward matrices make camera RGB ProPhoto.
    static func profileData(name: String = "Camera Standard") -> Data {
        let h = 6, s = 3, v = 2
        var look: [Float] = []
        for _ in 0..<(h * s * v) { look += [10, 1.2, 1] }
        let curve: [Float] = [0, 0, 0.05, 0.03, 0.18, 0.2, 0.5, 0.6, 1, 1]
        return data([
            (50708, .text("Test Camera")), (50936, .text(name)),
            (50778, .short(17)), (50779, .short(21)),
            (50964, .rationals(proPhotoToXYZ)), (50965, .rationals(proPhotoToXYZ)),
            (50981, .longs([UInt32(h), UInt32(s), UInt32(v)])), (50982, .floats(look)), (51108, .longs([1])),
            (50940, .floats(curve)), (51109, .rationals([-0.2])),
        ])
    }
}

@Suite struct CameraProfileTests {
    let pipeline: ColorPipeline

    init() throws { pipeline = try ColorPipeline() }

    @Test func readsAProfile() throws {
        let p = try CameraProfile(data: SyntheticProfile.profileData())
        #expect(p.name == "Camera Standard")
        #expect(p.cameraModel == "Test Camera")
        #expect(p.calibrationKelvin == SIMD2(2856, 6504))
        #expect(p.forwardMatrices.count == 2)
        let m = try #require(p.cameraToProPhoto(kelvin: 5000))
        #expect(simd_length(m * SIMD3(0.2, 0.5, 0.8) - SIMD3(0.2, 0.5, 0.8)) < 1e-3, "camera RGB is ProPhoto")
        let t = try #require(p.lookTable)
        #expect(t.hueDivisions == 6 && t.satDivisions == 3 && t.valDivisions == 2)
        #expect(t.srgbValues)
        #expect(t.entries[0] == SIMD3(10, 1.2, 1))
        #expect(p.toneCurve?.count == 5)
        #expect(abs(p.tone(0.18) - 0.2) < 1e-6)
        #expect(abs(p.baselineExposureOffset + 0.2) < 1e-6)
        #expect(!p.isMonochrome)
    }

    @Test func rejectsOtherFiles() {
        #expect(throws: CameraProfile.ReadError.self) { try CameraProfile(data: Data("not a profile".utf8)) }
    }

    @Test func lightWeightFollowsInverseTemperature() throws {
        let p = try CameraProfile(data: SyntheticProfile.profileData())
        #expect(p.firstLightWeight(kelvin: 2856) == 1)
        #expect(p.firstLightWeight(kelvin: 6504) == 0)
        #expect(p.firstLightWeight(kelvin: 10000) == 0)
        let mid = p.firstLightWeight(kelvin: 4000)
        #expect(mid > 0.3 && mid < 0.6)
    }

    @Test func rgbToneKeepsHue() {
        let c = SIMD3(0.5, 0.3, 0.1)
        let out = CameraProfile.rgbTone(c, { sqrt($0) })
        #expect(abs(out.x - sqrt(0.5)) < 1e-12 && abs(out.z - sqrt(0.1)) < 1e-12)
        // The middle channel keeps its place between the others.
        #expect(abs((out.y - out.z) / (out.x - out.z) - 0.5) < 1e-12)
    }

    func flatField(_ c: SIMD3<Float>) -> RawSensorData {
        let black: Float = 512, white: Float = 16383, w = 16, h = 16
        var sites = [UInt16](repeating: 0, count: w * h)
        for y in 0..<h { for x in 0..<w {
            let v = (y & 1, x & 1) == (0, 0) ? c.x : ((y & 1, x & 1) == (1, 1) ? c.z : c.y)
            sites[y * w + x] = UInt16((black + v * (white - black)).rounded())
        }}
        return RawSensorData(width: w, height: h, photosites: sites, cfa: [.red, .green, .green, .blue],
                             blackLevels: [black, black, black, black], whiteLevel: white,
                             cameraWhiteBalance: [1, 1, 1], xyzToCamera: nil, metadata: RawMetadata())
    }

    func centre(_ image: RenderedImage) -> SIMD3<Float> {
        let i = ((image.height / 2) * image.width + image.width / 2) * 3
        return SIMD3(Float(image.pixels[i]), Float(image.pixels[i + 1]), Float(image.pixels[i + 2])) / 65535
    }

    /// The GPU path against the CPU reference, on flat fields of colour.
    @Test func gpuMatchesTheReference() throws {
        let profile = try CameraProfile(data: SyntheticProfile.profileData())
        let look = Look(profile: profile, url: URL(fileURLWithPath: "/test/Camera Standard.dcp"))
        for exposure: Float in [0, -0.7] {
            var settings = DevelopSettings(exposureEV: exposure, look: look)
            settings.lookAmount = 0   // a profile ignores amount
            for c: SIMD3<Float> in [SIMD3(0.30, 0.12, 0.05), SIMD3(0.05, 0.10, 0.30), SIMD3(0.10, 0.22, 0.06),
                                    SIMD3(0.18, 0.18, 0.18), SIMD3(0.6, 0.5, 0.1)] {
                let got = centre(try pipeline.render(flatField(c), settings: settings))
                let gain = exp2(Double(exposure) + ColorPipeline.profileBaselineEV + profile.baselineExposureOffset)
                let want = profile.render(proPhoto: SIMD3<Double>(c), kelvin: 5500, exposureGain: gain)
                let enc = SIMD3<Float>(TransferFunction.encodeSRGB(Float(want.x)), TransferFunction.encodeSRGB(Float(want.y)),
                                       TransferFunction.encodeSRGB(Float(want.z)))
                #expect(simd_reduce_max(abs(got - enc)) < 4e-3, "\(c) at \(exposure): GPU \(got) vs CPU \(enc)")
            }
        }
    }

    /// Different from the app's own rendering: the profile replaces it.
    @Test func profileReplacesTheBaseRendering() throws {
        let look = Look(profile: try CameraProfile(data: SyntheticProfile.profileData()),
                        url: URL(fileURLWithPath: "/test/Camera Standard.dcp"))
        let field = flatField(SIMD3(0.30, 0.12, 0.05))
        let plain = centre(try pipeline.render(field))
        let profiled = centre(try pipeline.render(field, settings: DevelopSettings(look: look)))
        #expect(simd_reduce_max(abs(plain - profiled)) > 0.02)
    }

    @Test func monochromeProfileIsBlackAndWhite() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appendingPathComponent("Test Camera Camera Monochrome.dcp")
        try SyntheticProfile.profileData(name: "Camera Monochrome").write(to: url)
        let look = try Look.load(folder: URL(fileURLWithPath: url.path, isDirectory: true))
        #expect(look.cameraProfile != nil)
        #expect(look.monochrome)
        #expect(look.folder?.path == url.path)
        #expect(look.name == "Camera Monochrome")
        let grey = centre(try pipeline.render(flatField(SIMD3(0.30, 0.12, 0.05)), settings: DevelopSettings(look: look)))
        #expect(grey.max() - grey.min() < 2e-3)
    }

    @Test func counterpartOnAnotherCamera() {
        func entries(_ names: [String]) -> [CameraProfileLibrary.Entry] {
            names.map { CameraProfileLibrary.Entry(name: $0, url: URL(fileURLWithPath: "/p/\($0).dcp")) }
        }
        let d600 = entries(["Camera Standard v2", "Camera Neutral v2", "Camera Vivid v2", "Camera Portrait v2"])
        let zf = entries(["Camera Standard", "Camera Flexible Color", "Camera Monochrome", "Camera Monochrome (Red Filter)"])
        func name(_ n: String, _ e: [CameraProfileLibrary.Entry]) -> String? { CameraProfileLibrary.counterpart(of: n, in: e)?.name }
        #expect(name("Camera Standard", d600) == "Camera Standard v2", "v2 counts as the same")
        #expect(name("Camera Vivid v2", d600) == "Camera Vivid v2")
        #expect(name("Camera Standard v2", zf) == "Camera Standard")
        #expect(name("Camera Monochrome (Red Filter)", zf) == "Camera Monochrome (Red Filter)")
        #expect(name("Camera Monochrome (Green Filter)", zf) == "Camera Monochrome", "nearest monochrome")
        #expect(name("Camera Flexible Color", d600) == "Camera Standard v2", "else Standard")
        #expect(name("Camera Standard", []) == nil)
    }

    @Test func libraryListsACameraInLightroomsOrder() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let fm = FileManager.default
        func add(_ camera: String, _ names: [String]) throws {
            let folder = root.appendingPathComponent(camera)
            try fm.createDirectory(at: folder, withIntermediateDirectories: true)
            for n in names { try Data().write(to: folder.appendingPathComponent("\(camera) \(n).dcp")) }
        }
        try add("Nikon Z f", ["Camera Vivid", "Camera Monochrome (Red Filter)", "Camera Standard", "Camera Monochrome",
                              "Camera Standard HDR", "Camera Flat"])
        try add("Nikon D600", ["Camera Standard", "Camera Standard v2", "Camera Neutral"])
        try add("Nikon Z 9", ["Camera Standard"])
        let library = CameraProfileLibrary(roots: [root])
        #expect(library.profiles(make: "Nikon", model: "Z f").map(\.name)
                == ["Camera Standard", "Camera Vivid", "Camera Flat", "Camera Monochrome", "Camera Monochrome (Red Filter)"])
        // Make and model either way round, any case and spacing; v2 replaces the original.
        #expect(library.profiles(make: "NIKON CORPORATION", model: "NIKON  D600").map(\.name)
                == ["Camera Standard v2", "Camera Neutral"])
        #expect(library.profiles(make: "NIKON", model: "Z 9").map(\.name) == ["Camera Standard"])
        #expect(library.profiles(make: "Canon", model: "EOS R5").isEmpty)
    }
}
