import Foundation

/// Explicit allowlist. Never encode a Workout wholesale for the network.
struct SyncRecord: Codable, Equatable, Sendable, Identifiable {
    struct Shot: Codable, Equatable, Sendable, Identifiable {
        let id: UUID
        let seconds: Double
        var outcome: Outcome
        var manual: Bool
        var points, mark: Int?
        var spot: CourtPoint?
        var ms: Int?
        var assessed, flagged: [ShotCoach.Focus]

        init(_ shot: Attempt, calibration: CourtCalibration?) {
            id = shot.id
            seconds = shot.seconds
            outcome = shot.outcome
            manual = shot.manual
            var automatic = shot
            automatic.rangeOverride = nil
            automatic.location = nil
            points = automatic.range(on: calibration)
            mark = shot.rangeOverride
            spot = mark == nil ? shot.location : nil
            ms = shot.coaching?.liftToReleaseMS.flatMap { (130...600).contains($0) ? $0 : nil }
            assessed = shot.coaching?.assessed ?? []
            flagged = shot.coaching?.flagged ?? []
        }

        func applying(to prior: Attempt?) -> Attempt {
            var item = prior ?? Attempt(id: id, seconds: seconds, outcome: outcome)
            item.outcome = outcome
            item.manual = manual
            item.rangeOverride = mark
            item.location = spot
            item.syncedPoints = points
            if ms != nil || !assessed.isEmpty || !flagged.isEmpty {
                item.coaching = .init(ms: ms, assessed: assessed, flagged: flagged)
            }
            return item
        }
    }
    let id: UUID
    let date: String
    let started: Double
    let drill: String
    let duration: Double
    var shots: [Shot]
    var revision: Int

    init(_ workout: Workout) {
        id = workout.id
        date = workout.syncBase?.date ?? WorkoutExchange(workout).date
        started = workout.syncBase?.started ?? workout.date.timeIntervalSince1970
        duration = workout.duration
        drill = workout.drillID
        revision = workout.syncBase?.revision ?? 0
        shots = workout.attempts.map { Shot($0, calibration: workout.calibration) }
    }

    func applying(to original: Workout?, account: UUID) -> Workout {
        var copy = original ?? Workout(id: id, drillID: drill, date: Date(timeIntervalSince1970: started), duration: duration)
        let old = Dictionary(uniqueKeysWithValues: copy.attempts.map { ($0.id, $0) })
        copy.attempts = shots.map { $0.applying(to: old[$0.id]) }
        copy.syncBase = self
        copy.syncOwner = account
        return copy
    }

    struct Collision: Error, Sendable {
        let shot: Int
    }

    enum Resolution { case ask, phone, mac }

    /// Three-way merge. A change to shot outcome never clobbers an independent
    /// placement or measurement. An edit racing a removal needs an explicit choice.
    func merging(base: SyncRecord?, remote: SyncRecord, resolution: Resolution = .ask) throws -> SyncRecord {
        guard id == remote.id else { throw Collision(shot: 0) }
        // The first acknowledgement can be lost while the user is still editing.
        // With no common ancestor, differing records require an explicit choice.
        guard let base else {
            if shots == remote.shots || resolution == .mac { return remote }
            if resolution == .phone {
                var chosen = remote
                chosen.shots = shots
                return chosen
            }
            let first = zip(shots, remote.shots).prefix { $0 == $1 }.count
            throw Collision(shot: first+1)
        }
        guard id == base.id else { throw Collision(shot: 0) }
        let old = Dictionary(uniqueKeysWithValues: base.shots.map { ($0.id, $0) })
        let here = Dictionary(uniqueKeysWithValues: shots.map { ($0.id, $0) })
        let there = Dictionary(uniqueKeysWithValues: remote.shots.map { ($0.id, $0) })
        var result = remote
        result.shots = []
        let keys = remote.shots.map(\.id) + shots.map(\.id).filter { there[$0] == nil }
        for (i, key) in keys.enumerated() {
            func pick<T: Equatable>(_ ancestor: T, _ local: T, _ mac: T) throws -> T {
                if local == ancestor || local == mac { return mac }
                if mac == ancestor { return local }
                switch resolution {
                case .phone: return local
                case .mac: return mac
                case .ask: throw Collision(shot: i+1)
                }
            }
            guard let a = old[key], let p = here[key], let m = there[key] else {
                if let item = try pick(old[key], here[key], there[key]) { result.shots.append(item) }
                continue
            }
            var merged = m
            merged.outcome = try pick(a.outcome, p.outcome, m.outcome)
            merged.manual = try pick(a.manual, p.manual, m.manual)
            merged.points = try pick(a.points, p.points, m.points)
            // Keep a manual pin and its range together, including a return to Auto.
            struct Location: Equatable {
                let mark: Int?
                let spot: CourtPoint?
                init(_ s: Shot) { mark = s.mark; spot = s.spot }
            }
            let location = try pick(Location(a), Location(p), Location(m))
            merged.mark = location.mark
            merged.spot = location.spot
            merged.ms = try pick(a.ms, p.ms, m.ms)
            merged.assessed = try pick(a.assessed, p.assessed, m.assessed)
            merged.flagged = try pick(a.flagged, p.flagged, m.flagged)
            result.shots.append(merged)
        }
        result.shots.sort { $0.seconds < $1.seconds }
        return result
    }
}
