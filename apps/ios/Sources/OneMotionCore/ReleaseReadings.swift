import AVFoundation
import CoreGraphics
import Foundation

/// Short, image-plane measurements for replay only. Never used for scoring.
/// Retain the source observations so edits to the court or heights can be
/// recalculated without decoding the movie again.
struct ReleaseReadings: Sendable, Codable {
    struct Flight: Sendable, Codable {
        let angle: Double        // Initial direction above horizontal, in the image
        let widthsPerSecond: Double
        let samples: Int
        var centers: [BallSample]?
    }

    let flight: Flight?
    var support: ScaleSupport?
    var metric: ShotMetric?
    var recoveredRelease: Double?
    let verticalPercent: Double?
    let tempo: Int?
    // Display controls use body-relative scale so a different camera crop does
    // not make the figure jump higher or send the ball farther.
    let peakPercent: Double?
    let spanH: Double?
    let spanW: Double?
    var jumpRatio: Double? {
        guard let rise = peakPercent, let spanH, spanH > 0 else { return nil }
        return rise / (100*spanH)
    }

    init(track: PlayerTrack, anchor: Int, tempo: Int?, flight: Flight?) {
        self.flight = flight
        self.tempo = tempo.flatMap { ReleaseGauge.valid.contains($0) ? $0 : nil }
        verticalPercent = Self.vertical(track, anchor, self.tempo)
        support = ScaleSupport(track:track, release:anchor, tempo:self.tempo)
        let profile = Self.jump(track, anchor, self.tempo) ??
            Self.jump(track, anchor, support?.baselineMS)
        peakPercent = profile?.peak
        spanH = profile?.span
        if let h = track.height, let w = track.width, h > 0, w > 0, let spanH {
            spanW = spanH * Double(h) / Double(w)
        } else { spanW = nil }
    }

    /// Find a supported peak, with an observed rise and fall on both sides.
    /// Keep the lift-to-release reading separate. The apex is often later.
    private static func jump(_ track: PlayerTrack, _ zero: Int, _ tempo: Int?) -> (peak: Double?, span: Double)? {
        guard let tempo, let lift = track.frame(at: Double(zero-tempo)),
              abs(lift.tMs-zero+tempo) <= 35 else { return nil }
        func point(_ f: PoseFrame, _ key: String) -> Double? {
            guard let p = f.keypoints.first(where: { $0.name == key }),
                  p.confidence >= 0.65, (0...1).contains(p.x), (0...1).contains(p.y) else { return nil }
            return p.y
        }
        var base = [Double](), spans = [Double]()
        let before = track.frames.filter { abs($0.tMs-lift.tMs) <= 48 }
        guard before.count >= 3, before.first!.tMs < lift.tMs, before.last!.tMs > lift.tMs else { return nil }
        let sides = ["left","right"]
        for key in sides {
            let levels = before.compactMap { point($0,key+"_ankle") }.sorted()
            guard levels.count == before.count, levels.last!-levels.first! < 0.035,
                  let top = point(lift,key+"_shoulder") else { return nil }
            base.append(levels[levels.count/2])
            spans.append(base.last!-top)
        }
        let span = (spans[0]+spans[1])/2
        guard (0.09...0.93).contains(span), abs(spans[1]-spans[0]) < span*0.22,
              abs(base[1]-base[0]) < span*0.17 else { return nil }
        let unavailable: (Double?,Double) = (nil,span)
        let seq = track.frames.filter { $0.tMs >= max(zero-tempo,zero-150) && $0.tMs <= zero+380 }
        guard seq.count >= 5 else { return unavailable }
        var peaks = [(height:Double, time:Int)]()
        for (side,key) in sides.enumerated() {
            let rise = seq.map { point($0,key+"_ankle").map { base[side]-$0 } }
            var samples = [(height:Double, time:Int)]()
            for i in 1..<(seq.count-1) {
                guard let a = rise[i-1], let b = rise[i], let c = rise[i+1],
                      (1...70).contains(seq[i].tMs-seq[i-1].tMs),
                      (1...70).contains(seq[i+1].tMs-seq[i].tMs),
                      max(abs(a-b),abs(b-c)) < span*0.13 else { continue }
                samples.append(([a,b,c].sorted()[1], seq[i].tMs))
            }
            guard let peak = samples.max(by: { $0.height < $1.height }),
                  (zero-80...zero+265).contains(peak.time),
                  (0.025...0.55).contains(peak.height/span),
                  samples.contains(where: { $0.time < peak.time && $0.height < peak.height-span*0.02 }),
                  samples.contains(where: { $0.time > peak.time && $0.height < peak.height-span*0.02 })
            else { return unavailable }
            peaks.append(peak)
        }
        guard abs(peaks[0].height-peaks[1].height) < 0.09*span,
              abs(peaks[0].time-peaks[1].time) <= 100 else { return unavailable }
        return ((peaks[0].height+peaks[1].height)*50,span)
    }

