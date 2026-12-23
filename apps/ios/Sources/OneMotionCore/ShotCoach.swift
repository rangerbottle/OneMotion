import Foundation

/// These are within-shot, image-plane observations. They are never inputs to
/// the benchmark score. Missing geometry stays missing, including the wrists.
struct ShotCoach: Sendable {
    enum Focus: String, Identifiable, CaseIterable, Codable, Sendable {
        case shoulders = "Shoulder line"
        case lean = "Trunk balance"
        case rhythm = "Hip rise & lift"
        case extensionTiming = "Hip opening & lift"
        case path = "Ball pocket"
        case spacing = "Wrist separation"
        case support = "Shooting hand"
        case guide = "Guide hand"
        case finish = "Release line"
        var id: String { rawValue }
    }

    struct Check: Identifiable, Sendable {
        enum Evidence: String, Sendable {
            case review = "Review"
            case observed = "Observed"
            case manual = "Self-check"
            case limited = "Limited view"
        }
        let id: Focus
        let level: Evidence
        let message: String
        let drill: String
        let ms: Int?
    }

    let release: Int?
    /// From observed wrist rise to this clip's estimated release. Never
    /// substitute the reference film's (unverified) playback speed.
    let liftToReleaseMS: Int?
    let usesFlight: Bool
    let checks: [Check]
    let spacing: Check?
    private var measured: [Check] { checks + [spacing].compactMap { $0 } }
    var priorities: [Focus] { measured.filter { $0.level == .review }.map(\.id) }

    struct Summary: Codable, Equatable, Sendable {
        let assessed, flagged: [Focus]
        let liftToReleaseMS: Int?
        /// Older summaries can be measured once when the original is
        /// reattached. A completed but inconclusive check stays inconclusive.
        let timingChecked: Bool?
        init(ms: Int?, assessed: [Focus], flagged: [Focus]) {
            self.assessed = assessed
            self.flagged = flagged
            liftToReleaseMS = ms
            timingChecked = true
        }
        init(_ coach: ShotCoach) {
            timingChecked = true
            liftToReleaseMS = coach.liftToReleaseMS
            assessed = coach.measured.filter { $0.level == .observed || $0.level == .review }.map(\.id)
            flagged = coach.priorities
        }
    }

