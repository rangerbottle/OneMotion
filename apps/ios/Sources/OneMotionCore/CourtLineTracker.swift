import Foundation

/// Associate independently ranked Hough peaks in image space. Only the court
/// markings use this filter. The ball and rim keep their original clocks.
struct CourtLineTracker {
    private struct Track {
        var displayed: Stripe
        var target: Stripe
        var lastSeen: Double
        var hits = 1
    }

    private var tracks: [Track] = []
    private var lastFrame: Double?
    private var lastScan = -1.0
    private var anchor: CourtPoint?

    mutating func update(at time: Double, width: Int, height: Int, rim: Basket?,
                         detect: () -> [Stripe]) -> [Stripe] {
        let delta = time - (lastFrame ?? time)
        let moved = anchor.flatMap { old in rim.map { hypot($0.center.x - old.x, $0.center.y - old.y) > 0.045 } }
        if delta < 0 || delta > 0.85 || moved == true {
            self = CourtLineTracker()
        }
        lastFrame = time
        if time - lastScan >= 0.19 {
            let candidates = detect()
            lastScan = time
            anchor = rim?.center
            associate(candidates, at: time, width: Double(width), height: Double(height))
        }
        let gain = 1 - exp(-min(0.1, max(0, delta)) / 0.11)
        var visible: [Stripe] = []
        for i in tracks.indices where tracks[i].hits >= 2 {
            let track = tracks[i]
            let age = time - track.lastSeen
            var result = track.displayed.blend(toward: track.target, fraction: gain)
            let opacity = max(0, min(1, (0.76 - age) / 0.38))
            result.opacity = min(opacity, track.displayed.opacity + max(delta, 0) * 6)
            tracks[i].displayed = result
            if result.opacity > 0 { visible.append(result) }
        }
        return visible
    }

    private mutating func associate(_ candidates: [Stripe], at time: Double, width: Double, height: Double) {
        tracks.removeAll { time - $0.lastSeen > ($0.hits < 2 ? 0.35 : 0.76) }
        var available = candidates
        // Confirmed tracks have priority over one-frame proposals.
        for i in tracks.indices.sorted(by: { tracks[$0].hits > tracks[$1].hits }) {
            let track = tracks[i]
            let matches = available.enumerated().compactMap { index, line -> (Int, Double, Stripe)? in
                guard let (cost, oriented) = track.target.match(line, width: width, height: height) else { return nil }
                return (index, cost, oriented)
            }
            guard let (index, cost, line) = matches.min(by: { $0.1 < $1.1 }) else { continue }
            available.remove(at: index)
            // A deadband absorbs pixel quantization. Larger changes get a faster response.
            if cost > 0.85 {
                tracks[i].target = track.target.blend(toward: line, fraction: cost > 5 ? 0.65 : 0.30)
            }
            tracks[i].hits += 1
            tracks[i].lastSeen = time
        }
        for var line in available where tracks.count < 12 {
            guard !tracks.contains(where: { $0.target.match(line, width: width, height: height) != nil }) else { continue }
            line.opacity = 0
            tracks.append(Track(displayed: line, target: line, lastSeen: time))
        }
    }
}

private extension Stripe {
    func blend(toward other: Stripe, fraction: Double) -> Stripe {
        func mix(_ p: CourtPoint, _ q: CourtPoint) -> CourtPoint {
            CourtPoint(x: p.x + (q.x - p.x) * fraction, y: p.y + (q.y - p.y) * fraction)
        }
        return Stripe(start: mix(start, other.start), end: mix(end, other.end))
    }

    /// Compare perpendicular displacement and projected overlap, allowing
    /// endpoint reversals and partial occlusion by the player.
    func match(_ other: Stripe, width: Double, height: Double) -> (Double, Stripe)? {
        func offset(_ p: CourtPoint) -> SIMD2<Double> {
            .init((p.x - start.x) * width, (p.y - start.y) * height)
        }
        let axis = offset(end)
        let length = hypot(axis.x, axis.y)
        guard length > 1 else { return nil }
        let unit = axis / length
        func along(_ p: CourtPoint) -> Double { (offset(p) * unit).sum() }
        func across(_ p: CourtPoint) -> Double { (offset(p) * SIMD2(-unit.y, unit.x)).sum() }
        let line = along(other.start) <= along(other.end) ? other : Stripe(start: other.end, end: other.start)
        let a = along(line.start), b = along(line.end)
        let x = across(line.start), y = across(line.end)
        let overlap = min(length, b) - max(0, a)
        let normal = abs(x + y) * 0.5
        guard overlap > 0.52 * min(length, b - a), b - a > 1,
              abs(x - y) < 0.135 * (b - a), normal < max(4, min(width, height) * 0.018) else { return nil }
        let extent = abs(a) + abs(b - length)
        guard extent < length * 0.72 else { return nil }
        return (normal + 0.35 * abs(x - y) + 0.10 * extent, line)
    }
}
