import AVFoundation
import CoreImage

/// A single, local observation. No server report, template score or network
/// client is constructed for an on-device review.
struct LocalShot: Sendable {
    let track: PlayerTrack
    let coach: ShotCoach
    let origin: Double
    let source: ShotCoach.Source

    @available(macOS 26, *)
    static func analyze(_ url: URL, window: ShotWindow? = nil, attempt: Attempt? = nil,
                        modelURL: URL? = DevicePose.bundled) async throws -> LocalShot {
        do {
            return try await read(url, window: window, attempt: attempt, modelURL: modelURL)
        } catch PoseModel.Failure.inference {
            try Task.checkCancellation()
            return try await read(url, window: window, attempt: attempt, modelURL: nil)
        }
    }

    @available(macOS 26, *)
    private static func read(_ url: URL, window: ShotWindow?, attempt: Attempt?, modelURL: URL?) async throws -> LocalShot {
        guard url.isFileURL else { throw PracticeError.clip }
        if window == nil {
            let seconds = try await AVURLAsset(url: url).load(.duration).seconds
            guard seconds.isFinite, seconds > 0, seconds <= Double(ClipLimits.seconds) + 0.001 else {
                throw PracticeError.clip
            }
        }
        var frames = [PoseFrame]()
        var size = CGSize.zero
        var tracker = CourtVision()
        var contacts = [Attempt]()
        let detector = DevicePose(modelURL: modelURL)
        try await CourtReader.read(url, window: window) { sample, transform, seconds in
            try Task.checkCancellation()
            guard frames.count < 385, seconds < 12.001 else { throw PracticeError.clip }
            guard case let .pixelBuffer(pixel) = sample.content else { return }
            let time = Int((seconds * 1000).rounded())
            let points = try pixel.withUnsafeBuffer { buffer in
                try autoreleasepool {
                    let bounds = CGRect(x: 0, y: 0, width: CVPixelBufferGetWidth(buffer),
                                        height: CVPixelBufferGetHeight(buffer)).applying(transform).standardized
                    guard bounds.width >= 1, bounds.height >= 1, bounds.width * bounds.height <= 3840*2160 else {
                        throw PracticeError.clip
                    }
                    size = bounds.size
                    if attempt == nil, let frame = CourtFrame(buffer: buffer, transform: transform),
                       let contact = tracker.inspect(frame, at: seconds).event { contacts.append(contact) }
                    let orientation = try imageOrientation(transform)
                    return try detector.detect(CIImage(cvPixelBuffer: buffer).oriented(orientation))
                }
            }
            frames.append(PoseFrame(tMs: time, keypoints: points))
        }
        try Task.checkCancellation()
        guard frames.filter({ $0.visible.count >= 5 }).count >= 5 else {
            throw PracticeError.unavailable("No clear pose. Keep one player in view from feet to fingertips.")
        }
        let gaps = zip(frames, frames.dropFirst()).map { $1.tMs - $0.tMs }.sorted()
        let fps = 1000.0 / Double(max(1, gaps[gaps.count / 2]))
        let track = PlayerTrack(frames: frames, fps: fps, width: Int(size.width), height: Int(size.height))
        let origin = window?.start ?? 0
        let eventOrigin = attempt == nil ? 0 : origin
        let shot = attempt ?? (contacts.count == 1 ? contacts.first : nil)
        let contact = shot.flatMap { $0.path.isEmpty ? nil : Int((($0.seconds - eventOrigin) * 1000).rounded()) }
        let pose = contacts.count <= 1 ? release(in: track, contact: contact, source: detector.source) : nil
        let flight = shot.flatMap {
            ShotCoach.flightAnchor(shot: $0, start: eventOrigin, track: track, poseMS: pose, source: detector.source)
        }
        var coach = ShotCoach(track: track, releaseMS: pose, flightMS: flight, contactMS: contact, source: detector.source)
        if coach.release == nil, let attempt {
            let contact = Int(((attempt.seconds-origin)*1000).rounded())
            if let anchor = try await confirmedRelease(url, start:origin, track:track, contact:contact) {
                coach = ShotCoach(track:track, releaseMS:anchor, flightMS:anchor, contactMS:contact, source:detector.source)
            }
        }
        return LocalShot(track: track, coach: coach, origin: origin, source: detector.source)
    }

