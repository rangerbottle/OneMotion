import AVFoundation
import Vision

/// A local playback aid. Never feed model-space or hand-projection points
/// back into measurement, scoring, release detection or reference matching.
struct SpatialShot: Codable, Sendable {
    struct Point: Codable, Equatable, Sendable {
        let x, y, z: Double

        func rotated(yaw: Double, pitch: Double) -> Point {
            let d = z*cos(yaw) - x*sin(yaw)
            return Point(x: x*cos(yaw) + z*sin(yaw),
                         y: y*cos(pitch) - d*sin(pitch),
                         z: y*sin(pitch) + d*cos(pitch))
        }
    }

    struct Frame: Codable, Sendable {
        let ms: Int
        let joints: [String: Point]
        /// Image-plane vectors from the observed wrist, in image pixels.
        /// These have no depth estimate. A missing palm stays missing.
        let palms: [String: CGPoint]
        let handCrop: CGRect?
        /// Detected image points in the wrist crop, never lifted to 3D.
        var handPoints: [String: [String: CGPoint]]?

        func angle(_ a: String, _ b: String, _ c: String) -> Int? {
            guard let start = joints[a], let pivot = joints[b], let end = joints[c] else { return nil }
            let u = SIMD3(start.x-pivot.x,start.y-pivot.y,start.z-pivot.z)
            let v = SIMD3(end.x-pivot.x,end.y-pivot.y,end.z-pivot.z)
            let lengths = sqrt((u*u).sum() * (v*v).sum())
            guard lengths.isFinite, lengths > 0.0001 else { return nil }
            return Int((acos(max(-1, min(1, (u*v).sum()/lengths))) * 180 / .pi).rounded())
        }
    }

    let anchor: Int
    var frames: [Frame]
    var flight: ReleaseReadings.Flight?
    var closest: Int? { frames.indices.min { abs(frames[$0].ms-anchor) < abs(frames[$1].ms-anchor) } }

    // A sparse body track locates the player. Request extra real movie frames
    // only between adjacent track samples, never across a tracking gap.
    static func sampleTimes(track: PlayerTrack, anchor: Int) -> [Int] {
        let times = (-18...12).compactMap { tick -> Int? in
            let t = anchor + Int((Double(tick)*1000/30).rounded())
            guard t >= 0, let frame = nearbyTrack(track, at: t) else { return nil }
            return abs(frame.tMs-t) <= 10 ? frame.tMs : t
        }
        return Set(times).sorted()
    }

    private static func nearbyTrack(_ track: PlayerTrack, at t: Int) -> PoseFrame? {
        if let direct = track.frame(at: Double(t)), abs(direct.tMs-t) <= 20 { return direct }
        guard let a = track.frames.last(where: { $0.tMs <= t }),
              let b = track.frames.first(where: { $0.tMs >= t }),
              b.tMs - a.tMs <= 115, a.visible.count >= 7, b.visible.count >= 7 else { return nil }
        return t-a.tMs <= b.tMs-t ? a : b
    }

    static func extract(_ source: URL, start: Double, track: PlayerTrack, anchor: Int,
                        releaseSide: ShootingSide? = nil) async throws -> Self {
        guard source.isFileURL, start >= 0, start.isFinite else { throw PracticeError.clip }
        guard !VNDetectHumanBodyPose3DRequest.supportedRevisions.isEmpty else {
            throw PracticeError.unavailable("3D pose requires a supported device. You can still inspect the recorded view and step through the shot.")
        }
        let generator = AVAssetImageGenerator(asset: AVURLAsset(url: source))
        generator.appliesPreferredTrackTransform = true
        generator.maximumSize = CGSize(width: 1920, height: 1920)
        // Integer millisecond stamps may round down just before the frame
        // boundary. Decode inside the presentation interval, not its predecessor.
        generator.requestedTimeToleranceBefore = .zero
        generator.requestedTimeToleranceAfter = generator.requestedTimeToleranceBefore
        var result = Self(anchor: anchor, frames: [])
        var flight = releaseSide.flatMap { WristFlight(track: track, anchor: anchor, side: $0) }
        var lastDecoded: Int?
        for ms in sampleTimes(track: track, anchor: anchor) {
            try Task.checkCancellation()
            let time = CMTime(seconds: start + (Double(ms)+1)/1000, preferredTimescale: 60000)
            guard let image = try? await generator.image(at: time) else { continue }
            let actual = (image.actualTime.seconds-start)*1000
            let stamp = Int(actual.rounded())
            guard abs(actual-Double(ms)) <= 21, let frame = nearbyTrack(track, at: stamp),
                  stamp > (lastDecoded ?? -1) else { continue }
            lastDecoded = stamp
            try Task.checkCancellation()
            flight?.observe(image.image, offsetMS: stamp-anchor)
            if let sample = try autoreleasepool(invoking: { try observe(image.image, frame: frame, ms: stamp) }) {
                result.frames.append(sample)
            }
        }
        try Task.checkCancellation()
        guard !result.frames.isEmpty else {
            throw PracticeError.unavailable("3D pose unavailable. Keep the entire player in frame, including both feet.")
        }
        result.flight = flight?.result
        return result
    }

