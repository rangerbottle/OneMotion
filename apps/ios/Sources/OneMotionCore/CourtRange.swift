import Foundation
import simd

/// Two independently observed ankles, shifted toward the ground by a small
/// fraction of each visible shin. These are stance estimates, not shoe masks.
struct Stance: Codable, Equatable, Sendable {
    let left, right: CourtPoint
    var midpoint: CourtPoint { .init(x: (left.x + right.x)/2, y: (left.y + right.y)/2) }

    static func read(_ joints: [PoseFrame.Joint]) -> Self? {
        func foot(_ side: String) -> CourtPoint? {
            guard let ankle = joints.first(where: { $0.name == side + "_ankle" }),
                  let knee = joints.first(where: { $0.name == side + "_knee" }),
                  ankle.confidence >= 0.60, knee.confidence >= 0.55,
                  ankle.y - knee.y > 0.012 else { return nil }
            let y = ankle.y + (ankle.y-knee.y)*0.14
            guard (0.005...0.995).contains(ankle.x), (0...0.995).contains(y) else { return nil }
            return .init(x: ankle.x, y: y)
        }
        guard let left = foot("left"), let right = foot("right"),
              hypot(left.x-right.x, left.y-right.y) < 0.35 else { return nil }
        return .init(left: left, right: right)
    }

    func consistent(with b: Self) -> Self? {
        func mean(_ p: CourtPoint, _ q: CourtPoint) -> CourtPoint? {
            guard abs(p.y-q.y) <= 0.012, abs(p.x-q.x) <= 0.025 else { return nil }
            return .init(x: (p.x+q.x)/2, y: (p.y+q.y)/2)
        }
        guard let l = mean(left,b.left), let r = mean(right,b.right) else { return nil }
        return .init(left: l, right: r)
    }
}

extension Attempt {
    func range(on map: CourtCalibration?) -> Int? {
        if let rangeOverride { return rangeOverride == 0 ? nil : rangeOverride }
        if let location { return CourtCalibration.value(at: location, margin: 0) }
        guard let map else { return syncedPoints }
        guard let stance, map.matches(basket, aspect: aspect),
              let left = map.project(stance.left, rim: basket),
              let right = map.project(stance.right, rim: basket) else { return nil }
        // Conservative dead band around both the arc and court boundary.
        let a = CourtCalibration.value(at: left), b = CourtCalibration.value(at: right)
        guard let a, let b else { return nil }
        return min(a,b)
    }
}

extension CourtCalibration {
    /// Signed distance to the union of the arc and straight corner segments.
    /// Same 15 × 14 m half court as HalfCourt. Manual placement on the line is 2.
    static func value(at spot: CourtPoint, margin: Double = 0.26) -> Int? {
        guard inside(spot, margin:margin) else { return nil }
        let gap = arcGap(spot)
        if abs(gap) < margin { return nil }
        return gap > 1e-8 ? 3 : 2
    }

    static func inside(_ point: CourtPoint, margin: Double = 0.26) -> Bool {
        let x = abs(point.x-0.5)*15, y = point.y*14
        return x < 7.5-margin && y > margin && y < 14-margin
    }

    static func arcGap(_ point: CourtPoint) -> Double {
        let x = abs(point.x-0.5)*15
        return max(x - 6.6, hypot(x,point.y*14-1.575) - 6.75)
    }

    func matches(_ observed: Basket?, aspect: Double?) -> Bool {
        if let frameAspect {
            guard let aspect, abs(aspect/frameAspect - 1) < 0.02 else { return false }
        }
        guard let rim else { return true }
        guard let observed else { return false }
        return hypot(rim.center.x-observed.center.x,rim.center.y-observed.center.y) < 0.045 &&
            abs(observed.width-rim.width) < 0.24*rim.width
    }

