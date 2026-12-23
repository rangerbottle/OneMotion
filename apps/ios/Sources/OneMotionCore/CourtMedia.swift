import AVFoundation

extension CourtFrame {
    /// Input is BGRA. The capture connection rotates camera buffers in hardware;
    /// imported tracks may instead carry rotation in their preferred transform.
    init?(buffer: CVPixelBuffer, transform: CGAffineTransform = .identity) {
        guard CVPixelBufferGetPixelFormatType(buffer) == kCVPixelFormatType_32BGRA,
              CVPixelBufferLockBaseAddress(buffer, .readOnly) == kCVReturnSuccess else { return nil }
        defer { CVPixelBufferUnlockBaseAddress(buffer, .readOnly) }
        guard let base = CVPixelBufferGetBaseAddress(buffer) else { return nil }
        let source = base.assumingMemoryBound(to: UInt32.self)
        let row = CVPixelBufferGetBytesPerRow(buffer) / 4
        let w = CVPixelBufferGetWidth(buffer), h = CVPixelBufferGetHeight(buffer)
        let bounds = CGRect(x: 0, y: 0, width: w, height: h).applying(transform).standardized
        let scale = min(1, 512 / max(bounds.width, bounds.height))
        let width = Int((bounds.width * scale).rounded()), height = Int((bounds.height * scale).rounded())
        guard width > 0, height > 0 else { return nil }
        let back = transform.inverted()
        var result = [UInt32](repeating: 0, count: width * height)
        for y in 0..<height {
            let point = CGPoint(x: bounds.minX + 0.5 / scale, y: bounds.minY + (Double(y) + 0.5) / scale).applying(back)
            let dx = back.a / scale, dy = back.b / scale
            for x in 0..<width {
                let u = min(w - 1, max(0, Int(point.x + Double(x) * dx)))
                let v = min(h - 1, max(0, Int(point.y + Double(x) * dy)))
                result[y * width + x] = source[v * row + u]
            }
        }
        self.init(width: width, height: height, pixels: result)
    }
}

@available(macOS 26, *)
enum CourtReader {
    private static let invalidMovie = PracticeError.unavailable("Choose a readable MOV or MP4 workout up to 4K.")

    static func read(_ url: URL, pace: Bool = false, window: ShotWindow? = nil,
                     consume: (CMReadySampleBuffer<CMSampleBuffer.DynamicContent>, CGAffineTransform, Double) throws -> Void) async throws {
        let asset = AVURLAsset(url: url)
        guard let track = try await asset.loadTracks(withMediaType: .video).first else { throw invalidMovie }
        let (size, transform) = try await track.load(.naturalSize, .preferredTransform)
        guard size.width > 0, size.height > 0, size.width * size.height <= 3840 * 2160 else { throw invalidMovie }
        let reader = try AVAssetReader(asset: asset)
        if let window {
            guard window.duration.isFinite, window.duration > 0, window.start >= 0,
                  window.duration <= Double(ClipLimits.seconds) else { throw PracticeError.clip }
            reader.timeRange = CMTimeRange(start: CMTime(seconds: window.start, preferredTimescale: 60000),
                                           duration: CMTime(seconds: window.duration, preferredTimescale: 60000))
        }
        let output = AVAssetReaderTrackOutput(track: track,
            outputSettings: [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA])
        output.alwaysCopiesSampleData = false
        guard reader.canAdd(output) else { throw invalidMovie }
        let provider = reader.outputProvider(for: output)
        try reader.start()
        let clock = ContinuousClock.now
        var previous = -1.0
        while let sample = try await provider.next() {
            try Task.checkCancellation()
            let time = sample.withUnsafeSampleBuffer { $0.presentationTimeStamp.seconds } - (window?.start ?? 0)
            if let window, time >= window.duration { break }
            guard time.isFinite, time >= 0, time - previous >= 1.0 / 32 else { continue }
            if pace { try await Task.sleep(until: clock.advanced(by: .seconds(time)), clock: .continuous) }
            try consume(sample, transform, time)
            previous = time
        }
        guard previous >= 0 else { throw invalidMovie }
    }
}

