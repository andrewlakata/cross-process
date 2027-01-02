import Foundation

/// Hot pixels: single photosites stuck bright, most on long exposures and
/// warm sensors. Repaired in the sensor data, before demosaicing would
/// spread each into a coloured cross.
///
/// A photosite is hot when both are so:
/// - it stands well above every one of its nearest same-colour neighbours:
///   by a quarter of the brightest again, by more than they differ among
///   themselves (noise and texture), and by a hundredth of the sensor's range;
/// - the photosites right beside it, of the other colours, don't rise with
///   it. A lens spreads even a star or a glint over more than one
///   photosite; a fault in the sensor stays in its own.
///
/// Each is filled with the median of those same-colour neighbours. Two
/// hot pixels that are each other's neighbours are left alone: from the
/// data they can't be told from detail.
extension RawSensorData {
    enum HotPixel {
        /// How many same-colour neighbours are compared, the nearest ones.
        static let neighbours = 8
        /// Over the brightest neighbour, as a part of its own level.
        static let overLevel: Float = 0.25
        /// Over the brightest neighbour, in spreads (brightest less darkest).
        static let overSpread: Float = 1.5
        /// Over the brightest neighbour, as a part of the sensor's range.
        static let overRange: Float = 0.01
        /// The most the photosites beside it may rise: this part of its own
        /// rise, and `besideNoise` times the noise around them. Looser
        /// catches a few more faults but starts taking small, sharp, purely
        /// red lights, which the green beside them barely sees.
        static let besideRise: Float = 0.02
        static let besideNoise: Float = 1.5
        /// Rows and columns from the edge where offsets may fall outside.
        static let margin = 5
    }

    /// Where to look from one position of the colour filter's tile.
    struct HotPixelNeighbourhood {
        /// The nearest photosites of the same colour.
        var same: [(dx: Int, dy: Int)]
        /// The four photosites beside it, each with some of that one's own
        /// colour farther out, to measure its rise from: straight out first,
        /// the others for where that falls off the sensor.
        var beside: [(near: (dx: Int, dy: Int), far: [(dx: Int, dy: Int)])]
    }

    func hotPixelNeighbourhoods() -> [HotPixelNeighbourhood] {
        let n = patternSize
        func color(_ x: Int, _ y: Int) -> Channel { cfa[((y % n + n) % n) * n + (x % n + n) % n] }
        let window = (-4...4).flatMap { dy in (-4...4).map { dx in (dx: dx, dy: dy) } }
        return (0..<n * n).map { p in
            let x = p % n, y = p / n
            // By distance, then in reading order.
            func distance(_ o: (dx: Int, dy: Int)) -> (Int, Int, Int) { (o.dx * o.dx + o.dy * o.dy, o.dy, o.dx) }
            let same = window.filter {
                max(abs($0.dx), abs($0.dy)) <= 3 && $0 != (0, 0) && color(x + $0.dx, y + $0.dy) == color(x, y)
            }.sorted { distance($0) < distance($1) }.prefix(HotPixel.neighbours)
            let beside = [(dx: 1, dy: 0), (dx: -1, dy: 0), (dx: 0, dy: 1), (dx: 0, dy: -1)].map { near in
                // How far to the side of straight out, then how far out.
                func aside(_ o: (dx: Int, dy: Int)) -> (Int, Int, Int) {
                    let side = o.dx * near.dy + o.dy * near.dx
                    return (abs(side), o.dx * near.dx + o.dy * near.dy, side)
                }
                let far = window.filter {
                    $0.dx * near.dx + $0.dy * near.dy >= 2
                        && color(x + $0.dx, y + $0.dy) == color(x + near.dx, y + near.dy)
                }.sorted { aside($0) < aside($1) }
                return (near: near, far: Array(far.prefix(6)))
            }
            return HotPixelNeighbourhood(same: Array(same), beside: beside)
        }
    }

    /// Fills hot pixels from their same-colour neighbours, and returns how
    /// many there were. Every photosite is judged on the data as shot, so
    /// one repair never leads to another.
    @discardableResult
    public mutating func repairHotPixels() -> Int {
        let hoods = hotPixelNeighbourhoods()
        let repairs = photosites.withUnsafeBufferPointer { sites in
            HotPixelScan(sites: sites, width: width, height: height, tile: patternSize, hoods: hoods,
                         blacks: blackLevels, white: whiteLevel).run()
        }
        for repair in repairs { photosites[repair.index] = repair.value }
        return repairs.count
    }
}