    /// Require a rising sequence near the rim height. An isolated dribble
    /// below the basket is not a release. Times are relative to the excerpt.
    static func flightAnchor(shot: Attempt, start: Double, track: PlayerTrack? = nil,
                             poseMS: Int? = nil, source: Source = .server) -> Int? {
        guard let rim = shot.basket, let aspect = shot.aspect, aspect > 0, rim.width > 0 else { return nil }
        let path = shot.path
        guard path.count >= 3 else { return nil }
        let diameter = rim.width * aspect
        func plausible(_ a: BallSample, _ b: BallSample) -> Bool {
            let dt = b.seconds - a.seconds
            // Reject a switch to an orange background cluster or a treetop.
            // Use rim-relative distances so a far and a close court scale together.
            return (0.01...0.12).contains(dt) &&
                abs(a.center.x-b.center.x)/rim.width < 0.28 + 32*dt &&
                (a.center.y-b.center.y)/diameter < 0.36 + 48*dt
        }
        for i in 2..<path.count {
            let a = path[i-2], b = path[i-1], c = path[i]
            if plausible(a,b), plausible(b,c),
               a.center.y - b.center.y > diameter * 0.22, b.center.y - c.center.y > diameter * 0.22,
               (0.25...2.2).contains(shot.seconds - a.seconds),
               a.center.y <= rim.center.y + diameter * 2.5, c.center.y < rim.center.y,
               a.seconds >= start {
                // Prefer the final observed close pass before the rising ball
                // clears both wrists. Rim width is only a local image scale.
                var nearby: BallSample?
                if let track {
                    var single: (name: String, time: Double, count: Int)?
                    for sample in path[(i-2)...].prefix(8) {
                        let ms = (sample.seconds - start) * 1000
                        guard sample.seconds - a.seconds <= 0.20,
                              let frame = track.frame(at: ms), abs(Double(frame.tMs)-ms) < 32 else { break }
                        let wrists = ["left_wrist", "right_wrist"].compactMap { frame.visible[$0] }
                        // With an occluded hand, only refine the approximate flight
                        // marker after two close passes by the same visible wrist.
                        if source == .vision, poseMS == nil, wrists.count == 1, let wrist = wrists.first,
                           wrist.confidence >= 0.70, abs(wrist.x-sample.center.x) < rim.width * 1.15 {
                            let gap = (wrist.y - sample.center.y) / diameter
                            let prior = single.flatMap {
                                $0.name == wrist.name && sample.seconds-$0.time < 0.065 ? $0 : nil
                            }
                            if let prior, prior.count >= 2, gap > 1.1, sample.center.y < path[i-2].center.y {
                                return Int(((prior.time-start)*1000).rounded())
                            }
                            single = (-0.35...1.1).contains(gap) ? (wrist.name, sample.seconds, (prior?.count ?? 0)+1) : nil
                        } else {
                            single = nil
                        }
                        guard wrists.count == 2 else { continue }
                        let gaps = wrists.map { ($0.y - sample.center.y) / diameter }
                        let dx = wrists.map { abs($0.x - sample.center.x) / rim.width }
                        if let prior = nearby, sample.seconds - prior.seconds <= 0.085,
                           sample.center.y < prior.center.y - diameter * 0.25,
                           gaps.allSatisfy({ $0 > 1.1 }) {
                            return Int(((prior.seconds-start) * 1000).rounded())
                        }
                        if zip(gaps, dx).contains(where: { (-0.35...1.1).contains($0.0) && $0.1 < 1.15 }) {
                            nearby = sample
                        }
                    }
                }
                let crossing = Int(((a.seconds - start) * 1000).rounded())
                if let poseMS, abs(crossing - poseMS) <= 230 { return nil }
                if let track, let frame = track.frame(at: Double(crossing)) {
                    let points = frame.visible
                    let wrists = ["left_wrist", "right_wrist"].compactMap { points[$0] }
                    if !wrists.isEmpty && wrists.allSatisfy({ abs($0.x-a.center.x) > 2.5*rim.width }) {
                        continue
                    }
                }
                return crossing
            }
        }
        return nil
    }

    enum Source: Sendable {
        case server, vision, coreML

        // Vision's confidence scale differs from the server model. Require
        // continuous geometry across both intervals for body cues below.
        var hipThreshold: Double { self == .vision ? 0.55 : 0.60 }
    }

