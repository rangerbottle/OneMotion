import Foundation

/// Separate a moving orange ball from a similarly coloured, stationary rim.
/// Work only in a small region around a locked basket. A slow colour background
/// survives several frames of occlusion. Never manufacture a missing sample.
struct RimMotion {
    private var background = [Int16]()
    private var support = [(x: Int, y: Int)]()
    private var previousTime = -1.0

    mutating func locate(in frame: CourtFrame, rim: Basket, last: BallSample?, at time: Double,
                         followingExit: Bool = false) -> CourtPoint? {
        let w = frame.width, h = frame.height
        let d = rim.width * Double(w)
        guard (10...60).contains(d) else { return nil }
        let range = Int(2.4 * d)
        let x = Int(rim.center.x * Double(w)), y = Int(rim.center.y * Double(h))
        let left = max(0, x-range), right = min(w, x+range)
        let top = max(0, y-range), bottom = min(h, y+Int(d * (followingExit ? 1.95 : 1.55)))
        guard right > left, bottom > top else { return nil }
        if background.count != w*h || time < previousTime || time - previousTime > 0.5 {
            background = .init(repeating: .min, count: w*h)
        }
        previousTime = time
        support.removeAll(keepingCapacity: true)
        for row in top..<bottom {
            for col in left..<right {
                let i = row*w + col
                let rgb = frame.pixels[i]
                let r = Int((rgb >> 16) & 255), g = Int((rgb >> 8) & 255), b = Int(rgb & 255)
                let red = min(r-g, r-b)
                let old = Int(background[i])
                if old == Int(Int16.min) { background[i] = Int16(red*16); continue }
                let delta = red * 16 - old
                background[i] = Int16(old + delta / 18)
                if red > 10, delta > 155, r > 32 { support.append((col, row)) }
            }
        }
        // An occupied ball disk covers about 0.2 d². Drop a moving camera
        // or curtain of colour before searching for the densest cluster.
        guard Double(support.count) >= d*d*0.035, Double(support.count) < d*d*0.9 else { return nil }
        let radius = max(2, Int(d * 0.31))
        var best = 0, bestScore = 0.0, cx = 0, cy = 0
        for i in stride(from: 0, to: support.count, by: max(1, support.count / 32)) {
            let p = support[i]
            var count = 0, sx = 0, sy = 0
            for q in support where abs(p.x-q.x) <= radius && abs(p.y-q.y) <= radius {
                count += 1
                sx += q.x
                sy += q.y
            }
            // A nearby face below the net can be larger than the ball.
            guard Double(count) >= max(7, d*d*0.035) else { continue }
            let height = (Double(sy)/Double(count) - Double(y)) / d
            // After the ball clears the iron, don't snap back to a rim
            // vibration when a lower cluster still follows the real ball.
            if followingExit && height < 0.35 { continue }
            var score = Double(count) / (1 + 3 * max(0, height - 0.25))
            if let last, time - last.seconds < 0.13,
               last.center.y >= rim.center.y, abs(last.center.x - rim.center.x) < rim.width * 0.55 {
                // Once in the net, prefer the same moving cluster over a
                // distractor above the backboard or a stationary overlay.
                let dx = (Double(sx)/Double(count) - last.center.x * Double(w)) / d
                let dy = (Double(sy)/Double(count) - last.center.y * Double(h)) / d
                score = Double(count) / (1 + dx*dx + dy*dy)
            }
            if score > bestScore { bestScore = score; best = count; cx = sx; cy = sy }
        }
        guard best > 0 else { return nil }
        return .init(x: (Double(cx) / Double(best) + 0.5) / Double(w),
                     y: (Double(cy) / Double(best) + 0.5) / Double(h))
    }
}

/// A front or back miss can project straight through the hoop. Compare the
/// patch below it with two flanking patches after the ball has cleared them.
/// A weak response can only send a plausible free fall to manual review.
struct NetResponse {
    private let center: Int
    private let spread: Int
    private let radius: Int
    private let width: Int
    private let rim: Basket
    private let sample: [UInt8]

    init?(light: [UInt8], width: Int, rim: Basket) {
        let h = light.count / width
        let d = rim.width * Double(width)
        guard (14...80).contains(d) else { return nil }
        let r = Int((0.30*d).rounded()), s = Int((0.95*d).rounded())
        let x = Int((rim.center.x * Double(width)).rounded())
        let y = Int((rim.center.y * Double(h) + 0.55*d).rounded())
        guard x >= s+r, x+s+r <= width, y >= r, y+r <= h else { return nil }
        let middle = y*width + x
        // A featureless patch gives no optical evidence of net movement.
        // Leave those views on the trajectory-only path.
        var contrast = 0
        var pixels = [UInt8]()
        for j in -r..<r {
            for offset in [0, -s, s] {
                let start = middle + j*width + offset - r
                pixels.append(contentsOf: light[start..<(start+2*r)])
                if offset == 0 {
                    for i in (start+1)..<(start+2*r) {
                        contrast += abs(Int(light[i])-Int(light[i-1]))
                    }
                }
            }
        }
        guard contrast >= 4 * 2*r * (2*r-1) else { return nil }
        self.center = middle
        self.spread = s
        self.radius = r
        self.width = width
        self.rim = rim
        self.sample = pixels
    }