/// One pass over the sensor data, in bands of rows across the cores.
private struct HotPixelScan: @unchecked Sendable {
    typealias Limits = RawSensorData.HotPixel
    struct Repair { var index: Int; var value: UInt16 }

    let sites: UnsafeBufferPointer<UInt16>
    let width: Int, height: Int
    let tile: Int
    let hoods: [RawSensorData.HotPixelNeighbourhood]
    let blacks: [Float]
    let white: Float

    private final class Found: @unchecked Sendable {
        private let lock = NSLock()
        private(set) var repairs: [Repair] = []
        func add(_ more: [Repair]) { lock.withLock { repairs += more } }
    }

    func run() -> [Repair] {
        let found = Found(), rows = 64
        DispatchQueue.concurrentPerform(iterations: (height + rows - 1) / rows) { band in
            var repairs: [Repair] = []
            for y in band * rows..<min(height, (band + 1) * rows) { scan(row: y, into: &repairs) }
            if !repairs.isEmpty { found.add(repairs) }
        }
        return found.repairs
    }

    /// The least a hot pixel stands over its brightest neighbour.
    func floor(_ position: Int) -> Float { Limits.overRange * max(1, white - blacks[position]) }

    func scan(row y: Int, into repairs: inout [Repair]) {
        let edge = Limits.margin
        for column in 0..<tile {
            let position = (y % tile) * tile + column
            let gap = Int32(floor(position)), least = Int32(max(0, blacks[position])) + gap
            func check(_ x: Int) {
                if let value = repaired(x: x, y: y, position: position) {
                    repairs.append(Repair(index: y * width + x, value: value))
                }
            }
            var x = column
            // Away from the edges, two quick looks settle nearly every photosite.
            if y >= edge, y < height - edge, hoods[position].same.count >= 2 {
                while x < min(edge, width) { check(x); x += tile }
                let first = hoods[position].same[0], second = hoods[position].same[1]
                let a = first.dy * width + first.dx, b = second.dy * width + second.dx
                let row = sites.baseAddress! + y * width
                while x < width - edge {
                    let value = Int32(row[x])
                    if value > least, value - Int32(row[x + a]) > gap, value - Int32(row[x + b]) > gap { check(x) }
                    x += tile
                }
            }
            while x < width { check(x); x += tile }
        }
    }

    /// What to fill the photosite with, if it's hot. Neighbours past the
    /// sensor's edge are passed over.
    func repaired(x: Int, y: Int, position: Int) -> UInt16? {
        func site(_ o: (dx: Int, dy: Int)) -> UInt16? {
            let sx = x + o.dx, sy = y + o.dy
            return sx >= 0 && sx < width && sy >= 0 && sy < height ? sites[sy * width + sx] : nil
        }
        let value = Float(sites[y * width + x])
        var low = UInt16.max, high = UInt16.min, count = 0
        for offset in hoods[position].same {
            guard let v = site(offset) else { continue }
            low = min(low, v); high = max(high, v)
            count += 1
        }
        let over = value - Float(high)
        // Fewer than three, in a corner, are too few to judge by.
        guard count >= 3, over > floor(position),
              over > Limits.overLevel * (Float(high) - blacks[position]),
              over > Limits.overSpread * Float(high - low) else { return nil }

        var rise: Float = 0, noise: Float = 0, most: Float = 0, pairs: Float = 0
        // The noise is measured farther out, where the light of a star or a
        // lamp here doesn't reach, less the largest: an edge or a line
        // passing on one side isn't noise.
        for (near, far) in hoods[position].beside {
            guard let a = site(near) else { continue }
            var outer = far.lazy.compactMap(site).makeIterator()
            guard let b = outer.next() else { continue }
            rise += Float(a) - Float(b)
            if let c = outer.next() {
                noise += abs(Float(b) - Float(c))
                most = max(most, abs(Float(b) - Float(c)))
            }
            pairs += 1
        }
        guard pairs >= 2, rise < Limits.besideRise * over * pairs + Limits.besideNoise * (noise - most) else { return nil }

        let sorted = hoods[position].same.compactMap(site).sorted()
        let middle = sorted.count / 2
        return sorted.count % 2 == 1 ? sorted[middle]
            : UInt16((UInt32(sorted[middle - 1]) + UInt32(sorted[middle]) + 1) / 2)
    }
}
