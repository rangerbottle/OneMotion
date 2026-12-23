import simd

/// A stylised, joint-driven display mesh. Radii describe the illustration
/// only. Nothing here estimates body dimensions or adds joints to a frame.
enum PoseSurface {
    typealias V = SIMD3<Double>
    typealias Profile = [(t: Double, radius: Double)]
    struct Face {
        let a, b, c, d: V
        let key: String
        let light, depth: Double
    }

    // Longitudinal location and radius along each observed segment.
    private static let thigh: Profile = [(0,0.054),(0.14,0.082),(0.37,0.079),(0.77,0.055),(1,0.043)]
    private static let calf: Profile = [(0,0.043),(0.22,0.056),(0.38,0.054),(0.78,0.031),(1,0.026)]
    private static let upper: Profile = [(0,0.04),(0.13,0.055),(0.5,0.048),(0.8,0.04),(1,0.032)]
    private static let lower: Profile = [(0,0.031),(0.18,0.042),(0.38,0.04),(0.82,0.026),(1,0.021)]
    private static let head: Profile = [(-0.93,0.012),(-0.69,0.056),(-0.23,0.079),
                                        (0.35,0.083),(0.73,0.065),(0.94,0.034),(1,0)]
    private static let ring = (0...16).map { i in
        let angle = Double(i) * .pi / 8
        return (cos(angle), sin(angle))
    }

    private static let fingers: [(String,Double,Double,Double,Double)] = [
        ("Thumb",-0.026,-0.081,0.115,0.014), ("Index",-0.034,-0.055,0.184,0.011),
        ("Middle",-0.011,-0.013,0.197,0.011), ("Ring",0.012,0.027,0.181,0.010),
        ("Little",0.034,0.060,0.153,0.009)
    ]

    static func faces(_ points: [String: SpatialShot.Point], hand: V? = nil, shooting: String = "") -> [Face] {
        var joints = points.mapValues { V($0.x, $0.y, $0.z) }
        var faces = [Face]()
        faces.reserveCapacity(1200)
        let light = V(-0.48, 0.62, 0.62)
        func surface(_ a: String, _ b: String, _ shape: Profile, axis: V? = nil, ratio: Double = 1) {
            guard let start = joints[a], let end = joints[b] else { return }
            let line = end-start
            guard simd_length_squared(line) > 1e-7 else { return }
            let direction = simd_normalize(line)
            let across = axis ?? (abs(direction.x) < 0.9 ? V(1,0,0) : V(0,0,1))
            let normal = simd_cross(direction,across)
            guard simd_length_squared(normal) > 1e-7 else { return }
            let y = simd_normalize(normal)
            let x = simd_cross(y,direction)
            let offsets = ring.map { x * $0.0 + y * ($0.1 * ratio) }
            var previous: [V] = []
            for (t,r) in shape {
                let center = start + line*t
                let section = offsets.map { center + $0*r }
                if !previous.isEmpty {
                    for i in 0..<(section.count-1) {
                        let p = previous[i], q = previous[i+1], s = section[i+1], u = section[i]
                        let n = simd_cross(s-p, u-q)
                        let middle = (p+q+s+u)*0.25
                        guard simd_dot(n, V(0,0,5)-middle) > 0 else { continue }
                        let normal = simd_normalize(n)
                        let diffuse = max(0, simd_dot(normal,light))
                        let shine = pow(max(0,simd_dot(normal, V(-0.26,0.34,0.90))), 18)
                        faces.append(.init(a: p, b: q, c: s, d: u, key: b,
                                           light: 0.46 + 0.57*diffuse + 0.26*shine, depth: middle.z))
                    }
                }
                previous = section
            }
        }
        if let l = joints["leftHip"], let r = joints["rightHip"] {
            let width = min(0.20, simd_distance(l,r)*0.56)
            surface("root","spine",[(-0.26,0.015),(-0.11,width*0.83),(0.06,width),
                                     (0.55,width*0.82),(1,0.126)], axis: l-r, ratio: 0.67)
        }
        if let l = joints["leftShoulder"], let r = joints["rightShoulder"] {
            let width = min(0.235, simd_distance(l,r)*0.54)
            surface("spine","neck",[(0,0.126),(0.34,width*0.85),(0.75,width),(0.96,width),
                                    (1.08,width*0.78),(1.17,0.054)], axis: l-r, ratio: 0.62)
        }
        surface("neck","head",[(0,0.058),(0.74,0.047),(1,0.043)])
        surface("head","crown",head,ratio: 1.09)
        for key in ["left","right"] {
            surface(key+"Hip", key+"Knee", thigh)
            surface(key+"Knee", key+"Ankle", calf)
            surface(key+"Shoulder", key+"Elbow", upper)
            surface(key+"Elbow", key+"Wrist", lower)

            // Display-only open hand. No finger or palm depth is inferred.
            let wrist = key+"Wrist"
            guard let w = joints[wrist], let e = joints[key+"Elbow"],
                  simd_distance_squared(w,e) > 1e-7 else { continue }
            let d = key == shooting ? hand ?? simd_normalize(w-e) : simd_normalize(w-e)
            var lateral = V(1,0,0)
            if let l = joints["leftShoulder"], let r = joints["rightShoulder"] { lateral = l-r }
            if simd_length_squared(simd_cross(d,lateral)) < 1e-5 {
                lateral = abs(d.y) < 0.9 ? V(0,1,0) : V(0,0,1)
            }
            let normal = simd_normalize(simd_cross(lateral,d))
            let across = simd_cross(d,normal) * (key == "left" ? 1.0 : -1.0)
            func point(_ length: Double, _ spread: Double, _ bend: Double) -> V {
                w + d*length + across*spread + normal*bend
            }
            let palm = key+"Palm"
            joints[palm] = point(0.106,0,0.004)
            surface(wrist,palm,[(0,0.022),(0.38,0.042),(0.78,0.051),(0.94,0.046),(1,0.028)],
                    axis: across, ratio: 0.44)
            for (name, base, spread, length, radius) in fingers {
                let a = key+name+"Base", b = key+name+"Bend", c = key+name+"Tip"
                let start = name == "Thumb" ? 0.036 : 0.088
                joints[a] = point(start,base,0.004)
                joints[b] = point(start+(length-start)*0.56, base+(spread-base)*0.66, 0.009)
                joints[c] = point(length,spread, name == "Thumb" ? 0.032 : 0.021)
                surface(a,b,[(0,radius*1.08),(1.06,radius*0.91)])
                surface(b,c,[(-0.06,radius*0.91),(0.8,radius*0.76),(0.96,radius*0.52),(1,0)])
            }
        }
        return faces
    }
}