    func difference(_ light: [UInt8], rim current: Basket) -> Double? {
        guard abs(current.width-rim.width) <= 0.2*rim.width,
              hypot(current.center.x-rim.center.x, current.center.y-rim.center.y) <= rim.width * 0.2 else { return nil }
        var centerChange = 0, background = 0, index = 0
        for row in -radius..<radius {
            for offset in [0, -spread, spread] {
                let start = center + row*width + offset - radius
                var total = 0
                for i in start..<(start+2*radius) {
                    total += abs(Int(light[i]) - Int(sample[index]))
                    index += 1
                }
                if offset == 0 { centerChange += total } else { background += total }
            }
        }
        let count = Double(4*radius*radius)
        let noise = Double(background) / (2*count)
        guard noise <= 18 else { return nil }
        return Double(centerChange) / count - noise
    }
}

/// Revisit the last descent after a rattle. A small change of the tracked
/// rim between two frames can hide a crossing from the live state machine.
/// Use a single rim for this pass, and require a continuous observed exit.
enum FinalDescent {
    case central, outside, deflected

    static func inspect(_ shot: Attempt) -> Self? {
        guard shot.outcome != .made, !shot.manual,
              let rim = shot.basket, rim.width > 0, let aspect = shot.aspect, aspect > 0,
              let i = shot.path.lastIndex(where: { $0.center.y <= rim.center.y }),
              i > 0, shot.path.count >= i+5, let end = shot.path.last else { return nil }
        let vertical = rim.width * aspect
        let above = shot.path[i]
        let side = above.center.x < rim.center.x ? -1.0 : 1.0
        let tail = shot.path[i...]
        guard end.seconds - above.seconds >= 0.10,
              above.seconds >= shot.seconds,
              above.center.y >= rim.center.y - 0.30 * vertical,
              shot.path[i-1].center.y < above.center.y else { return nil }
        for (a,b) in zip(tail,tail.dropFirst()) {
            let dt = b.seconds - a.seconds
            let dy = (b.center.y - a.center.y)/vertical
            guard dt > 0, dt <= 0.085, dy >= -0.045, dy <= 0.20 + 12*dt,
                  abs(b.center.x-a.center.x) < 0.26*rim.width else { return nil }
        }
        let lateral = tail.map { side*($0.center.x-rim.center.x)/rim.width }
        if shot.outcome == .missed {
            // A fast shot can carry the net sideways. Look for a central
            // entry, braking below the iron and a slow exit opposite the
            // approach. Geometry alone cannot overturn an outside call.
            guard end.seconds - above.seconds >= 0.20,
                  end.center.y - rim.center.y >= 0.50*vertical,
                  lateral.prefix(3).allSatisfy({ abs($0) < 0.22 }),
                  lateral.last.map({ $0 < -0.45 }) == true,
                  let first = tail.dropFirst().first,
                  let brake = tail.first(where: { $0.seconds - first.seconds >= 0.10 }),
                  brake.center.y - first.center.y < 0.24*vertical,
                  end.center.y - brake.center.y > 0.15*vertical else { return nil }
            return .deflected
        }
        guard end.center.y - rim.center.y >= 1.05 * vertical else { return nil }
        if lateral.allSatisfy({ $0 >= 0.25 }), lateral.suffix(2).allSatisfy({ $0 >= 0.45 }) {
            return .outside
        }
        if lateral.allSatisfy({ abs($0) < 0.265 }),
           lateral.dropFirst().prefix(3).allSatisfy({ abs($0) < 0.19 }) {
            return .central
        }
        return nil
    }
}

/// Contact time, observed path, user edits, and the detector's refractory
/// period stay independent of the brief post-crossing evidence window.
struct ExitReview {
    private(set) var shot: Attempt
    private let baseline: NetResponse
    private let start: Double
    private var samples = [Double]()
    private let freeFall: Bool
    private var previous: BallSample?
    private var exits = 0
    private var continuedDrop = false
    private var lateralExit = false
    func followingExit(at time: Double) -> Bool {
        shot.outcome == .made && previous != nil && time-start < 0.18
    }

