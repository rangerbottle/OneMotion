import Foundation

/// Image-space locations in the upright, unmirrored video. Rim diameter is a fraction of image width.
struct CourtPoint: Codable, Equatable, Sendable {
    var x: Double
    var y: Double
}

struct Basket: Codable, Equatable, Sendable {
    var center: CourtPoint
    var width: Double
}

struct Stripe: Equatable, Sendable {
    let start, end: CourtPoint
    var opacity: Double = 1
}

struct BallSample: Codable, Equatable, Sendable {
    let center: CourtPoint
    let seconds: Double
}

enum Outcome: String, Codable, CaseIterable, Sendable {
    case made, missed, review
    var label: String {
        switch self {
        case .made: "Make"
        case .missed: "Miss"
        case .review: "Review"
        }
    }
}

struct Attempt: Identifiable, Codable, Equatable, Sendable {
    var id = UUID()
    let seconds: Double
    var outcome: Outcome
    var manual = false
    var path: [BallSample] = []
    var basket: Basket?
    var aspect: Double?
    var feet: CourtPoint?
    var stance: Stance?
    var rangeOverride: Int?
    var location: CourtPoint?
    var coaching: ShotCoach.Summary?
    var syncedPoints: Int?
}

struct ShotTotals: Equatable {
    let makes, misses, review, streak, longest: Int
    var count: Int { makes + misses + review }
    var percentage: Int? {
        let resolved = makes + misses
        return resolved == 0 ? nil : Int((100 * Double(makes) / Double(resolved)).rounded())
    }

    init(_ attempts: [Attempt]) {
        var made = 0, missed = 0, run = 0, best = 0
        for attempt in attempts {
            switch attempt.outcome {
            case .made:
                made += 1
                run += 1
                best = max(best, run)
            case .missed:
                missed += 1
                run = 0
            case .review:
                run = 0
            }
        }
        makes = made
        misses = missed
        review = attempts.count - made - missed
        streak = run
        longest = best
    }
}

struct Workout: Codable, Sendable, Identifiable {
    var id = UUID()
    let drillID: String
    var date = Date()
    var duration: Double = 0
    var attempts: [Attempt] = []
    var savedToPhotos: Bool?
    var calibration: CourtCalibration?
    var photosIdentifier: String?
    var syncBase: SyncRecord?
    var syncOwner: UUID?

    /// The picker grants access only to the movie the user chose. An edited
    /// duration invalidates the log's time base, even for the same Photos asset.
    func matchesMovie(identifier: String?, seconds: Double) -> Bool {
        guard duration > 0, seconds > 0, abs(seconds - duration) <= 0.12 else { return false }
        return photosIdentifier == nil || identifier == photosIdentifier
    }
    var totals: ShotTotals { ShotTotals(attempts) }
    var title: String { Drill.catalog.first { $0.id == drillID }?.title ?? "Shooting" }

    mutating func add(_ attempt: Attempt) {
        if (attempts.last?.seconds ?? -.infinity) <= attempt.seconds {
            attempts.append(attempt)
            return
        }
        let index = attempts.firstIndex { $0.seconds > attempt.seconds } ?? attempts.endIndex
        attempts.insert(attempt, at: index)
    }

    /// A tap can arrive while the judge is still watching for a rebound. Keep
    /// the user's call and the detector's flight, in either arrival order.
    @discardableResult
    mutating func logLive(_ attempt: Attempt, duration: Double) -> Attempt {
        self.duration = max(self.duration, duration)
        var first = attempts.endIndex
        while first > 0 && attempts[first-1].seconds > attempt.seconds - 0.75 { first -= 1 }
        guard let i = (first..<attempts.endIndex).last(where: {
            attempts[$0].manual != attempt.manual && abs(attempts[$0].seconds - attempt.seconds) < 0.75
        }) else { add(attempt); return attempt }
        let existing = attempts.remove(at: i)
        var tracked = attempt.manual ? existing : attempt
        tracked.id = existing.id
        tracked.outcome = attempt.manual ? attempt.outcome : existing.outcome
        tracked.manual = true
        add(tracked)
        return tracked
    }

    mutating func correct(_ id: UUID, to outcome: Outcome?) {
        guard let i = attempts.firstIndex(where: { $0.id == id }) else { return }
        guard let outcome else { attempts.remove(at: i); return }
        attempts[i].outcome = outcome
        attempts[i].manual = true
    }
}