    init(track: PlayerTrack, releaseMS: Int?, flightMS: Int? = nil, contactMS: Int? = nil,
         source: Source = .server) {
        let pose = releaseMS.flatMap { ms -> Int? in
            guard ms >= 0, contactMS.map({ $0 - ms >= 200 }) ?? true,
                  let frame = track.frame(at: Double(ms)) else { return nil }
            let points = frame.visible
            guard ["left", "right"].contains(where: { side in
                guard let shoulder = points[side + "_shoulder"], let wrist = points[side + "_wrist"] else { return false }
                return wrist.y < shoulder.y
            }) else { return nil }
            return ms
        }
        let useFlight = flightMS.map { ms in pose.map { abs($0 - ms) > 40 } ?? true } ?? false
        usesFlight = useFlight
        let anchor = useFlight ? flightMS : pose
        release = anchor
        var result: [Check] = []
        func add(_ id: Focus, _ level: Check.Evidence, _ message: String, _ drill: String, _ ms: Int?) {
            result.append(Check(id: id, level: level, message: message, drill: drill, ms: ms))
        }
        let samples = Self.samples(track, anchor, source)
        spacing = Self.wristSpacing(samples)
        let base = samples.filter { $0.delta >= -470 && $0.delta <= -165 && $0.broad }
        let top = samples.filter { $0.delta >= -35 && $0.delta <= 135 && $0.broad }
        let shoulderCue = "Try 5 close shots. Film from behind and keep your shoulder line quiet as you lift. A natural shooting-side rise is fine."
        let balanceCue = "Take 5 stationary shots over a floor mark. Keep your chest over your hips and check where you land."
        if Self.continuous(base, minimum: 4), Self.continuous(top, minimum: 3),
           let a = Self.median(base.map(\.tilt)), let b = Self.median(top.map(\.tilt)),
           let c = Self.median(base.map(\.lean)), let d = Self.median(top.map(\.lean)) {
            let mid = base[base.count / 2].time
            let tilt = abs(b - a), sway = abs(d - c)
            let tilted = abs(a) >= 12 && abs(b) >= 12 && a*b > 0
            let leaning = abs(c) >= 12 && abs(d) >= 12 && c*d > 0
            let shoulderText = tilted ?
                "The shoulder line stayed tilted at gather and release (\(Self.degrees(abs(a))) and \(Self.degrees(abs(b)))). Check camera level first." :
                "Shoulder line changed \(Self.degrees(tilt)) from gather to release in this view."
            let trunkText = leaning ?
                "The trunk stayed off vertical at gather and release (\(Self.degrees(abs(c))) and \(Self.degrees(abs(d)))). Recheck on a level camera." :
                "The shoulder-to-hip center line moved \(Self.degrees(sway)) in the image. A turn can look like a lean."
            add(.shoulders, tilt >= 8 || tilted ? .review : .observed, shoulderText,
                shoulderCue, mid)
            add(.lean, sway >= 8 || leaning ? .review : .observed, trunkText,
                balanceCue, mid)
        } else {
            let reason = "Need both shoulders and hips across the lift. Film straight behind or in front, with the phone level."
            add(.shoulders, .limited, reason, shoulderCue, nil)
            add(.lean, .limited, "This view cannot separate side bend from rotation.", balanceCue, nil)
        }
        let timingCue = "Try 5 slow dip-and-rise reps, then 5 shots. Let the ball rise with the legs, without a second push at the forehead."
        let timing = samples.filter { (-650...80).contains($0.delta) }
        let lift = Self.lift(timing)
        liftToReleaseMS = lift.flatMap { measurement in
            guard let anchor, ReleaseGauge.valid.contains(anchor-measurement.1),
                  let last = timing.last(where: { $0.time <= anchor && ($0.left != nil || $0.right != nil) }),
                  anchor - last.time <= 65 else { return nil }
            return anchor - measurement.1
        } ?? Self.wristTempo(timing)
        if let (ms, wrist, opening) = lift {
            let offset = wrist - ms
            let split = abs(offset) >= 130
            let hip = opening ? "hip opening" : "hip rise"
            let text = abs(offset) < 50 ? "Wrist rise and \(hip) began within 50 ms." :
                "Wrist rise began about \(abs(offset)) ms \(offset > 0 ? "after" : "before") \(hip)."
            let evidence = opening ? "Side view uses the shoulder–hip–knee angle and wrist height." :
                "Wrist and hip heights are proxies for the ball lift and leg drive."
            add(opening ? .extensionTiming : .rhythm, split ? .review : .observed,
                text + " " + evidence, timingCue, min(ms, wrist))
        } else {
            add(.rhythm, .limited, "The start of both movements is unclear. Record from the side with the hips and ball visible.", timingCue, nil)
        }
        let pocketCue = "Bring the ball up from a comfortable pocket in one motion. Try 5 close shots without parking it on the shoulder or twisting to lift it."
        let pocket = samples.filter { row in
            guard (-425 ... -45).contains(row.delta), row.broad, let left = row.left, let right = row.right else { return false }
            return abs((left.y + right.y) / 2 - row.shoulder.y) < 0.5 * row.length
        }
        if Self.continuous(pocket, minimum: 3), let first = pocket.first, let last = pocket.last,
           last.time - first.time >= 65,
           let offset = Self.median(pocket.compactMap { $0.pocket.map { abs($0.x) } }) {
            let pause = Self.shoulderPause(pocket)
            let message = pause.map { "The wrists stayed near one shoulder for about \($0.length) ms. Check whether the ball paused as you rose." }
                ?? "The wrist midpoint was \(Int((offset * 100).rounded()))% of a shoulder width from center at the set. Check the ball path in replay."
            add(.path, pause != nil || offset > 0.55 ? .review : .observed, message,
                pocketCue, pause?.ms ?? pocket[pocket.count / 2].time)
        } else {
            add(.path, .manual, "Check for a pause on one shoulder. Both wrists need to be visible to measure this path.",
                pocketCue, anchor.map { max(0, $0 - 145) })
        }
        checks = result.sorted { $0.level == .review && $1.level != .review }
    }

