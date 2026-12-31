import Foundation
import Testing
@testable import Lenses

@Suite struct NikonLensDataTests {
    /// A NEFInfo block as a Z f writes it (version 1.03), its distortion
    /// record holding the 28 mm f/2.8's coefficients at f/6.3.
    static func block(c1: Double, c2: Double, c3: Double) -> [UInt8] {
        func le32(_ v: Int) -> [UInt8] { (0..<4).map { UInt8(truncatingIfNeeded: v >> (8 * $0)) } }
        func le16(_ v: Int) -> [UInt8] { [UInt8(v & 0xff), UInt8(v >> 8)] }
        func rational(_ x: Double) -> [UInt8] { le32(Int((x * 1048576).rounded())) + le32(1048576) }
        var dist = Array("0100".utf8) + le32(0x103) + le32(0x1599a) + le32(0) + [4, 0, 0, 0]
        dist += rational(c1) + rational(c2) + rational(c3) + le32(0) + le32(1) + le32(0) + le32(1)
        dist += [UInt8](repeating: 0, count: 84 - dist.count)
        // Little TIFF: header, one IFD with record 0x0005 (undefined, 84 bytes) at offset 26.
        var tiff = Array("II*\0".utf8) + le32(8) + le16(1)
        tiff += le16(0x0005) + le16(7) + le32(84) + le32(26) + le32(0)
        tiff += dist
        return Array("Nikon\0".utf8) + [1, 3, 0, 0] + tiff
    }

    @Test func readsTheDistortionRecord() throws {
        let data = try #require(NikonLensData.parseBlock(Self.block(c1: 0.0088606, c2: 0.0174551, c3: -0.0634069)))
        #expect(abs(data.distortion.c1 - 0.0088606) < 1e-6)
        #expect(abs(data.distortion.c3 + 0.0634069) < 1e-6)
        #expect(abs(data.ratio(1) - (1 - 0.0634069 + 0.0174551 + 0.0088606)) < 1e-6)
    }

    @Test func otherBlocksAreNotRead() {
        #expect(NikonLensData.parseBlock(Array("Canon\0".utf8) + [UInt8](repeating: 0, count: 40)) == nil)
        #expect(NikonLensData.parse(Data([0, 1, 2, 3])) == nil)
    }
}

@Suite struct LensDatabaseTests {
    let db = try! #require(LensDatabase.shared)

    @Test func namesComeApart() {
        let n = LensDatabase.Name("NIKKOR Z 24-120mm f/4 S")
        #expect(n.focal == "24-120" && n.aperture == "4")
        let g = LensDatabase.Name(" 50mm f/1.8G")
        #expect(g.focal == "50" && g.aperture == "1.8" && g.words.contains("g"))
    }

    @Test func findsZAndAdaptedFLenses() throws {
        let zf = db.camera(make: "Nikon", model: "Z f")
        #expect(zf?.mount == "Nikon Z")
        #expect(db.lens(named: "NIKKOR Z 28mm f/2.8", cameraMake: "Nikon", camera: zf)?.model.first == "Nikkor Z 28mm f/2.8")
        // An F lens on a Z body (through the FTZ adapter), named as LibRaw names it.
        let g = try #require(db.lens(named: " 50mm f/1.8G", cameraMake: "Nikon", camera: zf))
        #expect(g.model.contains { $0.contains("50mm f/1.8G") })
        #expect(db.lens(named: "NIKKOR Z 28mm f/2.8", cameraMake: "Nikon", camera: db.camera(make: "Canon", model: "EOS R5")) == nil)
    }

    /// Lensfun's 28 mm, in its own units (half the shorter side), against
    /// the Z f's own coefficients for the same lens (half the diagonal),
    /// which match the camera's JPEG: the same curve, so the units are right.
    @Test func lensfunAndTheCameraAgreeOnTheZ28() throws {
        let profile = try #require(LensProfile.find(url: nil, make: "Nikon", model: "Z f", lens: "NIKKOR Z 28mm f/2.8",
                                                    focal: 28, aperture: 6.3, width: 6064, height: 4040, database: db))
        #expect(profile.distortionSource == .lensfun)
        let d = try #require(profile.distortion)
        let camera = NikonLensData(distortion: (0.0088606, 0.0174551, -0.0634069), vignetting: [])
        for r in stride(from: 0.1, through: 1.0, by: 0.1) {
            let lensfun = (d[0] + r * (d[1] + r * (d[2] + r * (d[3] + r * d[4])))) / d[0]
            #expect(abs(lensfun - camera.ratio(r)) < 0.005, "r \(r)")
        }
    }

    @Test func vignettingBlendsAcrossAperture() throws {
        let lens = try #require(db.lens(named: "NIKKOR Z 28mm f/2.8", cameraMake: "Nikon", camera: nil))
        let f4 = try #require(lens.vignetting(at: 28, aperture: 4)), f56 = try #require(lens.vignetting(at: 28, aperture: 5.6))
        let between = try #require(lens.vignetting(at: 28, aperture: 4.8))
        #expect(between.x < max(f4.x, f56.x) && between.x > min(f4.x, f56.x))
        #expect(f4.x == -0.9504)
    }
}

@Suite struct LensCorrectionTests {
    @Test func theFillZoomKeepsEveryEdgeInsideTheRaw() throws {
        let profile = try #require(LensProfile.find(url: nil, make: "Nikon", model: "Z f", lens: "NIKKOR Z 26mm f/2.8",
                                                    focal: 26, aperture: 8, width: 6064, height: 4040))
        let c = try #require(profile.correction(LensCorrectionOptions(profile: true)))
        let aspect = 6064.0 / 4040, hd = (aspect * aspect + 1).squareRoot()
        var worst = 0.0
        for i in 0...100 {
            let t = Double(i) / 100
            for (x, y) in [(t * aspect, 1.0), (aspect, t)] {
                let r = (x * x + y * y).squareRoot() / hd
                worst = max(worst, c.ratio(r))
            }
        }
        #expect(worst <= 1.0001 && worst > 0.999)
        #expect(c.vignetteAmount == 0)
    }

    @Test func offOptionsGiveNoCorrection() throws {
        let profile = try #require(LensProfile.find(url: nil, make: "Nikon", model: "Z f", lens: "NIKKOR Z 26mm f/2.8",
                                                    focal: 26, aperture: 8, width: 6064, height: 4040))
        #expect(profile.correction(LensCorrectionOptions()) == nil)
        let v = try #require(profile.correction(LensCorrectionOptions(vignette: true, vignetteAmount: 50)))
        #expect(!v.correctsGeometry && v.vignetteAmount == 0.5 && v.falloff(1) < 0.9)
    }
}

@Suite struct VignetteDefaultTests {
    /// Full correction tends to look too strong: new photos start at half.
    @Test func vignettingStartsAtHalf() {
        #expect(LensCorrectionOptions().vignetteAmount == 50)
        #expect(LensCorrectionOptions(vignette: true).vignetteAmount == LensCorrectionOptions.defaultVignetteAmount)
    }
}
