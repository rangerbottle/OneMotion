import AVFoundation
import CoreImage

/// Use only the video track and the selected shot's bounded time range. Export
/// on demand so hundreds of attempts don't require hundreds of stored files.
enum WorkoutClip {
    @discardableResult
    static func export(from source: URL, window: ShotWindow, to output: URL) async throws -> Double {
        try await render(from: source, windows: [window], to: output)
    }

    static func montage(from source: URL, workout: Workout, reel: Reel, run: Range<Int>? = nil,
                        points: Int? = nil, to output: URL) async throws {
        let slice = ReviewSlice(workout, points: points)
        let insights = DrillInsights(slice.workout)
        let indices: [Int]
        if let run {
            guard reel == .streak, insights.bestRuns.contains(run) else {
                throw PracticeError.unavailable("This streak changed. Choose a new highlight.")
            }
            indices = Array(run)
        } else {
            indices = reel.indices(slice.workout, insights: insights)
        }
        let windows = indices.compactMap { ShotWindow(workout: workout, index: slice.indices[$0]) }
        guard windows.count == indices.count, !windows.isEmpty else {
            throw PracticeError.unavailable("No playable shots in this selection.")
        }
        _ = try await render(from: source, windows: windows, to: output)
    }

    /// Append only selected video intervals in source order. Bounded shot
    /// windows and a single composition avoid temporary per-attempt copies.
    private static func render(from source: URL, windows: [ShotWindow], to output: URL) async throws -> Double {
        let asset = AVURLAsset(url: source, options: [AVURLAssetPreferPreciseDurationAndTimingKey: true])
        let timeline = AVMutableComposition()
        guard let input = try await asset.loadTracks(withMediaType: .video).first,
              let track = timeline.addMutableTrack(withMediaType: .video, preferredTrackID: kCMPersistentTrackID_Invalid)
        else { throw PracticeError.clip }
        let duration = try await asset.load(.duration)
        var first: CMTime?
        var cursor = CMTime.zero
        for (index, window) in windows.enumerated() {
            try Task.checkCancellation()
            let requested = CMTime(seconds: window.start, preferredTimescale: 60000)
            let boundary = index+1 < windows.count ? min(window.end, windows[index+1].start) : window.end
            let end = min(duration, CMTime(seconds: boundary, preferredTimescale: 60000))
            let start = try await frameBoundary(input, requested: requested, end: end)
            guard start.isNumeric, end.isNumeric, end > start else { throw PracticeError.clip }
            if first == nil { first = start }
            let range = CMTimeRange(start: start, end: end)
            try track.insertTimeRange(range, of: input, at: cursor)
            cursor = cursor + range.duration
        }
        guard let first else { throw PracticeError.clip }
        track.preferredTransform = try await input.load(.preferredTransform)
        guard let exporter = AVAssetExportSession(asset: timeline, presetName: AVAssetExportPreset1280x720)
        else { throw PracticeError.unavailable("This shot couldn’t be trimmed.") }
        exporter.metadata = []
        try Task.checkCancellation()
        try await exporter.export(to: output, as: .mp4)
        try Task.checkCancellation()
        return first.seconds
    }

    /// A sub-frame leading edit can produce two decoded frames at zero in
    /// OpenCV. Map movie time through the edit list before using sample PTS.
    /// Stay inside the shot window and return the actual origin to the UI.
    private static func frameBoundary(_ input: AVAssetTrack, requested: CMTime, end: CMTime) async throws -> CMTime {
        guard try await input.load(.canProvideSampleCursors),
              let segment = try await input.load(.segments).first(where: {
                  !$0.isEmpty && $0.timeMapping.target.containsTime(requested)
              }) else { return requested }
        let map = segment.timeMapping
        let time = CMTimeMapTimeFromRangeToRange(requested, fromRange: map.target, toRange: map.source)
        guard let cursor = input.makeSampleCursor(presentationTimeStamp: time) else { return requested }
        for _ in 0..<3 {
            let frame = CMTimeMapTimeFromRangeToRange(cursor.presentationTimeStamp, fromRange: map.source, toRange: map.target)
            if frame >= requested {
                if frame < end && (frame - requested).seconds <= 0.10 { return frame }
                break
            }
            if cursor.stepInPresentationOrder(byCount: 1) == 0 { break }
        }
        return requested
    }
}

/// Own a single decoder and detector throughout a full court-mapping pass.
/// An actor keeps synchronous inference off the display and capture queues.
actor StanceFinder {
    private let generator: AVAssetImageGenerator
    private let modelURL: URL?
    private lazy var detector = DevicePose(modelURL: modelURL)

    init(_ source: URL, modelURL: URL? = DevicePose.bundled) {
        generator = Self.makeGenerator(source)
        self.modelURL = modelURL
    }

    private static func makeGenerator(_ source: URL) -> AVAssetImageGenerator {
        let generator = AVAssetImageGenerator(asset: AVURLAsset(url: source))
        generator.appliesPreferredTrackTransform = true
        generator.maximumSize = .init(width: 1280, height: 1280)
        generator.requestedTimeToleranceBefore = .init(seconds: 0.045, preferredTimescale: 600)
        generator.requestedTimeToleranceAfter = generator.requestedTimeToleranceBefore
        return generator
    }

    static func still(_ source: URL, at seconds: Double) async throws -> CGImage {
        try await makeGenerator(source).image(at: .init(seconds: seconds, preferredTimescale: 600)).image
    }

    func locate(_ shot: Attempt) async throws -> CourtPoint? {
        guard let time = shot.stanceTime else { return nil }
        return try await stance(at: time)?.midpoint
    }

    func stance(at time: Double) async throws -> Stance? {
        do {
            return try await locate(at: time)
        } catch PoseModel.Failure.inference {
            try Task.checkCancellation()
            detector = DevicePose(modelURL: nil)
            return try await locate(at: time)
        }
    }

    private func locate(at time: Double) async throws -> Stance? {
        var samples = [Stance]()
        var seen = Set<Int>()
        for shift in [0.0, -0.10, 0.08] {
            try Task.checkCancellation()
            let timestamp = CMTime(seconds: max(0, time + shift), preferredTimescale: 600)
            let frame: (CGImage, CMTime)? = await withCheckedContinuation { continuation in
                generator.generateCGImageAsynchronously(for: timestamp) { image, actual, _ in
                    continuation.resume(returning: image.map { ($0, actual) })
                }
            }
            guard let (image, actual) = frame, actual.isNumeric,
                  abs(actual.seconds-timestamp.seconds) <= 0.05,
                  seen.insert(Int((actual.seconds*1000).rounded())).inserted else { continue }
            try Task.checkCancellation()
            let points = try autoreleasepool { try detector.detect(CIImage(cgImage: image)) }
            guard let feet = Stance.read(points) else { continue }
            for other in samples {
                if let stable = feet.consistent(with: other) { return stable }
            }
            samples.append(feet)
        }
        return nil
    }
}
