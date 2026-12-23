import Foundation

/// Summary operations touch the shot index only. A selection always points
/// back to the unfiltered log so adjacent contacts bound the replay window.
struct DrillReview {
    struct Block: Identifiable {
        let id: Int
        let start, end: Double
        let totals: ShotTotals
    }
    struct Pattern: Identifiable {
        let id: ShotCoach.Focus
        let count, assessed: Int
        let example: UUID
    }
    let blocks: [Block]
    let compared, assessed: Int
    let patterns: [Pattern]
    let interval: Double
    let misses: MissSpread?

    struct MissSpread {
        let left, center, right: [UUID]
        var count: Int { left.count + center.count + right.count }
        var bothSides: Bool { left.count >= 2 && right.count >= 2 }
    }

    /// Image direction at approach only. A rebound, a manual time marker
    /// or a shifted camera cannot establish a shooting-hand error.
    private static func approach(_ shot: Attempt) -> Double? {
        guard let rim = shot.basket, let aspect = shot.aspect, rim.width > 0, aspect > 0 else { return nil }
        let points = shot.path.filter {
            let gap = (rim.center.y - $0.center.y) / (rim.width * aspect)
            return $0.seconds <= shot.seconds && shot.seconds - $0.seconds <= 0.22 && (0.05...2.2).contains(gap)
        }.suffix(3)
        guard points.count == 3, let last = points.last, shot.seconds - last.seconds < 0.09,
              zip(points, points.dropFirst()).allSatisfy({ a,b in
                  (0.008...0.10).contains(b.seconds-a.seconds) && b.center.y > a.center.y
              }) else { return nil }
        let x = points.map { ($0.center.x-rim.center.x) / rim.width }.sorted()
        guard x[2]-x[0] < 0.42, abs(x[1]) <= 1.6 else { return nil }
        return x[1]
    }

    init(_ workout: Workout) {
        let duration = max(0, workout.duration)
        let interval = max(600, ceil(duration / 7200) * 600)
        self.interval = interval
        let count = max(1, min(12, Int(ceil(duration / interval))))
        var sections = [[Attempt]](repeating: [], count: count)
        var measured = [ShotCoach.Focus: Int]()
        var flagged = [ShotCoach.Focus: [UUID]]()
        var total = 0, usable = 0
        var left = [UUID](), center = [UUID](), right = [UUID]()
        var reference: Basket?
        var stable = true
        for shot in workout.attempts {
            sections[Self.index(shot, interval: interval, count: count)].append(shot)
            if shot.outcome == .missed, let rim = shot.basket, let offset = Self.approach(shot) {
                if let ref = reference {
                    if abs(rim.width-ref.width) > 0.22*ref.width ||
                        hypot(rim.center.x-ref.center.x, rim.center.y-ref.center.y) > 0.35*ref.width {
                        stable = false
                    }
                } else { reference = rim }
                if offset < -0.32 { left.append(shot.id) }
                else if offset > 0.32 { right.append(shot.id) }
                else { center.append(shot.id) }
            }
            guard let summary = shot.coaching else { continue }
            total += 1
            if !summary.assessed.isEmpty { usable += 1 }
            for focus in summary.assessed {
                measured[focus, default: 0] += 1
                if summary.flagged.contains(focus) { flagged[focus, default: []].append(shot.id) }
            }
        }
        compared = total
        assessed = usable
        let spread = MissSpread(left: left, center: center, right: right)
        misses = stable && spread.count >= 4 ? spread : nil
        patterns = ShotCoach.Focus.allCases.compactMap { key -> Pattern? in
            guard let examples = flagged[key], let first = examples.first, let n = measured[key] else { return nil }
            return .init(id: key, count: examples.count, assessed: n, example: first)
        }.sorted { $0.count > $1.count }
        blocks = sections.enumerated().map { i, shots in
            .init(id: i, start: Double(i) * interval, end: min(duration, Double(i+1)*interval), totals: ShotTotals(shots))
        }
    }

    private static func index(_ shot: Attempt, interval: Double, count: Int) -> Int {
        Int(max(0, min(Double(count-1), floor(shot.seconds / interval))))
    }

    func block(for shot: Attempt) -> Int { Self.index(shot, interval: interval, count: blocks.count) }
}
