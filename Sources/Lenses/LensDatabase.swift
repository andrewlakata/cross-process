import Foundation

/// Lensfun's database of lens calibrations (see Data/LENSFUN-LICENSE.txt),
/// read once, on first use, from lensfun.json: Tools/make_lensfun.py makes
/// it from Lensfun's XML.
public final class LensDatabase: @unchecked Sendable {
    struct Camera: Decodable { let maker: [String]; let model: [String]; let mount: String; let crop: Double }
    struct Lens: Decodable {
        let maker: [String]; let model: [String]; let mounts: [String]
        let crop: Double; let aspect: Double
        /// [focal, model (0 ptlens a b c, 1 poly3 k1, 2 poly5 k1 k2), p1, p2, p3]
        let distortion: [[Double]]
        /// [focal, vr, cr, br, vb, cb, bb]
        let tca: [[Double]]
        /// [focal, aperture, k1, k2, k3]
        let vignetting: [[Double]]
    }
    struct File: Decodable { let mounts: [String: [String]]; let cameras: [Camera]; let lenses: [Lens] }

    let mounts: [String: [String]]
    let cameras: [Camera]
    let lenses: [Lens]

    init(_ file: File) {
        mounts = file.mounts
        cameras = file.cameras
        lenses = file.lenses
    }

    /// nil when the file can't be found or read (then nothing comes from Lensfun).
    public static let shared: LensDatabase? = {
        guard let url = fileURL, let data = try? Data(contentsOf: url),
              let file = try? JSONDecoder().decode(File.self, from: data) else { return nil }
        return LensDatabase(file)
    }()

    /// In the app bundle's Resources (Tools/build_app.sh puts it there);
    /// beside this source file when run from the package (tests, the
    /// render tool); CROSSPROCESS_LENSFUN=<file> for another.
    static var fileURL: URL? {
        if let path = ProcessInfo.processInfo.environment["CROSSPROCESS_LENSFUN"], !path.isEmpty {
            return URL(fileURLWithPath: path)
        }
        if let url = Bundle.main.url(forResource: "lensfun", withExtension: "json") { return url }
        let here = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .appendingPathComponent("Data/lensfun.json")
        return FileManager.default.fileExists(atPath: here.path) ? here : nil
    }

    // MARK: Matching

    /// The camera's mount and crop factor, if Lensfun knows the camera.
    func camera(make: String, model: String) -> Camera? {
        let m = Self.squash(model), mk = Self.squash(make)
        return cameras.first { c in
            c.model.contains { s in let q = Self.squash(s); return q == m || q == mk + m || q == Self.squash(make + " " + model) }
                && c.maker.contains { Self.squash($0).hasPrefix(mk) || mk.hasPrefix(Self.squash($0)) }
        }
    }

    /// The lens the camera names, on that camera's mount (or one adapted
    /// to it), by its focal length and aperture first, then its name's
    /// words. nil when none is close enough.
    func lens(named name: String, cameraMake: String, camera: Camera?) -> Lens? {
        let wanted = Self.Name(name)
        guard wanted.focal != nil else { return nil }
        var allowed: Set<String>?
        if let mount = camera?.mount, !mount.isEmpty {
            allowed = Set([mount] + (mounts[mount] ?? []))
        }
        let make = Self.squash(cameraMake)
        var best: (score: Double, lens: Lens)?
        for lens in lenses {
            if let allowed, !lens.mounts.contains(where: allowed.contains) { continue }
            for model in lens.model {
                let candidate = Self.Name(model)
                guard candidate.focal == wanted.focal, candidate.aperture == wanted.aperture else { continue }
                let shared = Double(wanted.words.intersection(candidate.words).count)
                let all = Double(wanted.words.union(candidate.words).count)
                var score = all == 0 ? 1 : shared / all
                // The camera's maker's own lenses before others' of the same focal length and aperture.
                if lens.maker.contains(where: { Self.squash($0).hasPrefix(make) }) { score += 0.05 }
                if best == nil || score > best!.score { best = (score, lens) }
            }
        }
        guard let best, best.score >= 0.3 else { return nil }
        return best.lens
    }

    static func squash(_ s: String) -> String {
        s.lowercased().replacingOccurrences(of: "corporation", with: "").filter { $0.isLetter || $0.isNumber }
    }

    /// A lens name taken apart: its focal length ("24-70"), its widest
    /// aperture ("2.8"), and its other words.
    struct Name {
        var focal: String?
        var aperture: String?
        var words: Set<String> = []

