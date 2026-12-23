import Foundation
import simd

/// Compact, image-space evidence. The ground sample precedes takeoff, while
/// the reference span is measured in the extended posture near release.
struct ScaleSupport: Codable, Sendable {
    let ground: CourtPoint
    let baselineMS: Int
    let aspect, shoulderSpanH: Double

    init?(track: PlayerTrack, release: Int, tempo: Int?) {
        guard let w = track.width, let h = track.height, w > 0, h > 0 else { return nil }
        aspect = Double(w)/Double(h)
        var feet = [(time:Int, stance:Stance)](), spans = [Double]()
        for frame in track.frames {
            let t = release-frame.tMs
            if (175...590).contains(t), let stance = Stance.read(frame.keypoints) {
                feet.append((t,stance))
            }
            guard (-220...115).contains(t) else { continue }
            let joints = frame.visible
            let spansHere = ["left","right"].compactMap { key -> Double? in
                guard let a = joints[key+"_ankle"], let b = joints[key+"_shoulder"],
                      min(a.confidence,b.confidence) >= 0.65, a.y <= 1, b.y >= 0,
                      (0.10...0.92).contains(a.y-b.y) else { return nil }
                return a.y-b.y
            }
            if spansHere.count == 2, abs(spansHere[0]-spansHere[1]) < 0.20*spansHere[0] {
                spans.append((spansHere[0]+spansHere[1])/2)
            }
        }
        guard spans.count >= 4, feet.count >= 3 else { return nil }
        spans.sort()
        let span = spans[(spans.count-1)*4/5]
        let middle = feet.indices.dropFirst().dropLast().sorted {
            abs(feet[$0].time-(tempo ?? 340)) < abs(feet[$1].time-(tempo ?? 340))
        }
        for i in middle {
            let a = feet[i-1], b = feet[i], c = feet[i+1]
            guard (1...70).contains(a.time-b.time), (1...70).contains(b.time-c.time),
                  let pair = a.stance.consistent(with:c.stance),
                  let still = pair.consistent(with:b.stance),
                  abs(still.left.y-still.right.y) < 0.17*span else { continue }
            ground = still.midpoint
            baselineMS = b.time
            shoulderSpanH = span
            return
        }
        return nil
    }
}

struct ShotMetric: Codable, Sendable {
    var verticalCM: Double?
    var speedMPS: Double?
    var angle: Double?
    var issue: String?
}


/// Single-camera metric estimates. Extend the painted-lane homography with
/// a vertical column through the measured rim. The player's stance and rim
/// foot then define the vertical plane of the shot.
private struct ShotPlane {
    typealias V = SIMD3<Double>
    let start, up, forward: V
    let correction, aspect, distance: Double

    // Assume square pixels and a centered principal point. The two metric
    // ground columns should be orthogonal and have equal length. Solve both
    // constraints for f² by least squares, in units of frame height.
    static func tilt(_ m: simd_double3x3, _ aspect: Double) -> Double? {
        func center(_ a: V) -> SIMD2<Double> { .init((a.x-0.5*a.z)*aspect,a.y-0.5*a.z) }
        let u = center(m[0]), v = center(m[1]), g = m[0].z, h = m[1].z
        let c = SIMD2(g*h,(g*g-h*h)/2)
        let residual = SIMD2(simd_dot(u,v),(simd_length_squared(u)-simd_length_squared(v))/2)
        guard simd_length_squared(c) > 1e-15 else { return nil }
        let f2 = -simd_dot(c,residual)/simd_length_squared(c)
        guard (0.08...36).contains(f2) else { return nil }
        let a = V(u/sqrt(f2),g), b = V(v/sqrt(f2),h)
        let la = simd_length(a), lb = simd_length(b)
        guard (0.72...1.38).contains(la/lb), abs(simd_dot(a,b)) < 0.25*la*lb else { return nil }
        let normal = simd_normalize(simd_cross(a,b))
        guard abs(normal.y) > 0.8 else { return nil }
        return (normal.y < 0 ? 1 : -1) * normal.z * (la+lb)/2
    }

    init?(map: CourtCalibration, rim: Basket, body: ScaleSupport, height: Double, hoop: Double) {
        guard let m = map.floorMatrix, map.matches(rim, aspect:body.aspect),
              let spot = map.project(body.ground, rim:rim),
              let q = Self.tilt(m,body.aspect) else { return nil }
        let floor = m * V(7.5,1.575,1)
        let s = m * V(spot.x*15,spot.y*14,1)
        let r = V(rim.center.x,rim.center.y,1)
        let z = (r*(floor.z+hoop*q)-floor)/hoop
        let head = s+height*z
        let sky = floor.y/floor.z-r.y
        guard min(floor.z,s.z,head.z) > 0.025, sky > 0.055,
              abs(floor.x/floor.z-r.x)*body.aspect < sky*0.32,
              abs(q)*hoop < 0.30*s.z else { return nil }
        let projected = s.y/s.z-head.y/head.z
        // Extended shoulders to ankles approximate 76% of stature. This is
        // a scale check and a partial local correction, never a joint fill.
        let ratio = 0.76*projected/body.shoulderSpanH
        guard (0.76...1.27).contains(ratio) else { return nil }
        correction = (1+ratio)/2
        start = s
        up = z
        aspect = body.aspect
        distance = hypot(15*spot.x-7.5,14*spot.y-1.575)
        forward = (floor-s)/max(0.01,distance)
    }

