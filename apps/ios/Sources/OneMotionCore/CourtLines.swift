import Foundation

/// Sparse Hough voting over bright, narrow floor ridges. Return supported segments
/// only, without guessing hidden geometry, court scale or scoring zones.
enum CourtLines {
    private static let directions = (0..<60).map { index in
        let angle = Double(index) * .pi / 60
        return (cos(angle), sin(angle))
    }

    static func find(in frame: CourtFrame, luminance luma: [UInt8], below rimY: Double?) -> [Stripe] {
        let w = frame.width, h = frame.height
        let start = max(6, Int(max(0.45, (rimY ?? 0.3) + 0.12) * Double(h)))
        guard w >= 32, h > start + 6 else { return [] }
        var points: [(Double, Double)] = []
        for y in start..<(h - 5) {
            for x in 5..<(w - 5) {
                let p = y * w + x
                let value = Int(luma[p])
                guard value > 126 else { continue }
                let pixel = frame.pixels[p]
                let r = Int((pixel >> 16) & 255), b = Int(pixel & 255)
                guard abs(r - b) < 55 else { continue }
                let alongX = max(luma[p - 4], luma[p + 4])
                let alongY = max(luma[p - 4 * w], luma[p + 4 * w])
                guard value > Int(min(alongX, alongY)) + 26 else { continue }
                points.append((Double(x), Double(y)))
            }
        }
        guard points.count >= 16 else { return [] }
        let bound = w + h, bins = bound + 1
        var votes = [Int](repeating: 0, count: bins * directions.count)
        for i in stride(from: 0, to: points.count, by: max(points.count / 1800, 1)) {
            let (x, y) = points[i]
            for (d, (a, b)) in directions.enumerated() {
                let rho = Int((y * a - x * b + Double(bound)) / 2)
                votes[d * bins + rho] += 1
            }
        }
        var found: [Stripe] = []
        for _ in 0..<12 {
            guard let peak = votes.indices.max(by: { votes[$0] < votes[$1] }),
                  votes[peak] >= max(14, w / 16), found.count < 7 else { break }
            let d = peak / bins, bin = peak % bins
            let rho = Double(bin * 2 - bound + 1)
            for a in max(0, d - 1)...min(directions.count - 1, d + 1) {
                for b in max(0, bin - 5)...min(bins - 1, bin + 5) { votes[a * bins + b] = 0 }
            }
            let (a, b) = directions[d]
            let positions = points.compactMap { x, y -> Double? in
                abs(y * a - x * b - rho) < 2 ? x * a + y * b : nil
            }.sorted()
            guard let first = positions.first else { continue }
            var from = first, to = first, best = (first, first)
            for t in positions {
                if t - to > 9 { from = t }
                to = t
                if to - from > best.1 - best.0 { best = (from, to) }
            }
            guard best.1 - best.0 >= Double(min(w, h)) * 0.19 else { continue }
            // Require actual bright points along most of the segment. Isolated
            // bright objects can vote for a long line across an empty floor.
            let covered = Set(positions.lazy.filter { $0 >= best.0 && $0 <= best.1 }.map { Int(($0 - best.0) / 3) })
            guard Double(covered.count * 3) >= 0.86 * (best.1 - best.0) else { continue }
            func project(_ t: Double) -> CourtPoint {
                CourtPoint(x: (t * a - rho * b) / Double(w), y: (t * b + rho * a) / Double(h))
            }
            let line = Stripe(start: project(best.0), end: project(best.1))
            found.append(line)
        }
        return found
    }
}
