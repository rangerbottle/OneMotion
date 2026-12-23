import Foundation

struct CourtFrame: Sendable {
    let width, height: Int
    var pixels: [UInt32]  // Packed 0xAARRGGBB
    var aspect: Double { Double(width) / Double(height) }

    init(width: Int, height: Int, pixels: [UInt32]) {
        precondition(width > 0 && height > 0 && pixels.count == width * height)
        self.width = width
        self.height = height
        self.pixels = pixels
    }
}

struct CourtObservation: Sendable {
    let aspect: Double
    let rim: Basket?
    let pinned: Bool
    let lines: [Stripe]
    let ball: CourtPoint?
    let path: [BallSample]
    let event: Attempt?
    let seconds: Double
}

/// Lightweight, image-space tracker for one orange/brown basketball and a red/orange rim.
/// One instance belongs to a single serial frame stream. No calibration is shared across takes.
struct CourtVision {
    private var previous: [UInt8] = []
    private var mask: [UInt8] = []
    private var light: [UInt8] = []
    private var queue: [Int] = []
    private var candidate: Basket?
    private var votes = 0
    private var rimTime = -10.0
    private var floor = CourtLineTracker()
    private var lastBall: BallSample?
    private var offscreenUntil = -1.0
    private var size = (0, 0)
    private var rim: Basket?
    private var pinned: Basket?
    private var motion = RimMotion()
    private var nearCandidate: BallSample?
    private var judge = ShotJudge()
    private var baseline: NetResponse?
    private var exitReview: ExitReview?

    mutating func setRim(_ target: Basket?) {
        pinned = target
        rim = target
        votes = 0
        candidate = nil
        resetFlight()
    }

    mutating func resetFlight() {
        judge = ShotJudge()
        baseline = nil
        exitReview = nil
        nearCandidate = nil
        // Keep the image background across a rim re-lock. A hand covering
        // the camera during setup must not become a new ball candidate.
        lastBall = nil
        offscreenUntil = -1
    }

    mutating func end(at time: Double) -> Attempt? {
        if var pending = exitReview?.shot {
            exitReview = nil
            pending.outcome = .review
            return pending
        }
        return judge.end(at: time)
    }

    /// Shared connected-component pass. A dedicated detector for a small
    /// wrist crop has no rim and never advances the scoring state machine.
    mutating func wristBall(_ frame: CourtFrame, torsoPixels: Double, saturated: Bool = false) -> CourtPoint? {
        components(frame, at: 0, torsoPixels: torsoPixels, saturated:saturated).ball
    }