    private static func observe(_ image: CGImage, frame: PoseFrame, ms: Int) throws -> Frame? {
        let w = Double(image.width), h = Double(image.height)
        let visible = frame.visible
        let core = ["left_shoulder","right_shoulder","left_hip","right_hip"].compactMap { visible[$0] }
        guard core.count >= 3, visible.count >= 7 else { return nil }
        var rect = CGRect.null
        for p in visible.values where (0...1).contains(p.x) && (0...1).contains(p.y) {
            rect = rect.union(CGRect(x: p.x*w, y: p.y*h, width: 1, height: 1))
        }
        guard !rect.isNull, rect.height >= 96 else { return nil }
        let pad = rect.height * 0.27
        let area = rect.insetBy(dx: -pad, dy: -pad).integral.intersection(CGRect(x: 0, y: 0, width: w, height: h))
        guard let crop = image.cropping(to: area) else { return nil }
        let request = VNDetectHumanBodyPose3DRequest()
        try VNImageRequestHandler(cgImage: crop).perform([request])
        // Reject a track switch if a second player crosses the crop.
        guard let bodies = request.results, bodies.count == 1, let body = bodies.first,
              let hip = try? body.pointInImage(.root), let neck = try? body.pointInImage(.centerShoulder) else { return nil }
        func matches(_ p: VNPoint, _ key: String) -> Bool {
            let joints = core.filter { $0.name.hasSuffix(key) }
            guard !joints.isEmpty else { return false }
            let cx = joints.reduce(0.0) { $0+$1.x } * w / Double(joints.count)
            let cy = joints.reduce(0.0) { $0+$1.y } * h / Double(joints.count)
            return hypot(area.minX + p.x*area.width - cx, area.maxY - p.y*area.height - cy) < 0.19*rect.height
        }
        guard matches(hip, "_hip"), matches(neck, "_shoulder") else { return nil }
        let names: [(String,VNHumanBodyPose3DObservation.JointName)] = [
            ("root",.root), ("spine",.spine), ("neck",.centerShoulder), ("head",.centerHead), ("crown",.topHead),
            ("leftShoulder",.leftShoulder), ("leftElbow",.leftElbow), ("leftWrist",.leftWrist),
            ("rightShoulder",.rightShoulder), ("rightElbow",.rightElbow), ("rightWrist",.rightWrist),
            ("leftHip",.leftHip), ("leftKnee",.leftKnee), ("leftAnkle",.leftAnkle),
            ("rightHip",.rightHip), ("rightKnee",.rightKnee), ("rightAnkle",.rightAnkle)
        ]
        var points = [String: Point]()
        for (name,key) in names {
            guard let joint = try? body.recognizedPoint(key) else { continue }
            let v = joint.position.columns.3
            guard v.x.isFinite, v.y.isFinite, v.z.isFinite else { continue }
            points[name] = .init(x: Double(v.x), y: Double(v.y), z: Double(v.z))
        }
        guard points.count >= 12, points["root"] != nil, points["neck"] != nil else { return nil }
        // Use measured 2D wrists on the corresponding frame. For extra
        // source frames project this frame's Vision wrists, using the
        // neighbouring body sample only to reject identity switches.
        let wrists = ShootingSide.allCases.compactMap { side -> PoseFrame.Joint? in
            let key = side.key + "_wrist"
            guard let ref = visible[key], ref.confidence >= 0.60,
                  (0...1).contains(ref.x), (0...1).contains(ref.y) else { return nil }
            if abs(frame.tMs-ms) <= 12 { return ref }
            guard let p = try? body.pointInImage(side == .left ? .leftWrist : .rightWrist) else { return nil }
            let x = area.minX + p.x*area.width, y = area.maxY - p.y*area.height
            guard (0...w).contains(x), (0...h).contains(y),
                  hypot(x-ref.x*w,y-ref.y*h) < 0.20*rect.height else { return nil }
            return .init(name: key, x: x/w, y: y/h, confidence: ref.confidence)
        }
        let box = wrists.reduce(CGRect.null) { box, p in
            box.union(CGRect(x: p.x*w, y: p.y*h, width: 1, height: 1))
        }
        // Keep original image evidence even when no individual knuckles
        // resolve. Only store the crop coordinates in the in-memory frame.
        let margin = max(38.0, rect.height * 0.17)
        let detail = box.isNull ? nil : box.insetBy(dx: -margin, dy: -margin).integral
            .intersection(CGRect(x: 0, y: 0, width: w, height: h))
        let normalized = detail.map { CGRect(x: $0.minX/w, y: $0.minY/h, width: $0.width/w, height: $0.height/h) }
        var palms = [String: CGPoint]()
        var handPoints = [String: [String: CGPoint]]()
        let match = PoseFrame(tMs: ms, keypoints: wrists)
        for hand in HandReview.detect(image, frame: match, region: detail) {
            guard let detail, let knuckle = hand.knuckle, points[hand.side.key+"Wrist"] != nil else { continue }
            let v = CGPoint(x: knuckle.x-hand.wrist.x, y: knuckle.y-hand.wrist.y)
            guard hypot(v.x,v.y) >= 4 else { continue }
            palms[hand.side.key] = v
            let landmarks: [String: CGPoint?] = ["wrist": hand.wrist, "knuckle": knuckle, "thumb": hand.thumb,
                                                  "index": hand.index, "middle": hand.middle, "little": hand.little]
            handPoints[hand.side.key] = landmarks.compactMapValues { p -> CGPoint? in
                guard let p, detail.contains(p) else { return nil }
                return CGPoint(x: (p.x-detail.minX)/detail.width, y: (p.y-detail.minY)/detail.height)
            }
        }
        return .init(ms: ms, joints: points, palms: palms, handCrop: normalized,
                     handPoints: handPoints.isEmpty ? nil : handPoints)
    }
}
