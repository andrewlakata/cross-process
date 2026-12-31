import Foundation
import RawDecode
import simd
import Testing
@testable import ColorPipeline

/// ColorChecker Classic reference (X-Rite, post-November-2014 formulation), CIELAB D50.
let colorCheckerD50: [(name: String, lab: SIMD3<Double>)] = [
    ("dark skin", SIMD3(37.54, 14.37, 14.92)), ("light skin", SIMD3(64.66, 19.27, 17.5)),
    ("blue sky", SIMD3(49.32, -3.82, -22.54)), ("foliage", SIMD3(43.46, -12.74, 22.72)),
    ("blue flower", SIMD3(54.94, 9.61, -24.79)), ("bluish green", SIMD3(70.48, -32.26, -0.37)),
    ("orange", SIMD3(62.73, 35.83, 56.5)), ("purplish blue", SIMD3(39.43, 10.75, -45.17)),
    ("moderate red", SIMD3(50.57, 48.64, 16.67)), ("purple", SIMD3(30.1, 22.54, -20.87)),
    ("yellow green", SIMD3(71.77, -24.13, 58.19)), ("orange yellow", SIMD3(71.51, 18.24, 67.37)),
    ("blue", SIMD3(28.37, 15.42, -49.8)), ("green", SIMD3(54.38, -39.72, 32.27)),
    ("red", SIMD3(42.43, 51.05, 28.62)), ("yellow", SIMD3(81.8, 2.67, 80.41)),
    ("magenta", SIMD3(50.63, 51.28, -14.12)), ("cyan", SIMD3(49.57, -29.71, -28.32)),
    ("white 9.5", SIMD3(95.19, -1.03, 2.93)), ("neutral 8", SIMD3(81.29, -0.57, 0.44)),
    ("neutral 6.5", SIMD3(66.89, -0.75, -0.06)), ("neutral 5", SIMD3(50.76, -0.13, 0.14)),
    ("neutral 3.5", SIMD3(35.63, -0.46, -1.48)), ("black 2", SIMD3(20.64, 0.07, -0.46)),
]

enum Lab {
    static let d50 = SIMD3(0.96422, 1.0, 0.82521), d65 = SIMD3(0.95047, 1.0, 1.08883)
    static let bradford = simd_double3x3(rows: [
        SIMD3(0.8951, 0.2664, -0.1614), SIMD3(-0.7502, 1.7135, 0.0367), SIMD3(0.0389, -0.0685, 1.0296),
    ])
    static func toXYZ(_ lab: SIMD3<Double>, white: SIMD3<Double>) -> SIMD3<Double> {
        let fy = (lab.x + 16) / 116, fx = fy + lab.y / 500, fz = fy - lab.z / 200
        func inv(_ t: Double) -> Double { t * t * t > 216 / 24389 ? t * t * t : (116 * t - 16) / (24389 / 27) }
        return SIMD3(inv(fx), inv(fy), inv(fz)) * white
    }
    static func fromXYZ(_ xyz: SIMD3<Double>, white: SIMD3<Double>) -> SIMD3<Double> {
        func f(_ t: Double) -> Double { t > 216 / 24389 ? cbrt(t) : (24389 / 27 * t + 16) / 116 }
        let v = xyz / white
        return SIMD3(116 * f(v.y) - 16, 500 * (f(v.x) - f(v.y)), 200 * (f(v.y) - f(v.z)))
    }
    static func d50ToD65(_ lab: SIMD3<Double>) -> SIMD3<Double> {
        let cat = bradford.inverse * simd_double3x3(diagonal: (bradford * d65) / (bradford * d50)) * bradford
        return fromXYZ(cat * toXYZ(lab, white: d50), white: d65)
    }
    static func chromaHue(_ lab: SIMD3<Double>) -> (Double, Double) {
        (hypot(lab.y, lab.z), atan2(lab.z, lab.y) * 180 / .pi)
    }
}

/// Colorimetric check of the camera calibration against a ColorChecker shot:
/// patch averages straight from the raw photosites, white balanced from the
/// grey patches and taken through the camera matrix to XYZ, no demosaic and
/// no display transform. Runs only with CROSS_PROCESS_CHART_RAW set to a raw
/// whose chart sits where `patchCenter` expects (the reference shoot).
@Suite(.disabled(if: ProcessInfo.processInfo.environment["CROSS_PROCESS_CHART_RAW"] == nil))
struct ChartColorimetryTests {
    /// Patch centers as fractions of the frame, for the reference shoot.
    static func patchCenter(_ i: Int, _ j: Int) -> (Double, Double) {
        let k = 8256.0 / 900
        return (((176 + 116.5 * Double(i)) * k + 12) / 8280, ((131 + 114.5 * Double(j)) * k + 8) / 5520)
    }