    private mutating func components(_ frame: CourtFrame, at seconds: Double,
                                     torsoPixels: Double? = nil, saturated: Bool = false) -> (rim: Basket?, ball: CourtPoint?) {
        let w = frame.width, h = frame.height
        if size != (w, h) {
            self = CourtVision()
            size = (w, h)
            mask = .init(repeating: 0, count: w * h)
            light = mask
            previous = mask
        }
        swap(&previous, &light)
        for i in frame.pixels.indices {
            let value = frame.pixels[i]
            let r = Int((value >> 16) & 255), g = Int((value >> 8) & 255), b = Int(value & 255)
            light[i] = UInt8((r + 2 * g + b) >> 2)
            if saturated {
                // Separate the ball from warm branches and skin in daylight.
                mask[i] = r > 44 && r-g > 24 && r-b > 25 && r*100 > g*128 && b < 158 ? 1 : 0
            } else if torsoPixels != nil {
                mask[i] = r > 36 && r-b > 13 && r-g > 9 && b < 155 ? 1 : 0
            } else {
                mask[i] = r > 42 && r - g > 14 && r - b > 10 && r * 100 > g * 116 ? 1 : 0
            }
        }
        var rimScore = 0.0, ballScore = 0.0
        var bestRim: Basket?, ball: CourtPoint?
        // Flood-fill color components in a reusable scratch buffer. Reject large areas of skin/floor.
        for index in mask.indices where mask[index] != 0 {
            queue.removeAll(keepingCapacity: true)
            queue.append(index)
            mask[index] = 0
            var i = 0, left = w, right = 0, top = h, bottom = 0, moving = 0, red = 0
            while i < queue.count {
                let p = queue[i]
                i += 1
                let y = p / w, x = p % w
                left = min(left, x)
                right = max(right, x)
                top = min(top, y)
                bottom = max(bottom, y)
                if abs(Int(light[p]) - Int(previous[p])) > 15 { moving += 1 }
                let rgb = frame.pixels[p]
                red += Int((rgb >> 16) & 255) - Int((rgb >> 8) & 255)
                for row in max(y - 1, 0)...min(y + 1, h - 1) {
                    for col in max(x - 1, 0)...min(x + 1, w - 1) {
                        let n = row * w + col
                        if mask[n] != 0 {
                            mask[n] = 0
                            queue.append(n)
                        }
                    }
                }
            }
            guard i >= 8 else { continue }
            let width = Double(right - left + 1), height = Double(bottom - top + 1)
            let point = CourtPoint(x: Double(left + right + 1) / (2 * Double(w)),
                                   y: Double(top + bottom + 1) / (2 * Double(h)))
            let fill = Double(i) / (width * height), shape = width / height
            let motion = Double(moving) / Double(i)
            let redness = Double(red) / Double(i)
            if let torsoPixels {
                let relative = (width + height) * 0.5 / torsoPixels
                guard (0.21...0.64).contains(relative), (0.70...1.42).contains(shape),
                      motion > 0.13, fill > 0.36, left > 0, right < w-1, top > 0, bottom < h-1 else { continue }
                let score = min(shape,1/shape) + fill + motion - abs(relative-0.39)*2
                if score > ballScore { ballScore = score; ball = point }
                continue
            }
            if pinned == nil, point.y < 0.60, shape >= 1.95, shape <= 15,
               width >= max(9, Double(w) * 0.022), width < Double(w) * 0.45,
               fill > 0.19, redness > 29, motion < 0.5 {
                // Broad strips of painted floor and moving occlusions
                // must not steal a stable lock from a small distant rim.
                let stable = rim.map { abs($0.center.x-point.x) < $0.width * 0.3 &&
                    abs($0.center.y-point.y) < $0.width * frame.aspect * 0.4 &&
                    abs($0.width * Double(w) - width) < width * 0.25 } ?? false
                let score = (redness + 18 * fill) * min(1, width / 18) * min(1, shape / 2.4)
                    * min(1, Double(w) * 0.14 / width) * (stable ? 1.7 : 1)
                if score > rimScore {
                    rimScore = score
                    bestRim = Basket(center: .init(x: point.x, y: (Double(top) + height * 0.35) / Double(h)),
                                     width: width / Double(w))
                }
            }
            guard shape > 0.63, shape < 1.52, fill > 0.46, width >= 4,
                  width <= min(Double(w) * 0.28, 80), motion > 0.095, redness > 17 else { continue }
            let diameter = (width + height) * 0.5
            let predicted = (rim?.width ?? 0.095) * Double(w)
            if let rim {
                // A ball below the rim is typically closer to the camera. Small
                // background objects can appear to move as the phone settles.
                let high = point.y < rim.center.y + 0.08
                guard diameter > predicted * (high ? 0.19 : 0.34),
                      !high || diameter < predicted * 1.9 else { continue }
            }
            let roundness = min(shape, 1 / shape)
            var score = motion * 1.6 + roundness + min(fill, 0.79) + min(1, diameter / 10)
            if let rim, point.y < rim.center.y + 0.1 { score += 0.55 }
            if let prior = lastBall, seconds >= prior.seconds, seconds - prior.seconds < 0.22 {
                let distance = hypot((prior.center.x - point.x) * Double(w), (prior.center.y - point.y) * Double(h))
                // Below the rim, a neck or hand can have the same color and
                // size as the ball. Reject implausible jumps from the last
                // observation without guessing where a hidden ball went.
                let reach = 1.25 * predicted + (seconds - prior.seconds) * Double(w)
                if let rim, point.y > rim.center.y + 0.08, distance > reach { continue }
                if distance < max(20, diameter * 2.6) { score += 1.4 }
            }
            if score > ballScore {
                ballScore = score
                ball = point
            }
        }
        return (bestRim, ball)
    }