    /// A compact lift may never satisfy the full extension detector. Search
    /// only before a known rim event. Accept a shorter wrist rise only when
    /// the video independently shows a departing ball at that wrist.
    static func confirmedRelease(_ movie: URL, start: Double, track: PlayerTrack,
                                 contact: Int, side: ShootingSide = .right) async throws -> Int? {
        var candidates = [(ms:Int, y:Double, scale:Double)]()
        var run = [(ms:Int, y:Double)]()
        for frame in track.frames where (250...1850).contains(contact-frame.tMs) {
            let joints = frame.visible, t = frame.tMs
            guard let a = joints[side.key+"_wrist"], let b = joints[side.key+"_shoulder"],
                  let c = joints[side.key+"_hip"], min(a.confidence,b.confidence,c.confidence) >= 0.65,
                  c.y-b.y > 0.05 else { continue }
            let scale = c.y-b.y
            if let prev = run.last, t-prev.ms > 85 { run.removeAll() }
            run.append((t,a.y))
            run.removeAll { t-$0.ms > 390 }
            guard run.count >= 5, b.y-a.y > 0.29*scale,
                  run.contains(where: { t-$0.ms >= 105 && $0.y-a.y > 0.64*scale }) else { continue }
            candidates.append((t,a.y,scale))
        }
        guard candidates.count >= 2, let top = candidates.min(by:{ $0.y < $1.y }),
              candidates.allSatisfy({ abs($0.ms-top.ms) < 420 }),
              let best = candidates.first(where:{ $0.y-top.y < 0.14*top.scale }) else { return nil }
        let observed = try await ReleaseReadings.measure(movie:movie,start:start,track:track,
            anchor:best.ms,tempo:nil,side:side)
        guard let path = observed.flight?.centers, path.count >= 4, let first = path.first,
              first.seconds <= 0.045, first.center.y < best.y,
              best.y-first.center.y < 0.93*best.scale else { return nil }
        return best.ms
    }

    static func imageOrientation(_ t: CGAffineTransform) throws -> CGImagePropertyOrientation {
        // Vision uses EXIF orientation. Ignore translation applied by the movie track.
        let pattern = [t.a, t.b, t.c, t.d].map { value -> Int in
            if abs(value - 1) < 0.01 { return 1 }
            if abs(value + 1) < 0.01 { return -1 }
            return abs(value) < 0.01 ? 0 : 2
        }
        switch pattern {
        case [1, 0, 0, 1]: return .up
        case [0, 1, -1, 0]: return .right
        case [-1, 0, 0, -1]: return .down
        case [0, -1, 1, 0]: return .left
        case [-1, 0, 0, 1]: return .upMirrored
        case [1, 0, 0, -1]: return .downMirrored
        case [0, 1, 1, 0]: return .leftMirrored
        case [0, -1, -1, 0]: return .rightMirrored
        default: throw PracticeError.unavailable("Export the video upright before analyzing this clip.")
        }
    }

    /// Use the first high wrist following a sustained rise relative to the
    /// shoulder. This is an approximate review anchor, never scored timing.
    static func release(in track: PlayerTrack, contact: Int?, source: ShotCoach.Source = .vision) -> Int? {
        struct Lift {
            let ms: Int
            let height, reach: Double
        }
        var candidates = [Lift]()
        for side in ["left", "right"] {
            var chain = [Lift]()
            for frame in track.frames {
                let ms = frame.tMs
                if let contact, !(220...2300).contains(contact-ms) { continue }
                let visible = frame.visible
                guard let shoulder = visible[side+"_shoulder"], let wrist = visible[side+"_wrist"],
                      let hip = visible[side+"_hip"], min(shoulder.confidence, wrist.confidence) >= 0.60,
                      hip.confidence >= source.hipThreshold,
                      hip.y - shoulder.y >= 0.055 else { continue }
                if let last = chain.last, ms - last.ms > 95 { chain.removeAll(keepingCapacity: true) }
                let now = Lift(ms: ms, height: wrist.y, reach: (shoulder.y-wrist.y)/(hip.y-shoulder.y))
                chain.append(now)
                chain.removeAll { ms - $0.ms > 490 }
                guard chain.count >= 6, now.reach > 0.42, now.reach < 2.0,
                      chain.contains(where: { ms - $0.ms >= 130 && $0.reach < 0.10 && $0.height - now.height > 0.10 }),
                      chain.suffix(5).first.map({ $0.reach < now.reach - 0.15 }) == true else { continue }
                candidates.append(now)
            }
        }
        guard let best = candidates.max(by: { $0.reach < $1.reach }),
              !candidates.contains(where: { abs($0.ms - best.ms) > 700 }) else { return nil }
        return candidates.filter { $0.reach >= best.reach*0.90 }.map(\.ms).min()
    }
}