    @Test func cameraMatrixAgainstTheChart() throws {
        let path = ProcessInfo.processInfo.environment["CROSS_PROCESS_CHART_RAW"]!
        let raw = try RawDecoder.sensorData(Data(contentsOf: URL(fileURLWithPath: path)))
        let matrix = try #require(raw.xyzToCamera)
        let half = 28 * 8256.0 / 900
        let patches = (0..<24).map { n -> SIMD3<Double> in
            let (cx, cy) = Self.patchCenter(n % 6, n / 6)
            return raw.averageCameraRGB(x: cx - half / 8280, y: cy - half / 5520, width: 2 * half / 8280, height: 2 * half / 5520)!
        }
        // White balance on neutral 6.5 (patch 21), then the pipeline's own matrix.
        let setting = try #require(WhiteBalanceSolution.setting(neutralCameraRGB: patches[20], xyzToCamera: matrix))
        let balance = WhiteBalanceSolution(xyzToCamera: matrix, asShotMultipliers: raw.cameraWhiteBalance, setting: setting)
        func xyz(_ cam: SIMD3<Double>) -> SIMD3<Double> {
            ColorMath.rec2020ToXYZ * (balance.cameraToWorking * (cam * balance.multipliers))
        }
        // Expose so neutral 5 matches its reference luminance.
        let truth = colorCheckerD50.map { Lab.d50ToD65($0.lab) }
        let scale = Lab.toXYZ(truth[21], white: Lab.d65).y / xyz(patches[21]).y
        print("chart: \(raw.metadata.make) \(raw.metadata.model), picked \(setting)")
        var total = 0.0, hueErrors: [Double] = []
        for n in 0..<24 {
            let lab = Lab.fromXYZ(xyz(patches[n]) * scale, white: Lab.d65)
            let d = deltaE2000(truth[n], lab)
            total += d
            let (tc, th) = Lab.chromaHue(truth[n]), (c, h) = Lab.chromaHue(lab)
            let dh = (h - th + 540).truncatingRemainder(dividingBy: 360) - 180
            if n < 18 { hueErrors.append(abs(dh)) }
            print(String(format: "  %-14@ ΔE %5.2f  dL %+5.1f  chroma %+4.0f%%  hue %+5.1f°",
                         colorCheckerD50[n].name as NSString, d, lab.x - truth[n].x, n < 18 ? (c / tc - 1) * 100 : 0, n < 18 ? dh : 0))
        }
        print(String(format: "  mean ΔE2000 %.2f, mean |hue error| %.1f°", total / 24, hueErrors.reduce(0, +) / 18))
    }
}

func deltaE2000(_ a: SIMD3<Double>, _ b: SIMD3<Double>) -> Double {
    let (L1, a1, b1, L2, a2, b2) = (a.x, a.y, a.z, b.x, b.y, b.z)
    let C1 = hypot(a1, b1), C2 = hypot(a2, b2), Cm = (C1 + C2) / 2
    let G = 0.5 * (1 - sqrt(pow(Cm, 7) / (pow(Cm, 7) + pow(25, 7))))
    let a1p = (1 + G) * a1, a2p = (1 + G) * a2
    let C1p = hypot(a1p, b1), C2p = hypot(a2p, b2)
    func hp(_ y: Double, _ x: Double) -> Double { let h = atan2(y, x) * 180 / .pi; return h < 0 ? h + 360 : h }
    let h1p = hp(b1, a1p), h2p = hp(b2, a2p)
    let dLp = L2 - L1, dCp = C2p - C1p
    var dhp = h2p - h1p
    if C1p * C2p == 0 { dhp = 0 } else if dhp > 180 { dhp -= 360 } else if dhp < -180 { dhp += 360 }
    let dHp = 2 * sqrt(C1p * C2p) * sin(dhp / 2 * .pi / 180)
    let Lpm = (L1 + L2) / 2, Cpm = (C1p + C2p) / 2
    var hpm = h1p + h2p
    if C1p * C2p != 0 { hpm = abs(h1p - h2p) > 180 ? (h1p + h2p + (h1p + h2p < 360 ? 360 : -360)) / 2 : (h1p + h2p) / 2 }
    let T = 1 - 0.17 * cos((hpm - 30) * .pi / 180) + 0.24 * cos(2 * hpm * .pi / 180)
        + 0.32 * cos((3 * hpm + 6) * .pi / 180) - 0.20 * cos((4 * hpm - 63) * .pi / 180)
    let dTheta = 30 * exp(-pow((hpm - 275) / 25, 2))
    let Rc = 2 * sqrt(pow(Cpm, 7) / (pow(Cpm, 7) + pow(25, 7)))
    let Sl = 1 + 0.015 * pow(Lpm - 50, 2) / sqrt(20 + pow(Lpm - 50, 2))
    let Sc = 1 + 0.045 * Cpm, Sh = 1 + 0.015 * Cpm * T
    let Rt = -sin(2 * dTheta * .pi / 180) * Rc
    return sqrt(pow(dLp / Sl, 2) + pow(dCp / Sc, 2) + pow(dHp / Sh, 2) + Rt * (dCp / Sc) * (dHp / Sh))
}