        init(_ raw: String) {
            var text = raw.lowercased()
            for (a, b) in [("ƒ", "f"), ("f/ ", "f/"), (" mm", "mm"), ("–", "-")] { text = text.replacingOccurrences(of: a, with: b) }
            let tokens = text.split { !($0.isLetter || $0.isNumber || $0 == "." || $0 == "/" || $0 == "-") }.map(String.init)
            for t in tokens {
                if focal == nil, let r = t.range(of: #"^\d+(\.\d+)?(-\d+(\.\d+)?)?mm$"#, options: .regularExpression) {
                    focal = String(t[r].dropLast(2)); continue
                }
                if aperture == nil, let r = t.range(of: #"^(f/|1:)\d+(\.\d+)?(-\d+(\.\d+)?)?"#, options: .regularExpression) {
                    let value = t[r].replacingOccurrences(of: "f/", with: "").replacingOccurrences(of: "1:", with: "")
                    aperture = value.split(separator: "-").first.map(String.init)
                    let rest = t[r.upperBound...]
                    if !rest.isEmpty { words.insert(String(rest)) }     // the G of f/1.8G
                    continue
                }
                // Words every maker's lenses share say nothing.
                if ["lens", "nikon", "nikkor", "zoom", "di", "if", "ed", "s"].contains(t) { continue }
                words.insert(t)
            }
        }
    }
}

extension LensDatabase.Lens {
    /// Distortion at `focal`, as Lensfun's ratio polynomial [d, c, b, a, 0]
    /// in its own units (half the calibration frame's shorter side):
    /// source radius over output radius. Between calibrated focal lengths
    /// the coefficients are blended; outside them, the nearest is used.
    func distortion(at focal: Double) -> [Double]? {
        func poly(_ e: [Double]) -> [Double] {
            switch Int(e[1]) {
            case 0: return [1 - e[2] - e[3] - e[4], e[4], e[3], e[2], 0]       // ptlens
            case 1: return [1 - e[2], 0, e[2], 0, 0]                          // poly3
            default: return [1, 0, e[2], 0, e[3]]                             // poly5
            }
        }
        return blend(distortion, at: focal, values: poly)
    }

    /// Red's and blue's (v, c, b) at `focal`, in Lensfun's units.
    func tca(at focal: Double) -> (SIMD3<Double>, SIMD3<Double>)? {
        guard let v = blend(tca, at: focal, values: { Array($0[1...6]) }) else { return nil }
        return (SIMD3(v[0], v[1], v[2]), SIMD3(v[3], v[4], v[5]))
    }

    /// (k1, k2, k3) at `focal` and `aperture`, in Lensfun's units (half the
    /// calibration frame's diagonal): blended across aperture at the two
    /// nearest calibrated focal lengths, then across those.
    func vignetting(at focal: Double, aperture: Double) -> SIMD3<Double>? {
        let focals = Array(Set(vignetting.map { $0[0] })).sorted()
        guard !focals.isEmpty else { return nil }
        func at(_ f: Double) -> [Double]? {
            let rows = vignetting.filter { $0[0] == f }.map { [log2($0[1]), $0[2], $0[3], $0[4]] }
            return Self.interpolate(rows.map { ($0[0], Array($0[1...])) }, at: log2(max(aperture, 0.7)))
        }
        let rows = focals.compactMap { f in at(f).map { (f, $0) } }
        guard let v = Self.interpolate(rows, at: focal) else { return nil }
        return SIMD3(v[0], v[1], v[2])
    }

    private func blend(_ entries: [[Double]], at focal: Double, values: ([Double]) -> [Double]) -> [Double]? {
        guard !entries.isEmpty else { return nil }
        let rows = entries.map { ($0[0], values($0)) }
        return Self.interpolate(rows, at: focal)
    }

    /// Linear between the two nearest keys; the nearest beyond the ends.
    static func interpolate(_ rows: [(Double, [Double])], at x: Double) -> [Double]? {
        let sorted = rows.sorted { $0.0 < $1.0 }
        guard let first = sorted.first, let last = sorted.last else { return nil }
        if x <= first.0 { return first.1 }
        if x >= last.0 { return last.1 }
        for (a, b) in zip(sorted, sorted.dropFirst()) where x >= a.0 && x <= b.0 {
            let t = b.0 == a.0 ? 0 : (x - a.0) / (b.0 - a.0)
            return zip(a.1, b.1).map { $0 + ($1 - $0) * t }
        }
        return last.1
    }
}