    private struct Sample {
        let time, delta: Int
        let shoulder, hip: CGPoint
        let left, right: CGPoint?
        let leftAngle, rightAngle: Double?
        let length, span, tilt, lean: Double
        var broad: Bool { span / length >= 0.35 }
        var pocket: CGPoint? {
            guard broad, let left, let right else { return nil }
            return CGPoint(x: ((left.x+right.x)/2 - shoulder.x) / span,
                           y: ((left.y+right.y)/2 - shoulder.y) / length)
        }
    }

    private static func shoulderPause(_ rows: [Sample]) -> (ms: Int, length: Int)? {
        for i in rows.indices {
            let start = rows[i]
            guard let point = start.pocket, abs(point.x) >= 0.35, abs(point.y) < 0.32 else { continue }
            for row in rows.dropFirst(i+1) {
                guard let next = row.pocket, abs(next.x) >= 0.32, abs(next.x - point.x) <= 0.14,
                      abs(next.y - point.y) <= 0.11 else { break }
                if row.time - start.time >= 130 { return (start.time, row.time - start.time) }
            }
        }
        return nil
    }

    private static func samples(_ track: PlayerTrack, _ anchor: Int?, _ source: Source) -> [Sample] {
        guard let anchor, let width = track.width, let height = track.height, width > 0, height > 0 else { return [] }
        return track.frames.compactMap { frame in
            let delta = frame.tMs - anchor
            guard (-670...320).contains(delta) else { return nil }
            let visible = frame.visible
            func point(_ name: String) -> CGPoint? {
                let threshold = name.hasSuffix("_hip") ? source.hipThreshold : 0.60
                guard let p = visible[name], p.confidence >= threshold,
                      (0...1).contains(p.x), (0...1).contains(p.y) else { return nil }
                return CGPoint(x: Double(width) * p.x, y: Double(height) * p.y)
            }
            guard let a = point("left_shoulder"), let b = point("right_shoulder"),
                  let c = point("left_hip"), let d = point("right_hip") else { return nil }
            let shoulder = CGPoint(x: (a.x+b.x)/2, y: (a.y+b.y)/2)
            let hip = CGPoint(x: (c.x+d.x)/2, y: (c.y+d.y)/2)
            let length = hypot(hip.x-shoulder.x, hip.y-shoulder.y)
            guard length > 36, hip.y-shoulder.y > 0.55 * length else { return nil }
            func opening(_ shoulder: CGPoint, _ hip: CGPoint, _ knee: CGPoint?) -> Double? {
                guard let knee, abs(a.x-b.x) < length * 0.30, abs(c.x-d.x) < length * 0.30 else { return nil }
                let u = CGPoint(x: shoulder.x-hip.x, y: shoulder.y-hip.y)
                let v = CGPoint(x: knee.x-hip.x, y: knee.y-hip.y)
                let thigh = hypot(v.x,v.y)
                guard thigh > 0.38 * length, thigh < 1.45 * length, v.y > 0.15 * length else { return nil }
                return atan2(abs(u.x*v.y-u.y*v.x), u.x*v.x+u.y*v.y) * 180 / .pi
            }
            return Sample(time: frame.tMs, delta: delta, shoulder: shoulder, hip: hip,
                          left: point("left_wrist"), right: point("right_wrist"),
                          leftAngle: opening(a, c, point("left_knee")), rightAngle: opening(b, d, point("right_knee")),
                          length: length, span: abs(b.x-a.x),
                          tilt: atan2(b.y-a.y, abs(b.x-a.x)) * 180 / .pi,
                          lean: atan2(shoulder.x-hip.x, hip.y-shoulder.y) * 180 / .pi)
        }
    }

