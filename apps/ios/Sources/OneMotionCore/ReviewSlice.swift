import Foundation

/// A view of the log. Video boundaries always use the *source* index, even if
/// intervening attempts disappear from a filter, trend, or highlight reel.
struct ReviewSlice: Sendable {
    let workout: Workout
    let indices: [Int]
    let points: Int?
    let elapsed: Double
    let units: Int
    var pace50: Double? { units > 0 && elapsed > 0 ? elapsed / Double(units) * 50 : nil }
    var pace100: Double? { pace50.map { $0 * 2 } }

    init(_ source: Workout, points: Int?) {
        self.points = points
        var copy = source
        let attempts = source.attempts
        let ids = attempts.indices.filter { i in
            points == nil || (attempts[i].range(on: source.calibration) ?? 0) == points
        }
        indices = ids
        if points == nil {
            elapsed = source.duration.isFinite && source.duration > 0 ? source.duration : 0
            units = attempts.count
        } else {
            copy.attempts = ids.map { attempts[$0] }
            var duration = 0.0, n = 0
            for (i,j) in zip(ids, ids.dropFirst()) where j == i + 1 {
                let a = attempts[i].seconds, b = attempts[j].seconds
                guard a.isFinite, b.isFinite, a >= 0, b > a,
                      !source.duration.isFinite || b <= source.duration else { continue }
                duration += b - a
                n += 1
            }
            elapsed = duration
            units = n
        }
        workout = copy
    }

    func number(_ index: Int) -> Int { indices[index] + 1 }
}

/// One reference target for both sides of a date comparison.
struct ReleaseDistribution: Sendable {
    let target: Int
    private(set) var counts = [Int](repeating: 0, count: 5)
    private(set) var ids = [[UUID]](repeating: [], count: 5)
    let median: Int?
    var measured: Int { counts.reduce(0,+) }
    var fast: Int { counts[0] + counts[1] }
    var slow: Int { counts[3] + counts[4] }
    var perfect: Int { counts[2] }

    init(_ shots: [Attempt], target: Int) {
        self.target = target
        var times = [Int]()
        for shot in shots {
            guard let gauge = ReleaseGauge(shot.coaching?.liftToReleaseMS, target: target),
                  let i = ReleaseGauge.Band.allCases.firstIndex(of: gauge.band) else { continue }
            ids[i].append(shot.id)
            counts[i] += 1
            times.append(gauge.elapsed)
        }
        median = ReleaseGauge.median(times)
    }
}

/// Uses the same minimum sample sizes and priorities as the Web daily review.
/// Suggestions are practice experiments, not causal conclusions from timing.
struct ReviewFocus: Sendable {
    let finding: String
    let drill: String
    let shots: [UUID]

    init(_ sessions: [Workout], points: Int?, target: Int, translate: (String) -> String = { $0 }) {
        let all = sessions.flatMap(\.attempts)
        let pairs = sessions.flatMap { w in w.attempts.map { ($0, $0.range(on: w.calibration) ?? 0) } }
        var zone = points
        var selected = points == nil ? all : pairs.filter { $0.1 == points }.map(\.0)
        if points == nil {
            var misses = -1
            for value in [2,3] {
                let group = pairs.filter { $0.1 == value }.map(\.0)
                let stats = ShotTotals(group)
                if stats.misses + stats.makes >= 10 && stats.misses > misses {
                    selected = group
                    zone = value
                    misses = stats.misses
                }
            }
        }
        let label = translate(zone == 2 ? "2PT" : zone == 3 ? "3PT" : zone == 0 ? "Unplaced" : "All shots")
        let totals = ShotTotals(selected)
        let n = totals.makes + totals.misses
        let gauge = ReleaseDistribution(selected, target: target)
        let timed = gauge.measured
        let window = selected.count >= 40 ? 20 : 10
        let first = ShotTotals(Array(selected.prefix(window)))
        let last = ShotTotals(Array(selected.suffix(window)))
        var examples = selected.filter { $0.outcome == .missed }.map(\.id)
        if selected.isEmpty {
            finding = "No shots in this range"
            drill = "Check unplaced shots or choose another range."
        } else if n == 0 {
            finding = String(format: translate("%@ · %d unresolved"), label, totals.review)
            drill = "Confirm the calls before comparing accuracy."
            examples = selected.map(\.id)
        } else if n < 10 {
            finding = String(format: translate("%@ · %d confirmed"), label, n)
            drill = "Log 10 more attempts from the same spot before comparing."
        } else if timed >= 20 && gauge.fast * 4 >= timed && gauge.slow * 4 >= timed {
            finding = String(format: translate("%@ · %d fast and %d slow out of %d"), label, gauge.fast, gauge.slow, timed)
            drill = "Shoot two sets of 10 from one spot. Use a steady catch and lift in set two. Compare on-time releases and makes."
            examples = [0,1,3,4].flatMap { gauge.ids[$0] }
        } else if timed >= 20 && max(gauge.fast, gauge.slow) * 2 > timed {
            let slow = gauge.slow > gauge.fast
            finding = String(format: translate("%@ · %d/%d %@"), label, max(gauge.fast, gauge.slow), timed, translate(slow ? "slow" : "fast"))
            drill = slow ? "Shoot 10 as usual, then 10 with one continuous catch and lift. Compare makes." :
                "Shoot 10 as usual, then 10 with settled feet on the catch. Compare makes."
            examples = (slow ? [3,4] : [0,1]).flatMap { gauge.ids[$0] }
        } else if selected.count >= 2 * window && sessions.count == 1 &&
                    first.review + last.review == 0 && abs(first.makes - last.makes) >= 2 {
            finding = String(format: translate("%@ · Opened %d/%d, finished %d/%d"), label, first.makes, window, last.makes, window)
            drill = first.makes < last.makes ?
                String(format: translate("Rehearse your finishing footwork five times. Aim for two more makes in the first %d."), window) :
                "Shoot sets of 10 with equal rest. Try to match the first set in your last."
            examples = (first.makes < last.makes ? selected.suffix(window) : selected.prefix(window)).map(\.id)
        } else if timed >= 10 {
            finding = String(format: translate("%@ · %d/%d on time"), label, gauge.perfect, timed)
            drill = "Compare 10 stationary catches with 10 on the move. Track timing and makes."
        } else {
            finding = String(format: translate("%@ · %d/%d made, %d timed"), label, totals.makes, n, timed)
            drill = "Shoot two sets of 10 from one spot. Keep both wrists in view from lift to release."
        }
        shots = examples
    }
}