    func rise(_ percent: Double) -> Double? {
        let y = start.y/start.z-percent/100
        let height = (start.y-start.z*y)/(y*up.z-up.y)*correction
        return (0.005...1.1).contains(height) ? 100*height : nil
    }

    func velocity(_ points: [BallSample], stature: Double, hoop: Double, contact: Double?) -> (speed:Double, angle:Double)? {
        guard (3...32).contains(points.count), let first = points.first, let last = points.last,
              first.seconds >= -0.021, first.seconds <= 0.079, last.seconds <= 0.248,
              last.seconds-first.seconds >= 0.055, distance > 1,
              zip(points,points.dropFirst()).allSatisfy({ (0.01...0.078).contains($1.seconds-$0.seconds) })
        else { return nil }
        let plane = simd_double3x3(columns:(forward,up,start))
        // Reject views nearly down the shot line. A tiny image error would
        // become an unbounded depth or velocity estimate.
        let parallelScale = abs(simd_determinant(plane))*aspect/start.z
        let vertical = up.y-start.y/start.z*up.z
        guard parallelScale > 0.26*vertical*vertical else { return nil }
        let inverse = plane.inverse
        var path = [(Double,SIMD2<Double>)]()
        for sample in points {
            let t = sample.seconds, p = sample.center
            let world = inverse * V(p.x,p.y,1)
            guard world.z > 0, (0...1).contains(p.x), (0...1).contains(p.y) else { return nil }
            let value = SIMD2(world.x,world.y)/world.z*correction
            // Fit release velocity, rather than velocity at the midpoint.
            path.append((t, value+SIMD2(0,4.905*t*t)))
        }
        let count = Double(path.count)
        let mean = path.reduce(0) { $0+$1.0 }/count
        let center = path.reduce(SIMD2<Double>.zero) { $0+$1.1 }/count
        let denom = path.reduce(0) { $0+pow($1.0-mean,2) }
        guard denom > 1e-6 else { return nil }
        var slope = SIMD2<Double>.zero
        for (t,p) in path { slope += (p-center)*(t-mean)/denom }
        let origin = center-slope*mean, speed = simd_length(slope)
        let angle = atan2(slope.y,slope.x)*180 / .pi
        guard (-0.45...1.65).contains(origin.x), (0.84...1.85).contains(origin.y/stature),
              (2.0...14.0).contains(speed), (18...79).contains(angle),
              path.allSatisfy({ simd_length($0.1-origin-slope*$0.0) < 0.085 }) else { return nil }
        // Hold the independent rim timestamp out of the fit. Discard gross
        // contradictions for both hits and misses. Never force a rim crossing.
        if let t = contact {
            let delta = origin+slope*t-SIMD2(distance,hoop+4.905*t*t)
            guard (0.25...2.2).contains(t), simd_length(delta) < 1.6 else { return nil }
        }
        return (speed,angle)
    }
}

extension ReleaseReadings {
    func calibrated(map: CourtCalibration?, rim: Basket?, heightCM: Int, hoopCM: Int, contact: Double? = nil) -> Self {
        var copy = self
        copy.metric = estimate(map:map, rim:rim, heightCM:heightCM, hoopCM:hoopCM, contact:contact)
        return copy
    }

    func estimate(map: CourtCalibration?, rim: Basket?, heightCM: Int, hoopCM: Int, contact: Double? = nil) -> ShotMetric {
        guard (90...250).contains(heightCM), (150...350).contains(hoopCM) else { return .init(issue:"height") }
        guard let map, let rim else { return .init(issue:"court") }
        guard let support else { return .init(issue:"stance") }
        let height = Double(heightCM)/100
        guard let plane = ShotPlane(map:map, rim:rim, body:support, height:height, hoop:Double(hoopCM)/100)
        else { return .init(issue:"geometry") }
        let cm = peakPercent.flatMap(plane.rise)
        let velocity = flight?.centers.flatMap { plane.velocity($0,stature:height,hoop:Double(hoopCM)/100,contact:contact) }
        var metric = ShotMetric(verticalCM:cm, speedMPS:velocity?.speed, angle:velocity?.angle)
        if cm == nil { metric.issue = "ankles" }
        else if velocity == nil { metric.issue = flight == nil ? "ball" : "plane" }
        else if tempo == nil { metric.issue = "tempo" }
        return metric
    }
}