/// The flight state is expressed in rim diameters, so thresholds scale with perspective.
/// Evidence comes only from observed samples. A gap cannot prove passage through the rim.
struct ShotJudge {
    private var last: BallSample?
    private var descent: [BallSample] = []
    private var contact: BallSample?
    var atRim: Bool { contact != nil }
    // A projected crossing is only a candidate. The last descent wins if
    // the ball rattles above the hoop and comes down a second time.
    private enum Passage {
        case centered
        case outside(side: Double)
    }
    private var passage: Passage?
    private var cooldown = -1.0
    private var lastTime = -1.0
    private var top: Double?
    private var hoop: Basket?
    private var frameAspect: Double?
    private var takeoff: [BallSample] = []
    private(set) var trace: [BallSample] = []

    mutating func step(ball: CourtPoint?, basket: Basket?, aspect: Double, at time: Double) -> Attempt? {
        guard time.isFinite, time > lastTime, time >= cooldown else { return nil }
        lastTime = time
        guard let rim = basket, rim.width > 0, aspect > 0 else { return nil }
        hoop = rim
        frameAspect = aspect
        if let prev = last, time - prev.seconds > 0.36 {
            if contact != nil { return finish(.review, at: time) }
            var departure: [BallSample] = []
            if prev.center.y < 0.11 {
                for sample in trace.suffix(14).reversed() {
                    if let next = departure.last, next.seconds - sample.seconds > 0.15 { break }
                    departure.append(sample)
                }
            }
            clearFlight()
            takeoff = departure.reversed()
        }
        guard let ball else { return nil }
        let current = BallSample(center: ball, seconds: time)
        let previous = last
        last = current
        trace.append(current)
        if trace.count > 100 { trace.removeFirst() }
        let vertical = rim.width * aspect
        let y = (ball.y - rim.center.y) / vertical
        let x = abs(ball.x - rim.center.x) / rim.width
        let prior = previous.map { ($0.center.y - rim.center.y) / vertical }
        guard let prior, let previous else {
            top = y
            return nil
        }
        let dy = y - prior
        if contact == nil {
            // A position jump during a camera move or a switch to a face
            // cannot complete an unrelated descent near the hoop.
            let step = hypot((ball.x-previous.center.x)/rim.width, dy)
            if step > min(2.5, 0.50 + 18 * (time - previous.seconds)) {
                descent.removeAll(keepingCapacity: true)
                top = y
                return nil
            }
            if dy < -0.1 { descent.removeAll(keepingCapacity: true); top = y }
            top = min(top ?? y, y)
            if dy > 0.02 {
                if descent.isEmpty { descent.append(previous) }
                descent.append(current)
                if descent.count > 45 { descent.removeFirst() }
            }
            // A dribble, stationary ball, or upward pass through the net is not a shot.
            guard descent.count >= 3, let top, y >= -0.68, y < 0.9, x < 1.48 else { return nil }
            // Putbacks can peak less than one diameter above the rim.
            // Require both a sustained approach from below and a descent.
            let normal = top < -0.85 && y - top > 0.65
            let close = top < -0.14 && y - top > 0.19 && y < 0.28 && x < 0.85 &&
                descent.suffix(4).allSatisfy { abs($0.center.x-ball.x) < rim.width * 0.54 } &&
                descent.count >= 4 && trace.suffix(34).contains {
                    time - $0.seconds < 1.1 && ($0.center.y - rim.center.y) / vertical > 0.45 &&
                    abs($0.center.x - rim.center.x) < rim.width * 2.7
                }
            let shallow = top < -0.55 && y - top > 0.42 && descent.count >= 5 && x < 1
            guard normal || close || shallow else { return nil }
            if !normal {
                let tail = trace.suffix(6)
                guard zip(tail, tail.dropFirst()).allSatisfy({ a, b in
                    abs(a.center.x-b.center.x) < rim.width * 0.45 && b.seconds - a.seconds < 0.13
                }) else { return nil }
            }
            contact = current
            // A short putback may satisfy the descent test just after the
            // crossing. Inspect only consecutive, actually observed samples.
            if y > 0 && y <= 0.30 { passage = crossing(rim, vertical: vertical) }
        }
        guard let contact else { return nil }
        if hypot((ball.x-previous.center.x)/rim.width, dy) > 0.70 + 17 * (time-previous.seconds) {
            last = previous
            trace.removeLast()
            return nil
        }
        if y < -0.1 { passage = nil }
        if prior <= 0, y > 0 {
            passage = crossing(rim, vertical: vertical)
        }
        if y >= 0.45 && dy > 0, let passage {
            switch passage {
            case .outside(let side):
                // A front/back projection can drift back under the hoop after
                // missing. Require an observed exit on the same side.
                let lateral = side * (ball.x-rim.center.x) / rim.width
                if lateral >= 0.22 { return finish(.missed, at: time) }
                return finish(.review, at: time)
            case .centered:
                // A fast, centered shot can deflect sideways in the net.
                if x < 0.48 { return finish(.made, at: time) }
            }
        }
        // A reversal after reaching the rim is a rebound. Debounce its second descent.
        let rebound = dy < -0.10 && y < -0.74 && (x > 0.95 || dy < -0.45)
        let wide = time - contact.seconds > 0.25 && x > 1.5 && x < 3.0
        if rebound || (y > 0.35 && x > 0.56) || wide {
            return finish(.missed, at: time)
        }
        // Follow rolling and rattling shots through the final descent.
        if time - contact.seconds > 1.85 || y > 1.15 {
            return finish(.review, at: time)
        }
        return nil
    }