    /// Bilateral ankle displacement from lift to release, not jump height.
    /// Use both ankles in all six source samples, even for a right-handed shooter.
    private static func vertical(_ track: PlayerTrack, _ release: Int, _ tempo: Int?) -> Double? {
        guard let tempo, release >= tempo else { return nil }
        func level(_ ms: Int) -> Double? {
            guard let t = track.frame(at: Double(ms)), abs(t.tMs-ms) <= 35,
                  let i = track.frames.firstIndex(where: { $0.tMs == t.tMs }),
                  i > 0, i+1 < track.frames.count else { return nil }
            let frames = track.frames[(i-1)...(i+1)]
            guard frames.last!.tMs - frames.first!.tMs < tempo,
                  zip(frames, frames.dropFirst()).allSatisfy({ (1...70).contains($1.tMs-$0.tMs) }) else { return nil }
            var values = [Double]()
            for frame in frames {
                let visible = frame.visible
                guard let a = visible["left_ankle"], let b = visible["right_ankle"],
                      [a,b].allSatisfy({ $0.confidence >= 0.65 && (0...1).contains($0.x) && (0...1).contains($0.y) }),
                      abs(a.y-b.y) < 0.075 else { return nil }
                values.append((a.y+b.y)/2)
            }
            let sorted = values.sorted()
            guard sorted[2]-sorted[0] < 0.07 else { return nil }
            return sorted[1]
        }
        guard let lift = level(release-tempo), let atRelease = level(release),
              abs(lift-atRelease) < 0.32 else { return nil }
        return (lift-atRelease)*100
    }

    // Independent of Vision 3D availability. Use the actual frame timestamps.
    static func measure(movie: URL, start: Double, track: PlayerTrack, anchor: Int, tempo: Int?,
                        side: ShootingSide) async throws -> Self {
        guard movie.isFileURL, start.isFinite, start >= 0 else { throw PracticeError.clip }
        var detector = WristFlight(track: track, anchor: anchor, side: side)
        if detector != nil {
            let g = AVAssetImageGenerator(asset: AVURLAsset(url: movie))
            g.appliesPreferredTrackTransform = true
            g.maximumSize = CGSize(width: 1920, height: 1920)
            g.requestedTimeToleranceBefore = .zero
            g.requestedTimeToleranceAfter = .zero
            var previous: Int?
            for i in 0...7 {
                try Task.checkCancellation()
                let t = start + Double(anchor+1)/1000 + Double(i)/30
                guard let sample = try? await g.image(at: CMTime(seconds: t, preferredTimescale: 60000)) else { continue }
                let dt = Int(((sample.actualTime.seconds-start)*1000).rounded())-anchor
                guard dt > (previous ?? -22) else { continue }
                previous = dt
                detector?.observe(sample.image, offsetMS: dt)
            }
        }
        try Task.checkCancellation()
        return Self(track:track, anchor:anchor, tempo:tempo, flight:detector?.result)
    }

    /// Fit velocities to observed centers in a wrist-anchored crop over the first
    /// ~130 ms. Reject isolated orange objects, gaps, reversals and track switches.
    static func fit(_ samples: [BallSample], wrist: CGPoint, torso: Double, aspect: Double,
                    extended: Bool = false) -> Flight? {
        let late = extended && samples.count >= 4
        let startLimit = late ? 0.079 : 0.045
        guard aspect.isFinite, aspect > 0, torso.isFinite, torso > 0,
              samples.count >= 3, let first = samples.first, let last = samples.last,
              (-0.021...startLimit).contains(first.seconds), last.seconds <= (late ? 0.248 : 0.155), first.center.y < wrist.y,
              last.seconds-first.seconds >= 0.055,
              samples.allSatisfy({ (0...1).contains($0.center.x) && (0...1).contains($0.center.y) }),
              hypot(first.center.x-wrist.x,(first.center.y-wrist.y)/aspect) <= (late ? 1.65 : 1.2)*torso else { return nil }
        var gaps = 0
        for (a,b) in zip(samples, samples.dropFirst()) {
            let span = b.seconds-a.seconds
            if span > 0.055 { gaps += 1 }
            guard (0.010...0.078).contains(span), gaps <= (late ? 1 : 0),
                  b.center.y < a.center.y else { return nil }
        }
        let count = Double(samples.count)
        let mean = samples.reduce(0) { $0+$1.seconds }/count
        let denom = samples.reduce(0) { $0+pow($1.seconds-mean,2) }
        guard denom > 1e-6 else { return nil }
        let dx = samples.reduce(0) { $0+($1.seconds-mean)*$1.center.x }/denom
        let dy = -samples.reduce(0) { $0+($1.seconds-mean)*$1.center.y }/denom/aspect
        let speed = hypot(dx,dy)
        guard dy > 0, (0.6...32).contains(speed/torso), abs(dx) > 0.05*speed,
              hypot(last.center.x-wrist.x,(last.center.y-wrist.y)/aspect) > 0.85*torso else { return nil }
        for (a,b) in zip(samples, samples.dropFirst()) {
            let dt = b.seconds-a.seconds
            let residual = hypot((b.center.x-a.center.x)-dx*dt, (b.center.y-a.center.y)/aspect+dy*dt)
            guard residual < min(0.17*torso, 0.47*speed*dt) else { return nil }
        }
        return Flight(angle: atan2(dy,abs(dx))*180 / .pi, widthsPerSecond: speed, samples: samples.count, centers:samples)
    }

