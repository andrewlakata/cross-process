import Foundation

/// Local color ratios for highlight recovery.
///
/// For each channel c and each other channel o, the GPU sums log(value_c / mean_o)
/// over unclipped photosites next to clipped ones, per tile. This turns those
/// sums into a smooth field of log ratios: each tile pools its neighbors with a
/// Gaussian weight, and leans on the whole-image ratio in proportion to how few
/// samples it has. A clipped cloud edge is then rebuilt with the color of the
/// cloud around it rather than with an average over every edge in the frame.
struct HighlightRatioField {
    /// Photosites per tile side. A multiple of the GPU's SIMD width (32), so
    /// each SIMD group's row segment falls inside one tile.
    static let tileSize = 64
    /// Gaussian spread of the pooling, in tiles, and how far it reaches.
    static let sigma = 1.5
    static let radius = 3
    /// The whole-image ratio counts as this many samples in every tile: enough
    /// to fill tiles with nothing nearby, too few to bias tiles that have data.
    static let prior = 2.0

    let tilesX: Int
    let tilesY: Int
    /// Per tile, 9 log ratios: index c * 3 + o (diagonal unused, 0).
    var logRatios: [Float]

    static func tiles(width: Int, height: Int) -> (x: Int, y: Int) {
        ((width + tileSize - 1) / tileSize, (height + tileSize - 1) / tileSize)
    }

    /// `sums` and `counts` hold 9 entries per tile.
    init(tilesX: Int, tilesY: Int, sums: [Double], counts: [Double]) {
        self.tilesX = tilesX
        self.tilesY = tilesY
        let tiles = tilesX * tilesY

        // Whole-image ratios, going through the third channel where a pair has no samples.
        var totalSum = [Double](repeating: 0, count: 9), totalCount = [Double](repeating: 0, count: 9)
        for t in 0..<tiles {
            for k in 0..<9 {
                totalSum[k] += sums[t * 9 + k]
                totalCount[k] += counts[t * 9 + k]
            }
        }
        var global = [Double](repeating: 0, count: 9)
        for c in 0..<3 {
            for o in 0..<3 where o != c {
                let k = c * 3 + o, m = 3 - c - o
                if totalCount[k] > 0 {
                    global[k] = totalSum[k] / totalCount[k]
                } else if totalCount[c * 3 + m] > 0, totalCount[m * 3 + o] > 0 {
                    global[k] = totalSum[c * 3 + m] / totalCount[c * 3 + m] + totalSum[m * 3 + o] / totalCount[m * 3 + o]
                }
            }
        }

        let r = Self.radius
        let weights = (-r...r).map { d in exp(-Double(d * d) / (2 * Self.sigma * Self.sigma)) }
        // Separable pooling: rows, then columns.
        func pool(_ input: [Double], horizontal: Bool) -> [Double] {
            var out = [Double](repeating: 0, count: input.count)
            for ty in 0..<tilesY {
                for tx in 0..<tilesX {
                    for k in 0..<9 {
                        var acc = 0.0
                        for d in -r...r {
                            let x = horizontal ? tx + d : tx, y = horizontal ? ty : ty + d
                            guard x >= 0, x < tilesX, y >= 0, y < tilesY else { continue }
                            acc += weights[d + r] * input[(y * tilesX + x) * 9 + k]
                        }
                        out[(ty * tilesX + tx) * 9 + k] = acc
                    }
                }
            }
            return out
        }
        let pooledSum = pool(pool(sums, horizontal: true), horizontal: false)
        let pooledCount = pool(pool(counts, horizontal: true), horizontal: false)

        logRatios = [Float](repeating: 0, count: tiles * 9)
        for t in 0..<tiles {
            for k in 0..<9 where k % 4 != 0 {   // skip the diagonal (0, 4, 8)
                let i = t * 9 + k
                logRatios[i] = Float((pooledSum[i] + Self.prior * global[k]) / (pooledCount[i] + Self.prior))
            }
        }
    }
}