    private func crossing(_ rim: Basket, vertical: Double) -> Passage? {
        guard let last, let i = trace.lastIndex(where: { $0.center.y <= rim.center.y }),
              i + 1 < trace.count else { return nil }
        let a = trace[i], b = trace[i+1]
        guard last.seconds - a.seconds <= 0.17, b.center.y - a.center.y < vertical * 1.4 else { return nil }
        let before = (a.center.x - rim.center.x) / rim.width
        let after = (b.center.x - rim.center.x) / rim.width
        let side = before < 0 ? -1.0 : 1.0
        // A ball occupies about half of the rim diameter. Its center must
        // clear the inner edge. Allow localization error and require support
        // above, at and below the rim, so a single lateral sample can't veto a make.
        if min(side * before, side * after) >= 0.28 {
            guard i > 0, b.seconds - a.seconds <= 0.10 else { return nil }
            let approach = trace[i-1]
            guard a.seconds - approach.seconds <= 0.10,
                  approach.center.y < a.center.y,
                  side * (approach.center.x-rim.center.x) >= 0.27 * rim.width else { return nil }
            return .outside(side: side)
        }
        return max(abs(before), abs(after)) < 0.42 ? .centered : nil
    }

    mutating func end(at time: Double) -> Attempt? {
        guard contact != nil else { return nil }
        return finish(.review, at: time)
    }

    private mutating func finish(_ outcome: Outcome, at time: Double) -> Attempt {
        // Keep both observed halves of an arc when the ball briefly leaves the
        // image. Rendering breaks the line across the unobserved interval.
        let ascent = takeoff.filter { (contact?.seconds ?? time) - $0.seconds <= 2.1 }
        let event = Attempt(seconds: contact?.seconds ?? time, outcome: outcome,
                            path: ascent + trace.filter { (contact?.seconds ?? time) - $0.seconds <= 2.1 },
                            basket: hoop, aspect: frameAspect)
        clearFlight()
        cooldown = time + 1.15
        return event
    }

    private mutating func clearFlight() {
        last = nil
        contact = nil
        passage = nil
        top = nil
        trace.removeAll(keepingCapacity: true)
        takeoff.removeAll(keepingCapacity: true)
        descent.removeAll(keepingCapacity: true)
    }
}

/// Minimal, versioned desktop transfer. Keep Photos identifiers, media,
/// calibration, Health data and model-specific evidence on the phone.
struct WorkoutExchange: Encodable {
    struct Shot: Encodable {
        let seconds: Double
        let outcome: Outcome
        let ms: Int?
        let points: Int?
    }

    let version = 1
    let date: String
    let seconds: Double
    let shots: [Shot]

    init(_ workout: Workout, zone: TimeZone = .current) {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.calendar = Calendar(identifier: .gregorian)
        formatter.timeZone = zone
        formatter.dateFormat = "yyyy-MM-dd"
        date = formatter.string(from: workout.date)
        seconds = workout.duration
        shots = workout.attempts.map { shot in
            let ms = shot.coaching?.liftToReleaseMS
            return Shot(seconds: shot.seconds, outcome: shot.outcome,
                        ms: ms.flatMap { (130...600).contains($0) ? $0 : nil },
                        points: shot.range(on: workout.calibration))
        }
    }

    var canExport: Bool {
        seconds > 0 && seconds <= 7200 && (1...1500).contains(shots.count)
            && shots.allSatisfy { (0...seconds).contains($0.seconds) }
            && zip(shots, shots.dropFirst()).allSatisfy { $0.seconds <= $1.seconds }
    }
}
