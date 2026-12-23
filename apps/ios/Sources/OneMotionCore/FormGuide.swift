import Foundation
import simd

/// A private reference can drive a neutral, fixed-length figure. Nothing in
/// this display type is a detection or an input to scoring or shot coaching.
struct FormGuide: Encodable, Sendable {
    typealias V = SIMD3<Double>
    static let keys = ("root spine neck head crown leftShoulder leftElbow leftWrist " +
                       "rightShoulder rightElbow rightWrist leftHip leftKnee leftAnkle rightHip rightKnee rightAnkle")
        .split(separator: " ").map(String.init)
    static let ground = -1.04
    static let practiceMS = 400  // display clock only, reference movie rate unverified
    static let nominalRise = 0.15
    static let limit = 0.055

    struct Sample: Encodable, Sendable {
        let dt: Int
        let points: [V]
        let hand: V
        let ball: V?
        let direction: V?

        var pose: SpatialShot.Frame {
            let joints = Dictionary(uniqueKeysWithValues: zip(FormGuide.keys,points).map {
                ($0, SpatialShot.Point(x:$1.x, y:$1.y, z:$1.z))
            })
            return .init(ms:dt, joints:joints, palms:[:], handCrop:nil)
        }
    }

    let base, tuned: [Sample]
    let side: String
    let readings: ReleaseReadings?
    let tempo: Int?
    let riseShift: Double
    var isPersonal: Bool { tempo != nil || readings?.peakPercent != nil || readings?.flight != nil }

    init?(reference: ReferenceFilm, readings: ReleaseReadings?, tempo input: Int?, side: ShootingSide) {
        guard let lift = reference.anchor("lift"), let release = reference.anchor("release"),
              let finish = reference.anchor("follow_through"), lift < release, release < finish,
              let angles = reference.releaseAngles,
              let arm = angles.matchingSide(reference.track, time:Int((release*1000).rounded())),
              let profile = Profile(track:reference.track, start:lift, release:release,
                                    finish:min(release+0.34,finish), arm:arm) else { return nil }
        let tempo = (input ?? readings?.tempo).flatMap { ReleaseGauge.valid.contains($0) ? $0 : nil }
        let shift = readings?.jumpRatio.map { Self.limit*tanh(($0-0.18)*6) } ?? 0
        self.tempo = tempo
        self.readings = readings
        self.side = side.key
        riseShift = shift
        base = profile.sequence(ms:Self.practiceMS, rise:Self.nominalRise, side:side, readings:nil)
        tuned = profile.sequence(ms:tempo ?? Self.practiceMS, rise:Self.nominalRise+shift,
                                 side:side, readings:readings)
    }

    /// Retain only the observed side-view directions, never the source's
    /// changing camera scale. Widths and transverse stance are schematic.
    private struct Profile {
        let angles: [[Double]]
        let times: [Double]
        let start, release, finish: Double

        init?(track: PlayerTrack, start: Double, release: Double, finish: Double, arm: ShootingSide) {
            guard let w = track.width, let h = track.height, w > 0, h > 0,
                  release-start >= 0.12, finish-release >= 0.12 else { return nil }
            let frames = track.frames.filter { (start-0.045...finish+0.045).contains(Double($0.tMs)/1000) }
            guard let first = frames.first, let last = frames.last,
                  Double(first.tMs)/1000 <= start, Double(last.tMs)/1000 >= finish,
                  frames.count >= 9, zip(frames,frames.dropFirst()).allSatisfy({ (1...70).contains($1.tMs-$0.tMs) })
            else { return nil }
            var raw = [[Double]]()
            for f in frames {
                let joints = f.visible
                var row = [Double]()
                for key in [arm.key,arm.opposite.key] {
                    for (from,to) in [("hip","shoulder"),("shoulder","elbow"),("elbow","wrist"),
                                      ("hip","knee"),("knee","ankle")] {
                        guard let a = joints[key+"_"+from], let b = joints[key+"_"+to],
                              [a,b].allSatisfy({$0.confidence >= 0.6 && (0...1).contains($0.x) && (0...1).contains($0.y)})
                        else { return nil }
                        let x = (a.x-b.x)*Double(w), y = (a.y-b.y)*Double(h)
                        guard hypot(x,y) > Double(h)*0.018 else { return nil }
                        row.append(atan2(y,x))
                    }
                }
                raw.append(row)
            }
            // Reflect a right-facing source once. Smooth circular directions,
            // not joint positions, so the bones cannot change length.
            guard let near = frames.indices.min(by: { abs(Double(frames[$0].tMs)/1000-release) <
                abs(Double(frames[$1].tMs)/1000-release) }) else { return nil }
            let facing = cos(raw[near][2]) < 0 ? -1.0 : 1.0
            var filtered = [[Double]]()
            for i in raw.indices {
                var row = [Double]()
                for k in raw[i].indices {
                    var x = 0.0, y = 0.0
                    for j in max(0,i-2)...min(raw.count-1,i+2) {
                        let weight = [6.0,4,1][abs(j-i)]
                        x += weight*cos(raw[j][k])*facing
                        y += weight*sin(raw[j][k])
                    }
                    guard hypot(x,y)>1 else { return nil }
                    row.append(atan2(y,x))
                }
                filtered.append(row)
            }
            angles = filtered
            times = frames.map { Double($0.tMs)/1000 }
            self.start = start
            self.release = release
            self.finish = finish
        }