#if os(macOS) && SWIFT_PACKAGE
/// Batch adapter for the local desktop service. Uses the same frame reader,
/// shot judge and release windows as the phone. Only the CLI sees file paths.
@available(macOS 26, *)
public enum WorkoutExport {
    private struct Log: Encodable {
        let seconds: Double
        let frames: Int
        let attempts: [Attempt]
        let releases: [Double?]
    }

    private static func progress(_ phase: String, _ current: Int, _ total: Int) {
        FileHandle.standardOutput.write(Data("\(phase) \(current) \(total)\n".utf8))
    }

    /// Reproject compact observations after a height or court edit. No
    /// inference, model access, media paths or reference baseline required.
    public static func calibrate(folder: URL) throws {
        struct Session: Decodable {
            struct Scale: Decodable { let heightCM, hoopCM: Int }
            struct Court: Decodable { let corners: [CourtPoint]; let shot: Int }
            struct Shot: Decodable {
                let rim: [Double]?
                let t: Double
                let r: Double?
                let readings: ReleaseReadings?
                var basket: Basket? {
                    guard let rim, rim.count == 2, rim.allSatisfy({ (0...1).contains($0) }) else { return nil }
                    // The web ledger stores centers only. Use a common width
                    // for the stability check, never for scale or projection.
                    return Basket(center:.init(x:rim[0],y:rim[1]),width:0.05)
                }
            }
            let court: Court?
            let scale: Scale
            let shots: [Shot]
        }
        let day = try JSONDecoder().decode(Session.self, from:Data(contentsOf:folder.appending(path:"input.json")))
        guard day.shots.count <= 1500 else { throw PracticeError.clip }
        var map: CourtCalibration?
        if let court = day.court, (1...1500).contains(court.shot), court.shot <= day.shots.count,
           let basket = day.shots[court.shot-1].basket {
            map = CourtCalibration(corners:court.corners, rim:basket)
        }
        let output = day.shots.map { shot in
            shot.readings?.estimate(map:map, rim:shot.basket, heightCM:day.scale.heightCM, hoopCM:day.scale.hoopCM,
                                    contact:shot.r.map { shot.t-$0 })
        }
        try JSONEncoder().encode(output).write(to:folder.appending(path:"metrics.json"),options:.atomic)
    }

    public static func guide(benchmark: URL, folder: URL) throws {
        struct Input: Decodable {
            let digest: String
            let ms: Int?
            let readings: ReleaseReadings?
            let left: Bool?
        }
        let input = try JSONDecoder().decode(Input.self, from:Data(contentsOf:folder.appending(path:"input.json")))
        guard let film = ReferenceFilm.desktop(benchmark,digest:input.digest),
              let guide = FormGuide(reference:film, readings:input.readings, tempo:input.ms,
                                    side:input.left == true ? .left : .right) else { throw PracticeError.clip }
        try JSONEncoder().encode(guide).write(to:folder.appending(path:"form.json"),options:.atomic)
    }

    /// Backfill compact visual cues in a private work directory. Never rewrite
    /// an attempt, phase, timing or source file. Times belong to this movie.
    public static func measure(movie: URL, folder: URL, model: URL?) async throws {
        struct Input: Decodable { let r: Double?; let ms: Int?; let left: Bool?; let t: Double? }
        let input = try JSONDecoder().decode([Input].self, from: Data(contentsOf: folder.appending(path: "moments.json")))
        let duration = try await AVURLAsset(url: movie).load(.duration).seconds
        guard duration > 0, duration <= 7201, input.count <= 1500 else { throw PracticeError.clip }
        var output = [ReleaseReadings?]()
        for (i,item) in input.enumerated() {
            try Task.checkCancellation()
            if i%10 == 0 { progress("form",i,input.count) }
            guard let zero = item.r ?? item.t.map({ $0-1.05 }), zero >= 0, zero < duration,
                  let window = ShotWindow(from:max(0,zero-0.94), through:min(duration,zero+0.83)),
                  let shot = try? await LocalShot.analyze(movie, window:window, modelURL:model) else {
                output.append(nil)
                continue
            }
            // A search window is never itself a release detection.
            var anchor = item.r.map({ Int((($0-shot.origin)*1000).rounded()) }) ?? shot.coach.release
            if anchor == nil, let t = item.t {
                anchor = try await LocalShot.confirmedRelease(movie,start:shot.origin,track:shot.track,
                    contact:Int(((t-shot.origin)*1000).rounded()), side:item.left == true ? .left : .right)
            }
            guard let ms = anchor else {
                output.append(nil)
                continue
            }
            let tempo = item.ms ?? ShotCoach(track:shot.track, releaseMS:ms, source:shot.source).liftToReleaseMS
            var reading = try await ReleaseReadings.measure(movie:movie,start:shot.origin,track:shot.track,
                anchor:ms,tempo:tempo,side:item.left == true ? .left : .right)
            if item.r == nil {
                guard let contact = item.t, reading.flight != nil,
                      (0.25...2.2).contains(contact-shot.origin-Double(ms)/1000) else {
                    output.append(nil)
                    continue
                }
                reading.recoveredRelease = shot.origin+Double(ms)/1000
            }
            output.append(reading)
        }
        try JSONEncoder().encode(output).write(to:folder.appending(path:"readings.json"),options:.atomic)
    }

