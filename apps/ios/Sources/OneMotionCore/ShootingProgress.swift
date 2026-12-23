import Foundation

/// A tempo training aid, separate from shot outcomes and benchmark scoring.
struct ReleaseGauge: Sendable {
    enum Band: String, CaseIterable, Sendable {
        case tooFast = "Too fast"
        case littleFast = "Little fast"
        case perfect = "Perfect release"
        case littleSlow = "Little slow"
        case tooSlow = "Too slow"
    }

    static let valid = 130...600
    static let green = 50, yellow = 100
    let elapsed: Int
    let target: Int
    var delta: Int { elapsed - target }
    var band: Band {
        if abs(delta) <= Self.green { return .perfect }
        if abs(delta) <= Self.yellow { return delta < 0 ? .littleFast : .littleSlow }
        return delta < 0 ? .tooFast : .tooSlow
    }

    init?(_ elapsed: Int?, target: Int) {
        guard let elapsed, Self.valid.contains(elapsed), Self.valid.contains(target) else { return nil }
        self.elapsed = elapsed
        self.target = target
    }

    static func median(_ ms: [Int]) -> Int? {
        let values = ms.filter { valid.contains($0) }.sorted()
        guard !values.isEmpty else { return nil }
        return (values[(values.count-1)/2] + values[values.count/2] + 1)/2
    }

    struct Target: Sendable, Equatable {
        let milliseconds, count: Int
    }

    /// Freeze the target at drill start. A reanalysis or change to the
    /// selected shot can never shift the reference for that same session.
    static func baseline(history: [Workout], before start: Date, drillID: String?) -> Target? {
        var samples: [Int] = []
        var seen = Set<UUID>()
        for w in history.sorted(by: { $0.date > $1.date })
            where w.date < start && (drillID == nil || w.drillID == drillID) && seen.insert(w.id).inserted {
            for shot in w.attempts.reversed() where shot.outcome == .made {
                if let ms = shot.coaching?.liftToReleaseMS, valid.contains(ms) { samples.append(ms) }
                if samples.count == 30 { break }
            }
            if samples.count == 30 { break }
        }
        guard samples.count >= 5, let ms = median(samples) else { return nil }
        return Target(milliseconds: ms, count: samples.count)
    }
}

struct ShootingDay: Identifiable, Sendable {
    let id: Date
    private(set) var drills = 0, made = 0, missed = 0, review = 0, longest = 0
    private(set) var duration = 0.0
    private(set) var fieldGoals = [Int: Int]()
    private(set) var fieldAttempts = [Int: Int]()
    private(set) var unplaced = 0
    private(set) var sessions = [Workout]()
    private var paceUnits = 0
    private var missingDuration = false
    private var timings = [Int]()
    var measured: Int { timings.count }
    var medianMS: Int? { ReleaseGauge.median(timings) }
    var resolved: Int { made + missed }
    var attempts: Int { resolved + review }
    var accuracy: Double? { resolved == 0 ? nil : 100 * Double(made) / Double(resolved) }
    func distribution(target: Int) -> ReleaseDistribution {
        ReleaseDistribution(sessions.flatMap(\.attempts), target: target)
    }
    var pace50: Double? { pace.map { $0 / 2 } }
    var pace: Double? {
        guard !missingDuration, duration.isFinite, duration > 0, paceUnits > 0 else { return nil }
        return duration / Double(paceUnits) * 100
    }

    /// Aggregate counts across sessions, never join streaks across videos.
    static func group(_ workouts: [Workout], calendar: Calendar = .current,
                      drillID: String? = nil, points: Int? = nil) -> [Self] {
        var days = [Date: Self]()
        var seen = Set<UUID>()
        for workout in workouts where seen.insert(workout.id).inserted {
            guard !workout.attempts.isEmpty, drillID == nil || workout.drillID == drillID else { continue }
            let key = calendar.startOfDay(for: workout.date)
            var day = days.removeValue(forKey: key) ?? Self(id: key)
            let slice = ReviewSlice(workout, points: points)
            let workout = slice.workout
            day.sessions.append(workout)
            day.paceUnits += slice.units
            let totals = workout.totals
            day.drills += 1
            day.made += totals.makes
            day.missed += totals.misses
            day.review += totals.review
            day.longest = max(day.longest, totals.longest)
            for shot in workout.attempts {
                guard let value = shot.range(on:workout.calibration) else { day.unplaced += 1; continue }
                guard shot.outcome != .review else { continue }
                day.fieldAttempts[value,default:0] += 1
                if shot.outcome == .made { day.fieldGoals[value,default:0] += 1 }
            }
            day.duration += slice.elapsed
            if points == nil && slice.elapsed <= 0 { day.missingDuration = true }
            day.timings += workout.attempts.compactMap { $0.coaching?.liftToReleaseMS }.filter { ReleaseGauge.valid.contains($0) }
            days[key] = day
        }
        return days.values.sorted { $0.id < $1.id }
    }
}