    private static func continuous(_ rows: [Sample], minimum: Int) -> Bool {
        guard rows.count >= minimum else { return false }
        return zip(rows, rows.dropFirst()).allSatisfy { a, b in
            (1...85).contains(b.time-a.time) && abs(b.length-a.length) < 0.28*a.length &&
                hypot(b.hip.x-a.hip.x, b.hip.y-a.hip.y) < 0.52*a.length
        }
    }

    /// Scale wrist separation by the projected shoulder width, using only
    /// continuous frontal or rear views of both wrists above the shoulders.
    private static func wristSpacing(_ rows: [Sample]) -> Check? {
        let visible = rows.filter { row in
            guard row.broad, row.span > 50, let left = row.left, let right = row.right else { return false }
            return max(left.y, right.y) < row.shoulder.y
        }
        let early = visible.filter { (-50...80).contains($0.delta) }
        let late = visible.filter { (145...315).contains($0.delta) }
        func gap(_ row: Sample) -> Double? {
            guard let a = row.left, let b = row.right else { return nil }
            return hypot(a.x-b.x, a.y-b.y) / row.span
        }
        guard continuous(early, minimum: 3), continuous(late, minimum: 3),
              let a = median(early.compactMap(gap)), let b = median(late.compactMap(gap)),
              (0.35...1.25).contains(a), b < 1.5 else { return nil }
        let closes = a - b >= 0.16 && b <= 0.78 * a
        let message = String(format: "The wrist gap changed from %.0f%% to %.0f%% of shoulder width after release. ",
                             a * 100, b * 100)
        return .init(id: .spacing, level: closes ? .review : .observed,
            message: message + (closes ? "Your hands came closer in this view. This alone cannot show a thumb push." :
                                    "Check your finish against the rim in replay."),
            drill: "Alternate 5 close one-hand shots with 5 using a light guide hand. Freeze both hands and compare the release line.",
            ms: late[late.count / 2].time)
    }

    /// The side-on measurement requires a sustained opening on the same
    /// side. A broad view gets a separately labeled vertical proxy.
    private static func openingStart(_ rows: [Sample]) -> Int? {
        let times = [\Sample.leftAngle, \Sample.rightAngle].compactMap { key -> Int? in
            let angles = rows.compactMap { row in row[keyPath: key].map { (row.time, $0) } }
            guard angles.count >= 8, angles.count * 4 >= rows.count * 3 else { return nil }
            for i in 2..<(angles.count-3) {
                let (ms, start) = angles[i]
                guard let end = (i+2..<angles.count).first(where: { angles[$0].0-ms >= 85 }),
                      angles[end].0-ms <= 155, angles[end].1-start >= 10,
                      angles[i+1].1-start >= 1.5, start - angles[i-2].1 <= 4,
                      angles.suffix(from: end).contains(where: { $0.1 >= start+15 }),
                      (i-1...end).allSatisfy({ angles[$0].0 - angles[$0-1].0 <= 65 &&
                                               abs(angles[$0].1-angles[$0-1].1) < 18 }) else { continue }
                return ms
            }
            return nil
        }
        if times.count == 2 && abs(times[0]-times[1]) > 65 { return nil }
        return median(times.map(Double.init)).map(Int.init)
    }