    /// Reasons and normalized court positions for the studio. Keep the
    /// real observations distinct from the user's explicit placement.
    struct RangeDetail: Encodable {
        var reason: String?
        var spot: CourtPoint?
        var gapCM: Int?

        init(_ shot: Attempt, map: CourtCalibration, hasRelease: Bool) {
            guard map.matches(shot.basket,aspect:shot.aspect) else { reason = "camera"; return }
            guard let feet = shot.stance else { reason = hasRelease ? "feet" : "release"; return }
            guard let a = map.project(feet.left,rim:shot.basket),
                  let b = map.project(feet.right,rim:shot.basket),
                  CourtCalibration.inside(a), CourtCalibration.inside(b)
            else { reason = "edge"; return }
            let x = CourtCalibration.arcGap(a), y = CourtCalibration.arcGap(b)
            spot = x < y ? a : b
            gapCM = Int((min(abs(x),abs(y))*100).rounded())
            if shot.range(on:map) == nil { reason = "line" }
        }
    }

    /// Review a saved, upright studio proxy with the exact same range rules
    /// as the phone. Input is generated by the local service, never a path from a request.
    public static func mapCourt(movie: URL, folder: URL, model: URL?) async throws {
        struct Shot: Decodable {
            let t: Double
            let r: Double?
            let rim: [Double]?
            let stance: Stance?
        }
        struct Request: Decodable {
            let corners: [CourtPoint]?
            let rim: CourtPoint
            let shots: [Shot]
        }
        struct Response: Encodable {
            let proposal: [CourtPoint]?
            let values: [Int?]
            let stances: [Stance?]
            let details: [RangeDetail]
        }
        let request = try JSONDecoder().decode(Request.self, from: Data(contentsOf: folder.appending(path: "input.json")))
        let duration = try await AVURLAsset(url: movie).load(.duration).seconds
        guard duration > 0, duration <= 7201, request.shots.count <= 1500 else { throw PracticeError.clip }
        let hoop = Basket(center: request.rim, width: 0.05)
        var proposal: CourtCalibration?
        var stances = [Stance?](), values = [Int?](), details = [RangeDetail]()
        if let corners = request.corners {
            guard let map = CourtCalibration(corners: corners, rim: hoop) else { throw PracticeError.clip }
            let finder = StanceFinder(movie, modelURL: model)
            for item in request.shots {
                var shot = Attempt(seconds: item.t, outcome: .review)
                if let center = item.rim, center.count == 2 {
                    shot.basket = Basket(center: .init(x: center[0], y: center[1]), width: hoop.width)
                }
                shot.stance = item.stance
                if shot.stance == nil, let time = item.r, time >= 0.36, time < item.t, item.t <= duration+0.2,
                   map.matches(shot.basket, aspect: nil) {
                    shot.stance = try? await finder.stance(at: time-0.32)
                    // Recover a missed plant from another pair of real frames.
                    // Do not move the feet of a near-line shot to seek a value.
                    if shot.stance == nil, time >= 0.58 {
                        shot.stance = try? await finder.stance(at: time-0.46)
                    }
                }
                stances.append(shot.stance)
                values.append(shot.range(on: map))
                details.append(RangeDetail(shot, map:map, hasRelease:item.r != nil))
            }
        } else {
            var vision = CourtVision()
            vision.setRim(hoop)
            let sample = Workout(drillID: "", duration: min(1.4, duration),
                                 attempts: [Attempt(seconds: 0.5, outcome: .review)])
            guard let window = ShotWindow(workout: sample, index: 0) else { throw PracticeError.clip }
            try await CourtReader.read(movie, window: window) { sample, transform, time in
                guard case let .pixelBuffer(buffer) = sample.content,
                      let frame = buffer.withUnsafeBuffer({ CourtFrame(buffer: $0, transform: transform) }) else { return }
                let observation = vision.inspect(frame, at: time)
                if let found = CourtCalibration.proposal(observation.lines, rim: hoop) { proposal = found }
            }
        }
        let result = Response(proposal: proposal?.corners, values: values, stances: stances, details:details)
        try JSONEncoder().encode(result).write(to: folder.appending(path: "court.json"), options: .atomic)
    }

