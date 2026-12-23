import Foundation

/// One undo per batch. Preserve the source geometry and subsequent corrections.
struct RangeEdit: Sendable {
    private struct Change: Sendable {
        let id: UUID
        let previous: Int?
    }
    private let workoutID: UUID
    private let applied: Int
    private var changes: [Change]
    var count: Int { changes.count }

    static func allowed(_ shot: Attempt, overwrite: Bool) -> Bool {
        overwrite || (shot.location == nil && shot.rangeOverride == nil)
    }

    static func apply(to workout: inout Workout, ids: Set<UUID>, points: Int, overwrite: Bool) -> Self? {
        guard points == 2 || points == 3 else { return nil }
        var changes = [Change]()
        for i in workout.attempts.indices {
            let shot = workout.attempts[i]
            guard ids.contains(shot.id), allowed(shot, overwrite: overwrite),
                  shot.range(on: workout.calibration) != points else { continue }
            changes.append(Change(id: shot.id, previous: shot.rangeOverride))
            workout.attempts[i].rangeOverride = points
        }
        guard !changes.isEmpty else { return nil }
        return RangeEdit(workoutID: workout.id, applied: points, changes: changes)
    }

    mutating func exclude(_ id: UUID) { changes.removeAll { $0.id == id } }

    func undo(in workout: inout Workout) {
        guard workout.id == workoutID else { return }
        let previous = Dictionary(changes.map { ($0.id, $0) }, uniquingKeysWith: { old,_ in old })
        for i in workout.attempts.indices {
            let shot = workout.attempts[i]
            if shot.rangeOverride == applied, let change = previous[shot.id] {
                workout.attempts[i].rangeOverride = change.previous
            }
        }
    }
}