    // The gauge measures a lift, not its synchronization with the hips. If
    // the hip onset is unclear, look for an independently observed wrist
    // transition. Never use this fallback to grade coordination.
    private static func wristTempo(_ rows: [Sample]) -> Int? {
        let pre = rows.filter { $0.delta <= 15 }
        guard let scale = median(pre.map(\.length)), scale > 0 else { return nil }
        func onset(_ key: KeyPath<Sample, CGPoint?>) -> (Int,Int)? {
            let p = pre.filter { $0[keyPath:key] != nil }
            guard p.count >= 9, let last = p.last, last.delta >= -50,
                  last[keyPath:key]!.y < last.shoulder.y - 0.28*scale else { return nil }
            for i in 2..<(p.count-4) {
                let t = p[i], ms = -t.delta, level = t[keyPath:key]!.y
                guard ReleaseGauge.valid.contains(ms), level > t.shoulder.y,
                      level-last[keyPath:key]!.y > 0.86*scale,
                      (45...145).contains(t.time-p[i-2].time),
                      abs(p[i-2][keyPath:key]!.y-level) < 0.13*scale,
                      let j = p.indices.first(where: { p[$0].time-t.time >= 95 }),
                      p[j].time-t.time <= 160,
                      level-p[j][keyPath:key]!.y > 0.24*scale,
                      level-p[i+1][keyPath:key]!.y > 0.023*scale,
                      continuous(Array(p[(i-2)...]), minimum:7) else { continue }
                let tail = p[i...]
                guard zip(tail,tail.dropFirst()).allSatisfy({ a,b in
                    let u = a[keyPath:key]!, v = b[keyPath:key]!
                    return v.y-u.y < 0.21*scale && hypot(v.x-u.x,v.y-u.y) < 0.88*scale
                }) else { continue }
                return (ms,p.count)
            }
            return nil
        }
        let result = [\Sample.left,\Sample.right].compactMap(onset)
        if result.count == 2 && abs(result[0].0-result[1].0) > 90 { return nil }
        return result.max { $0.1 < $1.1 }?.0
    }

    private static func lift(_ rows: [Sample]) -> (Int, Int, Bool)? {
        guard continuous(rows, minimum: 10), let scale = median(rows.map(\.length)) else { return nil }
        func onset(_ points: [(Int, Double)], rise: Double) -> Int? {
            guard points.count >= 6 else { return nil }
            for i in 2..<(points.count-2) {
                let t = points[i].0
                guard let j = (i+2..<points.count).first(where: { points[$0].0 - t >= 65 }),
                      points[j].0 - t <= 140, points[i+1].0 - t <= 75,
                      t - points[i-2].0 <= 130, points[i].1 - points[j].1 > rise * scale,
                      points[i].1 - points[i+1].1 > 0.022 * scale,
                      points[i-2].1 - points[i].1 < rise * 0.6 * scale,
                      points[j].1 < points[i+1].1 else { continue }
                return t
            }
            return nil
        }
        let opening = openingStart(rows)
        guard let hip = opening ?? onset(rows.map { ($0.time, $0.hip.y) }, rise: 0.115) else { return nil }
        let options = [\Sample.left, \Sample.right].compactMap { key -> (Int, Int)? in
            let points = rows.compactMap { row in row[keyPath: key].map { (row.time, Double($0.y)) } }
            guard points.count * 4 >= rows.count * 3, let first = points.first, let last = points.last,
                  first.1 - last.1 > 0.60 * scale, let time = onset(points, rise: 0.22) else { return nil }
            return (time, points.count)
        }
        if options.count == 2 && abs(options[0].0 - options[1].0) > 90 { return nil }
        guard let wrist = options.max(by: { $0.1 < $1.1 }) else { return nil }
        return (hip, wrist.0, opening != nil)
    }

    private static func median(_ numbers: [Double]) -> Double? {
        let sorted = numbers.sorted()
        return sorted.isEmpty ? nil : sorted[sorted.count / 2]
    }

    private static func degrees(_ value: Double) -> String { String(format: "%.1f°", value) }
}