    public static func process(movie: URL, folder: URL, model: URL?) async throws {
        let asset = AVURLAsset(url: movie)
        let duration = try await asset.load(.duration).seconds
        guard duration.isFinite, duration > 0, duration <= 7200,
              let track = try await asset.loadTracks(withMediaType: .video).first,
              try await track.load(.nominalFrameRate) <= 120 else { throw PracticeError.clip }
        var detector = CourtVision()
        var workout = Workout(drillID: "five-spots")
        var frames = 0
        try await CourtReader.read(movie) { sample, transform, time in
            guard time <= 7200, frames < 230_400, workout.attempts.count < 1500 else { throw PracticeError.clip }
            guard case let .pixelBuffer(buffer) = sample.content,
                  let frame = buffer.withUnsafeBuffer({ CourtFrame(buffer: $0, transform: transform) }) else { return }
            frames += 1
            workout.duration = time
            if let event = detector.inspect(frame, at: time).event { workout.add(event) }
            if frames % 150 == 1 { progress("scan", Int(time), Int(ceil(duration))) }
        }
        if let event = detector.end(at: workout.duration) { workout.add(event) }
        guard frames > 0 else { throw PracticeError.clip }
        var releases = [Double?](repeating: nil, count: workout.attempts.count)
        for i in workout.attempts.indices {
            try Task.checkCancellation()
            progress("pose", i, workout.attempts.count)
            guard let window = ShotWindow(workout: workout, index: i),
                  let local = try? await LocalShot.analyze(movie, window: window,
                                                           attempt: workout.attempts[i], modelURL: model) else { continue }
            workout.attempts[i].coaching = ShotCoach.Summary(local.coach)
            guard let anchor = local.coach.release else { continue }
            releases[i] = local.origin + Double(anchor)/1000
            if let a = local.track.frame(at: Double(anchor-320)), let b = local.track.frame(at: Double(anchor-390)),
               let first = Stance.read(a.keypoints), let second = Stance.read(b.keypoints) {
                workout.attempts[i].stance = first.consistent(with: second)
            }
            // Metric evidence is 2D and remains available without a 3D skeleton.
            let readings = try await ReleaseReadings.measure(movie:movie, start:local.origin, track:local.track,
                anchor:anchor, tempo:local.coach.liftToReleaseMS, side:.right)
            try JSONEncoder().encode(readings).write(to:folder.appending(path:"\(i+1).readings.json"), options:.atomic)
            if let pose = try? await SpatialShot.extract(movie, start:local.origin, track:local.track, anchor:anchor) {
                try JSONEncoder().encode(pose).write(to: folder.appending(path: "\(i+1).json"), options: .atomic)
            }
        }
        let result = Log(seconds: duration, frames: frames, attempts: workout.attempts, releases: releases)
        try JSONEncoder().encode(result).write(to: folder.appending(path: "workout.json"), options: .atomic)
        progress("done", workout.attempts.count, workout.attempts.count)
    }
}
#endif
