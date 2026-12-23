@preconcurrency import AVFoundation
#if DEBUG && targetEnvironment(simulator)
import CoreImage
#endif

/// The camera session owns one serial capture queue. Encoding runs there; a separate,
/// bounded worker analyzes the latest image without blocking recording on slower phones.
final class LiveRecorder: NSObject, AVCaptureVideoDataOutputSampleBufferDelegate, @unchecked Sendable {
    typealias Update = @MainActor @Sendable (CourtObservation, Bool) -> Void
    typealias Completion = @MainActor @Sendable (Result<String, Error>) -> Void
    /// Ownership transfers once, after captureQueue has detached the encoder.
    private struct Finalization: @unchecked Sendable {
        let movie: WorkoutMovie?
    }
    let output = AVCaptureVideoDataOutput()
    private let captureQueue: DispatchQueue
    private let worker = DispatchQueue(label: "app.onemotion.court", qos: .userInitiated)
    private let available = DispatchSemaphore(value: 1)
    // Only used on worker.
    private var vision = CourtVision()
    private var recent: CourtObservation?
    private var nextUI = 0.0

    // Only used on captureQueue.
    private var movie: WorkoutMovie?
    private var quality: RecordingQuality = .detail
    private var destination: URL?
    private var complete: Completion?
    private var handler: Update?
    private var elapsed = 0.0
    private var lastTime = -1.0
    private var pausedAngle: CGFloat?
    private var watchdog: DispatchSourceTimer?
    private var lastArrival = ContinuousClock.now
    private var nextCapacityCheck = ContinuousClock.now
    private var lastInspection = -1.0
    private var reduceWork = false
    private let capacityQueue = DispatchQueue(label: "app.onemotion.capacity", qos: .utility)

    init(queue: DispatchQueue) {
        captureQueue = queue
        super.init()
        // AVFoundation's delegate method is optional, so a misspelled argument
        // label still compiles. Check its actual Objective-C entry point.
        let callback = #selector(LiveRecorder.captureOutput(_:didOutput:from:))
        let expected = #selector(AVCaptureVideoDataOutputSampleBufferDelegate.captureOutput(_:didOutput:from:))
        precondition(callback == expected && responds(to: expected))
        output.alwaysDiscardsLateVideoFrames = true
        output.setSampleBufferDelegate(self, queue: queue)
    }

    #if DEBUG && targetEnvironment(simulator)
    private var preview: (@MainActor @Sendable (CGImage) -> Void)?
    private let context = CIContext()

    func samplePreview(_ preview: @escaping @MainActor @Sendable (CGImage) -> Void) {
        captureQueue.async { [self] in self.preview = preview }
    }

    func feed(_ sample: WorkoutMovie.Sample) {
        captureQueue.async { [self] in sample.withUnsafeSampleBuffer { receive($0) } }
    }
    #endif

    func monitor(_ handler: @escaping Update) {
        captureQueue.async { [self] in
            self.handler = handler
            lastTime = -1
            lastInspection = -1
            reduceWork = false
            worker.async { [self] in
                vision = CourtVision()
                recent = nil
                nextUI = 0
            }
        }
    }

    func rotate(_ angle: CGFloat) {
        captureQueue.async { [self] in
            guard complete == nil else { pausedAngle = angle; return }
            guard let connection = output.connection(with: .video) else { return }
            if connection.isVideoRotationAngleSupported(angle) { connection.videoRotationAngle = angle }
            if connection.isVideoMirroringSupported {
                connection.automaticallyAdjustsVideoMirroring = false
                connection.isVideoMirrored = false
            }
        }
    }

    func pin(_ rim: Basket?) {
        worker.async { [self] in vision.setRim(rim) }
    }

    func start(url: URL, quality: RecordingQuality, completion: @escaping Completion) {
        captureQueue.async { [self] in
            guard complete == nil, handler != nil else {
                Task { @MainActor in completion(.failure(PracticeError.unavailable("Camera not ready."))) }
                return
            }
            destination = url
            self.quality = quality
            complete = completion
            elapsed = 0
            lastTime = -1
            lastInspection = -1
            lastArrival = .now
            nextCapacityCheck = .now
            worker.async { [self] in
                vision.resetFlight()
                recent = nil
                nextUI = 0
            }
            let timer = DispatchSource.makeTimerSource(queue: captureQueue)
            timer.setEventHandler { [weak self] in self?.monitorRecording(url) }
            timer.schedule(deadline: .now(), repeating: .seconds(2), leeway: .milliseconds(250))
            watchdog = timer
            timer.resume()
        }
    }

    private func monitorRecording(_ url: URL) {
        guard destination == url else { return }
        let now = ContinuousClock.now
        let thermal = ProcessInfo.processInfo.thermalState
        reduceWork = thermal == .serious
        let silence = Double((now-lastArrival).components.seconds)
        if let stop = RecordingGuard.stopReason(silence: silence, critical: thermal == .critical, freeBytes: nil) {
            finish(error: stop)
            return
        }
        guard now >= nextCapacityCheck else { return }
        nextCapacityCheck = now.advanced(by: .seconds(12))
        capacityQueue.async { [self] in
            let free = RecordingGuard.capacity(url.deletingLastPathComponent())
            if let stop = RecordingGuard.stopReason(silence: 0, critical: false, freeBytes: free) {
                captureQueue.async { [self] in
                    if destination == url { finish(error: stop) }
                }
            }
        }
    }