    /// Keep an unbroken launch if present. A longer run can survive one
    /// missed detection. No synthetic points and no isolated two-frame fits.
    static func launch(_ observations: [BallSample], wrist: CGPoint, torso: Double, aspect: Double) -> Flight? {
        let points = observations.filter { (-0.021...0.248).contains($0.seconds) }
        guard points.count >= 3, points.count <= 32 else { return nil }
        let early = points.filter { $0.seconds <= 0.155 }
            .drop { $0.center.y >= wrist.y || hypot($0.center.x-wrist.x, ($0.center.y-wrist.y)/aspect) > 1.2*torso }
        if let original = fit(Array(early), wrist:wrist, torso:torso, aspect:aspect) { return original }
        for length in stride(from:points.count, through:3, by:-1) {
            for i in 0...(points.count-length) where points[i].seconds <= 0.079 {
                let run = Array(points[i..<(i+length)])
                if let result = fit(run, wrist:wrist, torso:torso, aspect:aspect, extended:true) { return result }
            }
        }
        return nil
    }
}

/// Reuse the existing court detector on a fixed crop around the shooting wrist.
/// Neither projected 3D hands nor unrelated rim observations supply missing samples.
struct WristFlight {
    private let wrist: CGPoint
    private let torso, aspect: Double
    private var detector = CourtVision()
    private var daylight = CourtVision()
    private var contrast: [BallSample] = []
    private(set) var samples: [BallSample] = []
    var result: ReleaseReadings.Flight? {
        // Never splice detections from different masks into one launch.
        ReleaseReadings.launch(samples, wrist:wrist, torso:torso, aspect:aspect) ??
            ReleaseReadings.launch(contrast, wrist:wrist, torso:torso, aspect:aspect)
    }

    init?(track: PlayerTrack, anchor: Int, side: ShootingSide) {
        guard let w = track.width, let h = track.height, w > 0, h > 0,
              let frame = track.frame(at: Double(anchor)), abs(frame.tMs-anchor) <= 35 else { return nil }
        let joints = frame.visible
        guard let hand = joints[side.key+"_wrist"], let hip = joints[side.key+"_hip"],
              let shoulder = joints[side.key+"_shoulder"],
              [hip, shoulder, hand].allSatisfy({ $0.confidence >= 0.65 && (0...1).contains($0.x) && (0...1).contains($0.y) }),
              hand.y < shoulder.y, hip.y-shoulder.y >= 0.05 else { return nil }
        aspect = Double(w)/Double(h)
        wrist = CGPoint(x: hand.x, y: hand.y)
        torso = hypot(hip.x-shoulder.x,(hip.y-shoulder.y)/aspect)
    }

    mutating func observe(_ image: CGImage, offsetMS: Int) {
        guard (-21...248).contains(offsetMS), image.height > 0,
              abs(Double(image.width)/Double(image.height)-aspect) < 0.015 else { return }
        let w = Double(image.width), h = Double(image.height)
        let unit = torso*w
        let area = CGRect(x: wrist.x*w-3.25*unit, y: wrist.y*h-3.1*unit, width: 6.5*unit, height: 3.7*unit)
            .integral.intersection(CGRect(x: 0, y: 0, width: w, height: h))
        guard area.width > 32, area.height > 32, let crop = image.cropping(to: area) else { return }
        let scale = min(1, 380/area.width)
        let width = Int(area.width*scale), height = Int(area.height*scale)
        guard width > 0, height > 0 else { return }
        var pixels = [UInt32](repeating: 0, count: width*height)
        let drawn = pixels.withUnsafeMutableBytes { buffer -> Bool in
            let flags = CGImageAlphaInfo.noneSkipFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue
            guard let context = CGContext(data: buffer.baseAddress, width: width, height: height, bitsPerComponent: 8,
                                          bytesPerRow: width*4, space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: flags)
            else { return false }
            context.draw(crop, in: CGRect(x: 0, y: 0, width: width, height: height))
            return true
        }
        guard drawn else { return }
        let frame = CourtFrame(width: width, height: height, pixels: pixels)
        let seconds = Double(offsetMS)/1000
        func sample(_ p: CourtPoint) -> BallSample {
            .init(center:.init(x:(area.minX+p.x*area.width)/w, y:(area.minY+p.y*area.height)/h), seconds:seconds)
        }
        if let ball = detector.wristBall(frame,torsoPixels:unit*scale) { samples.append(sample(ball)) }
        if let ball = daylight.wristBall(frame,torsoPixels:unit*scale,saturated:true) { contrast.append(sample(ball)) }
    }
}
