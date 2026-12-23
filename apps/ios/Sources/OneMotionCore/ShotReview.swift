import Foundation
import simd

/// A completed drill on the cover stays on its receipt until an open event
/// or an explicit tap. Presentation never starts the camera or sends media.
struct WorkoutHandoff {
    private(set) var hinge: PracticeFlow.Hinge?
    private(set) var wantsSummary = false
    private(set) var complete = false
    private(set) var progress = 0.0
    private(set) var landing = false

    var showsReceipt: Bool { complete && !wantsSummary }

    mutating func finish() {
        guard !complete else { return }
        complete = true
        wantsSummary = hinge == nil || (hinge == .open && !landing)
    }

    mutating func show() {
        landing = false
        wantsSummary = true
    }

    /// Returns true only when opening should also finish the take.
    mutating func change(from previous: PracticeFlow.Hinge?, to current: PracticeFlow.Hinge,
                         automatic: Bool, recording: Bool, degrees: Double? = nil,
                         finishOnOpen: Bool = false) -> Bool {
        hinge = current
        if current != .open {
            landing = false
            if current == .closed { progress = 0 }
            else if let degrees, degrees.isFinite { progress = min(1, max(0, degrees / 180)) }
        }
        guard current.transition(from: previous, enabled: automatic) == .opened,
              !recording || finishOnOpen else { return false }
        // Keep the last measured position. The receipt plays only the missing
        // portion, even if the OS delivered a single closed-to-open event.
        if (complete || recording) && !wantsSummary { landing = true }
        return recording
    }
}

/// Decorative progress on a 400 × 224 canvas. Separate from measured shot data.
enum UnfoldShot {
    static let entry = 0.82
    static let hoop = CGPoint(x: 315, y: 116)

    static func center(at progress: Double) -> CGPoint {
        let t = min(1, max(0, progress)) / entry
        if t > 1 {
            let d = t - 1
            return CGPoint(x: hoop.x + 140 * d / (1 + 8 * d), y: hoop.y + 362 * d + 50 * d * d)
        }
        return CGPoint(x: 43 + 272 * t + 132 * pow(t, 4) * (1 - t),
                       y: 154 - 38 * t - 400 * t * (1 - t))
    }
}

struct ShotWindow: Equatable, Sendable {
    let start, end: Double
    init?(from start: Double, through end: Double) {
        guard start.isFinite, end.isFinite, start >= 0, end > start, end-start <= 2 else { return nil }
        self.start = start
        self.end = end
    }
    var duration: Double { end - start }

    /// Work back from first rim contact. Prefer the measured ascent when it is
    /// available, leave room for the dip, and never cross a neighboring contact.
    init?(workout: Workout, index: Int) {
        let shots = workout.attempts
        guard shots.indices.contains(index), workout.duration > 0 else { return nil }
        let event = shots[index]
        let contact = min(workout.duration, max(0, event.seconds))
        let ascent = event.path.first?.seconds ?? contact
        let lead = min(4.2, max(3.2, contact - ascent + 1.45))
        let previous = index > 0 ? shots[index - 1].seconds : nil
        let next = index + 1 < shots.count ? shots[index + 1].seconds : nil
        start = max(0, contact - lead, previous.map { $0 + min(0.45, (contact - $0) / 2) } ?? 0)
        let observedEnd = min(contact + 2.2, (event.path.last?.seconds ?? contact) + 0.45)
        end = min(workout.duration, max(contact + 0.95, observedEnd), next.map { (contact + $0) / 2 } ?? workout.duration)
        guard duration > 0.05, start <= contact, contact <= end else { return nil }
    }
}

extension Attempt {
    /// Estimate a pre-jump stance time from the first visible rising segment.
    /// A descending-only track has no release anchor.
    var stanceTime: Double? {
        guard let basket, let aspect else { return nil }
        for (a, b) in zip(path, path.dropFirst()) where b.seconds < seconds - 0.3 {
            if b.seconds - a.seconds <= 0.14, a.center.y - b.center.y > basket.width * aspect * 0.35 {
                return max(0, a.seconds - 0.28)
            }
        }
        return nil
    }

    func spot(on calibration: CourtCalibration?) -> CourtPoint? {
        if let location { return location }
        guard let calibration, calibration.matches(basket, aspect: aspect), let feet else { return nil }
        return calibration.project(feet, rim: basket)
    }
}

/// Project a unit square into a quadrilateral of observed floor points.
/// Correspondences run clockwise from baseline left around the painted key.
struct CourtCalibration: Codable, Sendable {
    static let key = [
        CourtPoint(x: 0.5 - 2.45 / 15, y: 0), CourtPoint(x: 0.5 + 2.45 / 15, y: 0),
        CourtPoint(x: 0.5 + 2.45 / 15, y: 5.8 / 14), CourtPoint(x: 0.5 - 2.45 / 15, y: 5.8 / 14)
    ]
    let corners: [CourtPoint]
    let rim: Basket?
    var frameAspect: Double?

    init?(corners: [CourtPoint], rim: Basket?) {
        guard corners.count == 4, corners.allSatisfy({ (0...1).contains($0.x) && (0...1).contains($0.y) }) else { return nil }
        var turns = [Double]()
        for i in 0..<4 {
            let a = corners[i], b = corners[(i + 1) % 4], c = corners[(i + 2) % 4]
            turns.append((b.x-a.x)*(c.y-b.y) - (b.y-a.y)*(c.x-b.x))
        }
        guard turns.allSatisfy({ $0 > 0.002 }) || turns.allSatisfy({ $0 < -0.002 }) else { return nil }
        self.corners = corners
        self.rim = rim
    }

    func project(_ point: CourtPoint, rim observed: Basket?) -> CourtPoint? {
        if let rim, let observed {
            guard hypot(rim.center.x - observed.center.x, rim.center.y - observed.center.y) < 0.045,
                  abs(rim.width - observed.width) < rim.width * 0.24 else { return nil }
        }
        guard let matrix = floorMatrix, abs(simd_determinant(matrix)) > 1e-9 else { return nil }
        let ground = matrix.inverse * SIMD3(point.x,point.y,1.0)
        guard ground.z > 0 else { return nil }
        let result = CourtPoint(x:ground.x/ground.z/15, y:ground.y/ground.z/14)
        guard (0...1).contains(result.x), (0...1).contains(result.y) else { return nil }
        return result
    }
}