    init?(shot: Attempt, baseline: NetResponse?) {
        guard !shot.manual, let baseline, let end = shot.path.last,
              let rim = shot.basket, rim.width > 0, let aspect = shot.aspect, aspect > 0 else { return nil }
        if shot.outcome != .made {
            guard let descent = FinalDescent.inspect(shot), descent != .outside else { return nil }
        }
        freeFall = Self.unimpeded(shot)
        self.shot = shot
        self.baseline = baseline
        self.start = end.seconds
        previous = end
    }

    /// A nearly parabolic descent, with no clear braking or change of
    /// direction, carries little depth information in one camera view.
    static func unimpeded(_ shot: Attempt) -> Bool {
        guard let rim = shot.basket, let aspect = shot.aspect, rim.width > 0, aspect > 0,
              let i = shot.path.lastIndex(where: { $0.center.y <= rim.center.y }),
              i >= 3, shot.path.count >= i+3 else { return false }
        let points = shot.path[(i-3)...]
        guard let first = points.first, let last = points.last,
              last.seconds - first.seconds >= 0.14 else { return false }
        var previous = first
        var times = [Double](), xs = [Double](), ys = [Double]()
        for point in points {
            guard point.seconds-previous.seconds <= 0.09 else { return false }
            let t = point.seconds - first.seconds
            let y = (point.center.y - rim.center.y) / (rim.width * aspect)
            times.append(t)
            xs.append((point.center.x-rim.center.x) / rim.width)
            // Approximate gravity in projected rim widths per second squared.
            ys.append(y - 9*t*t)
            previous = point
        }
        let n = Double(times.count), mean = times.reduce(0,+) / n
        let centered = times.map { $0 - mean }
        let variance = centered.reduce(0) { $0 + $1*$1 }
        guard variance > 0 else { return false }
        func error(_ values: [Double]) -> Double {
            let origin = values.reduce(0,+) / n
            let slope = zip(centered, values).reduce(0) { $0 + $1.0*$1.1 } / variance
            return zip(centered, values).reduce(0) { sum, pair in
                let residual = pair.1 - origin - pair.0*slope
                return sum + residual*residual
            }
        }
        return sqrt((error(xs)+error(ys))/n) < 0.055
    }

    // A ball falling in front of the net can appear centered. Check its
    // uninterrupted continuation below the hoop before calling a miss.
    private mutating func follow(_ ball: CourtPoint, time: Double) {
        guard let a = previous, let rim = shot.basket, let aspect = shot.aspect,
              time > a.seconds, time - start < 0.23 else { return }
        let dt = time-a.seconds
        let dx = (ball.x-a.center.x)/rim.width
        let dy = (ball.y-a.center.y)/(rim.width*aspect)
        guard dt <= 0.085, dy > 0.02, hypot(dx,dy) <= 0.15 + 15*dt else {
            previous = nil
            return
        }
        exits += 1
        previous = BallSample(center: ball, seconds: time)
        let y = (ball.y-rim.center.y)/(rim.width*aspect)
        let x = (ball.x-rim.center.x)/rim.width
        if exits >= 2 && y >= 0.90 { continuedDrop = true }
        if exits >= 2, y < 1.10, abs(x) > 0.58, x*dx > 0,
           let last = shot.path.last, (last.center.x-rim.center.x)*x > 0 {
            lateralExit = true
        }
    }

    /// A prolonged rattle shakes the net even when the ball drops in
    /// front of it. Require a fast final descent in addition to free fall.
    private var fastAfterBounce: Bool {
        guard let rim = shot.basket, let aspect = shot.aspect, let last = shot.path.last,
              let above = shot.path.last(where: { $0.center.y <= rim.center.y }),
              above.seconds - shot.seconds >= 0.40 else { return false }
        let dt = last.seconds - above.seconds
        return dt > 0 && last.center.y - above.center.y > 5.0 * dt * rim.width * aspect
    }

    mutating func update(_ light: [UInt8], rim: Basket?, time: Double, ball: CourtPoint? = nil) -> Attempt? {
        let elapsed = time-start
        if let ball { follow(ball, time: time) }
        if elapsed >= 0.14 && elapsed <= 0.36, let rim, let value = baseline.difference(light, rim: rim) {
            samples.append(value)
        }
        guard elapsed >= 0.34 else { return nil }
        guard samples.count >= 3 else { return shot }
        let response = samples.sorted()[samples.count/2]
        if shot.outcome != .made {
            if response >= (shot.outcome == .missed ? 9 : 7) { shot.outcome = .made }
        } else if (lateralExit && response < 5) ||
                    (freeFall && continuedDrop && response < (fastAfterBounce ? 9 : 6)) {
            shot.outcome = .missed
        } else if freeFall && response < 5 {
            shot.outcome = .review
        }
        return shot
    }
}