    /// Forward half of the key homography. Draw the actual projected arc, not
    /// an ellipse centered on the airborne basket.
    var floorMatrix: simd_double3x3? {
        guard corners.count == 4 else { return nil }
        let a = corners[0], b = corners[1], c = corners[2], d = corners[3]
        let x1 = b.x-c.x, x2 = d.x-c.x, x3 = a.x-b.x+c.x-d.x
        let y1 = b.y-c.y, y2 = d.y-c.y, y3 = a.y-b.y+c.y-d.y
        let det = x1*y2-x2*y1
        guard abs(det) > 1e-6 else { return nil }
        let g = (x3*y2-x2*y3)/det, h = (x1*y3-x3*y1)/det
        let origin = SIMD3(a.x,a.y,1.0)
        let x = ((1+g)*SIMD3(b.x,b.y,1.0)-origin)/4.9
        let y = ((1+h)*SIMD3(d.x,d.y,1.0)-origin)/5.8
        return simd_double3x3(columns:(x,y,origin-x*5.05))
    }

    func image(_ x: Double, _ y: Double) -> CourtPoint? {
        guard let floorMatrix else { return nil }
        let p = floorMatrix * SIMD3(x,y,1.0)
        guard p.z > 0.025 else { return nil }
        return .init(x:p.x/p.z,y:p.y/p.z)
    }

    static let arc: [(Double,Double)] = {
        let end = acos(6.6/6.75)
        return [(0.9,0)] + (0...90).map { i in
            let t = Double.pi - end - (Double.pi - 2*end)*Double(i)/90
            return (7.5 + 6.75*cos(t), 1.575 + 6.75*sin(t))
        } + [(14.1,0)]
    }()

    static func guide(_ rim: Basket) -> [CourtPoint] {
        let cx = min(0.65, max(0.35, rim.center.x))
        let y = min(0.68, max(0.45, rim.center.y+0.16))
        return [.init(x: cx-0.126,y: y),.init(x: cx+0.126,y: y),
                .init(x: cx+0.19,y: y+0.16),.init(x: cx-0.19,y: y+0.16)]
    }

    /// Fit a candidate painted lane to *four* tracked stripes. A single stripe,
    /// an occlusion or the default guide never authorizes scoring on its own.
    static func proposal(_ lines: [Stripe], rim: Basket) -> Self? {
        let edges = Array(lines.filter { $0.opacity >= 0.55 }.prefix(7))
        guard edges.count >= 4 else { return nil }
        func intersection(_ a: Stripe, _ b: Stripe) -> CourtPoint? {
            let x = a.end.x-a.start.x, y = a.end.y-a.start.y
            let u = b.end.x-b.start.x, v = b.end.y-b.start.y
            let dx = b.start.x-a.start.x, dy = b.start.y-a.start.y, det = x*v-y*u
            guard abs(det) > 0.13*hypot(x,y)*hypot(u,v) else { return nil }
            let t = (dx*v-dy*u)/det, s = (dx*y-dy*x)/det
            guard (-0.18...1.18).contains(t), (-0.18...1.18).contains(s) else { return nil }
            let p = CourtPoint(x:a.start.x+t*x, y:a.start.y+t*y)
            return p.y > rim.center.y && p.y > 0.36 ? p : nil
        }
        var best: (Self,Double)?
        for i in edges.indices {
            for j in edges.indices where j != i {
                guard let b = intersection(edges[i], edges[j]) else { continue }
                for k in edges.indices where k != i && k != j {
                    guard let c = intersection(edges[j], edges[k]) else { continue }
                    for l in edges.indices where l > j && l != i && l != k {
                        guard let d = intersection(edges[k], edges[l]), let a = intersection(edges[l], edges[i]),
                              let map = Self(corners: a.x < b.x ? [a,b,c,d] : [b,a,d,c],rim: rim),
                              let base = map.image(7.5,1.575), base.y > rim.center.y+0.055,
                              let far = map.image(7.5,8.325), far.y > 0.25, far.y < 1.4 else { continue }
                        let score = abs(base.x-rim.center.x) + 0.2*abs(base.y-rim.center.y-0.27)
                        guard score < 0.09 else { continue }
                        if score < (best?.1 ?? .infinity) { best = (map,score) }
                    }
                }
            }
        }
        return best?.0
    }
}