    mutating func inspect(_ frame: CourtFrame, at seconds: Double) -> CourtObservation {
        let (bestRim, candidate) = components(frame, at: seconds)
        var ball = candidate
        let w = frame.width, h = frame.height
        if pinned == nil { updateRim(bestRim, at: seconds) }
        if let rim {
            let unit = rim.width * frame.aspect
            let followingExit = exitReview?.followingExit(at: seconds) ?? false
            let near = motion.locate(in: frame, rim: rim, last: judge.atRim || followingExit ? lastBall : nil,
                                     at: seconds, followingExit: followingExit)
            if let near {
                // A moving branch high above the backboard can pull the global
                // colour detector away from a short shot. Keep a coherent
                // series of actual, near-rim observations across that conflict.
                let continuous = nearCandidate.map { prior in
                    let dt = seconds - prior.seconds
                    return dt > 0 && dt <= 0.09 &&
                        hypot((prior.center.x - near.x)/rim.width, (prior.center.y - near.y)/unit) < 0.2 + 18*dt
                } ?? false
                let conflict = ball.map { $0.y < rim.center.y - 1.6 * unit && near.y > rim.center.y - 0.8 * unit } ?? false
                if followingExit || judge.atRim || !conflict || (continuous && abs(near.x-rim.center.x) < 1.5*rim.width) {
                    ball = near
                }
            }
            nearCandidate = near.map { BallSample(center: $0, seconds: seconds) }
            if let prior = lastBall, let other = ball, seconds - prior.seconds < 0.21,
                      other.y > rim.center.y - unit * 1.4,
                      abs(prior.center.x - rim.center.x) < rim.width * 1.6,
                      abs(prior.center.y - rim.center.y) < unit * 1.6,
                      hypot((other.x-prior.center.x)/rim.width, (other.y-prior.center.y)/unit)
                        > 0.75 + 14 * (seconds-prior.seconds) {
                ball = nil
            }
        }
        let lines = floor.update(at: seconds, width: w, height: h, rim: pinned == nil ? rim : nil) {
            CourtLines.find(in: frame, luminance: light, below: rim?.center.y)
        }
        // After the ball exits at the top, don't switch to a player's hands below the rim.
        if let rim, let point = ball {
            if seconds < offscreenUntil && point.y > rim.center.y - rim.width * frame.aspect && abs(point.x - rim.center.x) > rim.width * 1.8 {
                ball = nil
            } else if let lastBall, point.y < 0.09 && lastBall.center.y > point.y {
                offscreenUntil = seconds + 1.6
            } else if point.y < rim.center.y - rim.width * frame.aspect {
                offscreenUntil = -1
            }
        }
        if let point = ball { lastBall = BallSample(center: point, seconds: seconds) }
        let active = judge.atRim
        var event = judge.step(ball: ball, basket: rim, aspect: frame.aspect, at: seconds)
        if !active, judge.atRim, let rim {
            baseline = NetResponse(light: light, width: w, rim: rim)
        }
        if let candidate = event {
            if FinalDescent.inspect(candidate) == .outside {
                event?.outcome = .missed
            } else if let review = ExitReview(shot: candidate, baseline: baseline) {
                exitReview = review
                event = nil
            }
            baseline = nil
        }
        if let final = exitReview?.update(light, rim: rim, time: seconds, ball: ball) {
            event = final
            exitReview = nil
        }
        return CourtObservation(aspect: frame.aspect, rim: rim, pinned: pinned != nil, lines: lines,
                                ball: ball, path: event?.path ?? judge.trace, event: event, seconds: seconds)
    }

    private mutating func updateRim(_ best: Basket?, at seconds: Double) {
        if seconds < rimTime { rimTime = seconds }
        if seconds - rimTime > 1.3, rim != nil {
            rim = nil
            resetFlight()
        }
        guard let best else { candidate = nil; votes = 0; return }
        func matches(_ other: Basket) -> Bool {
            abs(best.center.x - other.center.x) < other.width * 0.34 &&
            abs(best.center.y - other.center.y) < other.width * 0.27 &&
            abs(best.width - other.width) < 0.48 * other.width
        }
        if let rim, matches(rim) {
            self.rim = Basket(center: .init(x: 0.7 * rim.center.x + 0.3 * best.center.x,
                                            y: 0.7 * rim.center.y + 0.3 * best.center.y),
                              width: 0.7 * rim.width + 0.3 * best.width)
            rimTime = seconds
            votes = 0
            candidate = nil
            return
        }
        votes = candidate.map(matches) == true ? votes + 1 : 1
        candidate = best
        if rim != nil && seconds - rimTime < 0.6 { return }
        if votes >= 4 {
            rim = best
            rimTime = seconds
            resetFlight()
        }
    }
}