    func stop() {
        captureQueue.async { [self] in finish() }
    }

    func captureOutput(_ output: AVCaptureOutput, didOutput buffer: CMSampleBuffer,
                       from connection: AVCaptureConnection) {
        receive(buffer)
    }

    private func receive(_ buffer: CMSampleBuffer) {
        guard buffer.isValid, buffer.dataReadiness == .ready else { return }
        // The delegate never mutates the sample. The wrapper retains a read-only
        // reference for the encoder and at most one vision worker.
        nonisolated(unsafe) let readOnly = buffer
        consume(WorkoutMovie.Sample(unsafeBuffer: readOnly))
    }

    private func consume(_ sample: WorkoutMovie.Sample) {
        guard let handler else { return }
        let timestamp = sample.withUnsafeSampleBuffer { $0.presentationTimeStamp.seconds }
        guard timestamp.isFinite, timestamp < lastTime || timestamp - lastTime >= 1 / 32.0 else { return }
        lastTime = timestamp
        guard case let .pixelBuffer(pixel) = sample.content else { return }

        if let url = destination {
            lastArrival = .now
            do {
                if movie == nil {
                    let dimensions = pixel.withUnsafeBuffer { (CVPixelBufferGetWidth($0), CVPixelBufferGetHeight($0)) }
                    #if targetEnvironment(simulator)
                    // Software HEVC in Simulator drops most frames at 720p.
                    movie = try WorkoutMovie(url: url, width: dimensions.0, height: dimensions.1, useHEVC: false, quality: quality)
                    #else
                    do {
                        movie = try WorkoutMovie(url: url, width: dimensions.0, height: dimensions.1, quality: quality)
                    } catch {
                        try? FileManager.default.removeItem(at: url)
                        movie = try WorkoutMovie(url: url, width: dimensions.0, height: dimensions.1, useHEVC: false, quality: quality)
                    }
                    #endif
                }
                if let movie {
                    elapsed = try movie.append(sample)
                    if movie.reachedLimit { finish(); return }
                }
            } catch {
                finish(error: error)
                return
            }
        }

        // Throttle tracking under heat only after handing the image to the writer.
        if reduceWork && timestamp >= lastInspection && timestamp-lastInspection < 1 / 16.0 { return }
        guard available.wait(timeout: .now()) == .success else { return }
        lastInspection = timestamp
        let capturing = destination != nil
        let time = capturing ? elapsed : timestamp
        #if DEBUG && targetEnvironment(simulator)
        let preview = preview
        #endif
        worker.async { [self] in
            defer { available.signal() }
            guard let frame = pixel.withUnsafeBuffer({ CourtFrame(buffer: $0) }) else { return }
            let result = vision.inspect(frame, at: time)
            recent = result
            guard time >= nextUI || result.event != nil || time < nextUI - 1 else { return }
            nextUI = time + 1 / 16.0
            #if DEBUG && targetEnvironment(simulator)
            let image = preview == nil ? nil : pixel.withUnsafeBuffer { buffer -> CGImage? in
                let source = CIImage(cvPixelBuffer: buffer)
                return context.createCGImage(source, from: source.extent)
            }
            DispatchQueue.main.async {
                if let image { preview?(image) }
                handler(result, capturing)
            }
            #else
            DispatchQueue.main.async { handler(result, capturing) }
            #endif
        }
    }

    private func finish(error: Error? = nil) {
        guard let callback = complete else { return }
        watchdog?.cancel()
        watchdog = nil
        let finished = Finalization(movie: movie)
        let handler = handler, time = elapsed
        let warning: Error? = error ?? movie.flatMap {
            $0.dropped > max(3, $0.accepted / 20)
                ? PracticeError.unavailable("Video frames were skipped. Check shot timing in replay.") : nil
        }
        complete = nil
        destination = nil
        movie = nil
        self.handler = nil
        if let pausedAngle { rotate(pausedAngle); self.pausedAngle = nil }
        worker.async { [self] in
            let recent = recent
            let final = vision.end(at: time)
            // Deliver any pending shots on the same FIFO as frame updates
            // before the session seals its index and invalidates the callback.
            DispatchQueue.main.async {
                if let final, let recent {
                    handler?(CourtObservation(aspect: recent.aspect, rim: recent.rim, pinned: recent.pinned,
                        lines: recent.lines, ball: nil, path: final.path, event: final, seconds: time), true)
                }
                Task { @MainActor in
                    guard let writer = finished.movie else {
                        callback(.failure(error ?? PracticeError.unavailable("Recording stopped before the first frame.")))
                        return
                    }
                    do {
                        try await writer.finish()
                        if let warning { throw warning }
                        callback(.success(writer.codec))
                    } catch { callback(.failure(error)) }
                }
            }
        }
    }
}