        func sequence(ms: Int, rise: Double, side: ShootingSide, readings: ReleaseReadings?) -> [Sample] {
            // The pose at a given phase is identical in both modes. Only
            // the clock, a rigid vertical translation and the ball can change.
            var result = [Sample]()
            var origin = V.zero
            for tick in -30...22 {
                let u = Double(tick) / (tick <= 0 ? 30 : 22)
                let time = release + u*(tick <= 0 ? release-start : finish-release)
                let dt = Int((u*(tick <= 0 ? Double(ms) : 340)).rounded())
                let a = at(time)
                func bone(_ theta: Double, _ length: Double, _ z: Double = 0) -> V {
                    let r = sqrt(length*length-z*z)
                    return V(r*cos(theta),r*sin(theta),z)
                }
                var points = [V](repeating:.zero,count:17)
                let tilt = atan2(sin(a[0])+sin(a[5]),cos(a[0])+cos(a[5]))
                points[1] = bone(tilt,0.265)
                points[2] = bone(tilt,0.55)
                points[3] = points[2] + V(0.045,0.135,0)
                points[4] = points[3] + V(0,0.118,0)
                for i in 0...1 {
                    let k = i*5
                    let left = (i == 0) == (side == .left)
                    let shoulder = left ? 5 : 8, hip = left ? 11 : 14
                    let z = left ? -1.0 : 1.0
                    points[hip] = V(0,0,z*0.106)
                    points[hip+1] = points[hip] + bone(a[k+3],0.447,z*0.021)
                    points[hip+2] = points[hip+1] + bone(a[k+4],0.434,z*0.009)
                    points[shoulder] = points[2] + V(0,-0.024,z*0.182)
                    points[shoulder+1] = points[shoulder] + bone(a[k+1],0.303,z*0.014)
                    points[shoulder+2] = points[shoulder+1] + bone(a[k+2],0.271,-z*0.091)
                }
                let foot = min(points[13].y,points[16].y)
                // A single smooth takeoff, apex and landing on a stationary floor.
                let phase = max(0,min(1,(u+0.27)/1.18))
                let height = rise*4*phase*(1-phase)
                let translation = V(-0.11+0.10*phase,FormGuide.ground-foot+height,0)
                points = points.map { $0+translation }
                let wrist = side == .left ? 7 : 10
                let flick = max(0,min(1,(u+0.055)/0.31))
                let curl = flick*flick*(3-2*flick)
                let hand = bone(a[2]+0.17-1.71*curl,1)
                let held = points[wrist]+hand*0.135+V(0.016,0.101,side == .left ? 0.08 : -0.08)
                var ball: V? = tick <= 0 ? held : nil
                if tick == 0 { origin = held }
                var direction: V?
                if let flight = readings?.flight, (0...155).contains(dt) {
                    let angle = (readings?.metric?.angle ?? flight.angle) * .pi/180
                    let axis = V(cos(angle),sin(angle),0)
                    direction = axis
                    if let speed = readings?.metric?.speedMPS {
                        let t = Double(dt)/1000
                        ball = origin+axis*(speed*t)-V(0,4.905*t*t,0)
                    } else if let span = readings?.spanW, span > 0 {
                        let t = Double(dt)/1000
                        // Only the short observed launch interval. Do not extrapolate a make.
                        let speed = min(12,flight.widthsPerSecond/span*1.5)
                        ball = origin+axis*(speed*t)
                    }
                }
                result.append(Sample(dt:dt,points:points,hand:hand,ball:ball,direction:direction))
            }
            return result
        }

        func at(_ t: Double) -> [Double] {
            let i = max(1,times.firstIndex(where: { $0 >= t }) ?? times.count-1)
            let u = max(0,min(1,(t-times[i-1])/(times[i]-times[i-1])))
            return zip(angles[i-1],angles[i]).map { a,b in a + u*atan2(sin(b-a),cos(b-a)) }
        }
    }
}
