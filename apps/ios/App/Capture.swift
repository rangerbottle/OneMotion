@preconcurrency import AVFoundation
import PhotosUI
import SwiftUI
import UniformTypeIdentifiers

/// Each app-owned copy dies with its review. Never modify the picker’s original.
final class ShotFile: Transferable, Sendable {
    let url: URL
    init(url: URL) { self.url = url }
    deinit { try? FileManager.default.removeItem(at: url) }

    static var transferRepresentation: some TransferRepresentation {
        FileRepresentation(importedContentType: .movie) { received in
            try copy(from: received.file)
        }
    }

    static func copy(from source: URL) throws -> ShotFile {
        let ext = source.pathExtension.lowercased()
        guard ["mp4", "mov"].contains(ext),
              let bytes = try source.resourceValues(forKeys: [.fileSizeKey]).fileSize,
              (1...ClipLimits.maxBytes).contains(bytes) else { throw PracticeError.clip }
        let shot = try ShotFile(url: PracticeFiles.temporaryURL(ext: ext))
        try FileManager.default.copyItem(at: source, to: shot.url)
        return shot
    }

    func validatedDuration() async throws -> Double {
        let asset = AVURLAsset(url: url)
        let seconds = try await asset.load(.duration).seconds
        guard seconds.isFinite, seconds > 0, seconds <= Double(ClipLimits.seconds) + 0.001,
              let track = try await asset.loadTracks(withMediaType: .video).first else {
            throw PracticeError.clip
        }
        let (size, fps) = try await track.load(.naturalSize, .nominalFrameRate)
        guard size.width * size.height <= 3840 * 2160, fps <= 120.01,
              let bytes = try url.resourceValues(forKeys: [.fileSizeKey]).fileSize,
              (1...ClipLimits.maxBytes).contains(bytes) else { throw PracticeError.clip }
        return seconds
    }
}

/// AVFoundation requires all mutations and blocking start/stop calls on one serial queue.
/// Only the preview layer attaches to the session on the main actor.
final class CaptureEngine: NSObject, AVCaptureFileOutputRecordingDelegate, @unchecked Sendable {
    let session = AVCaptureSession()
    private let queue: DispatchQueue
    let live: LiveRecorder
    private let movie = AVCaptureMovieFileOutput()
    private var pending: (@MainActor @Sendable (Result<ShotFile, Error>) -> Void)?
    private var stopRequested = false

    override init() {
        let queue = DispatchQueue(label: "app.onemotion.capture", qos: .userInitiated)
        self.queue = queue
        live = LiveRecorder(queue: queue)
        super.init()
    }

    func start(front: Bool, training: Bool, completion: @escaping @MainActor @Sendable (AVCaptureDevice?) -> Void) {
        queue.async { [self] in
            let device = configure(front: front, training: training)
            if device != nil && !session.isRunning { session.startRunning() }
            let running = session.isRunning
            Task { @MainActor in completion(running ? device : nil) }
        }
    }

    private func configure(front: Bool, training: Bool) -> AVCaptureDevice? {
        guard pending == nil,
              let device = AVCaptureDevice.default(.builtInWideAngleCamera, for: .video, position: front ? .front : .back),
              let input = try? AVCaptureDeviceInput(device: device) else { return nil }
        session.beginConfiguration()
        defer { session.commitConfiguration() }
        let preset: AVCaptureSession.Preset = training ? .hd1280x720 : .hd1920x1080
        for output in session.outputs { session.removeOutput(output) }
        let previous = session.inputs.first
        if let previous { session.removeInput(previous) }
        guard session.canAddInput(input) else {
            if let previous, session.canAddInput(previous) { session.addInput(previous) }
            return nil
        }
        session.addInput(input)
        guard session.canSetSessionPreset(preset) else { return nil }
        session.sessionPreset = preset
        if training {
            guard session.canAddOutput(live.output) else { return nil }
            session.addOutput(live.output)
            live.output.videoSettings = [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA]
            return device
        }
        guard session.canAddOutput(movie) else { return nil }
        session.addOutput(movie)
        // Leave headroom for the final encoded frame and QuickTime container.
        movie.maxRecordedDuration = CMTime(value: Int64(ClipLimits.seconds * 30 - 1), timescale: 30)
        movie.maxRecordedFileSize = Int64(ClipLimits.maxBytes - 1024 * 1024)
        return device
    }

    func suspend() {
        queue.async { [self] in
            if session.isRunning { session.stopRunning() }
        }
    }

    func record(angle: CGFloat, completion: @escaping @MainActor @Sendable (Result<ShotFile, Error>) -> Void) {
        queue.async { [self] in
            guard pending == nil, session.isRunning, !session.isInterrupted,
                  let connection = movie.connection(with: .video) else {
                Task { @MainActor in completion(.failure(PracticeError.unavailable("Camera interrupted. Try again."))) }
                return
            }
            if connection.isVideoRotationAngleSupported(angle) { connection.videoRotationAngle = angle }
            if movie.availableVideoCodecTypes.contains(.hevc) {
                movie.setOutputSettings([AVVideoCodecKey: AVVideoCodecType.hevc], for: connection)
            }
            if connection.isVideoMirroringSupported {
                connection.automaticallyAdjustsVideoMirroring = false
                connection.isVideoMirrored = false
            }
            do {
                let url = try PracticeFiles.temporaryURL(ext: "mov")
                pending = completion
                stopRequested = false
                movie.startRecording(to: url, recordingDelegate: self)
            } catch {
                Task { @MainActor in completion(.failure(error)) }
            }
        }
    }

    func stop() {
        queue.async { [self] in
            stopRequested = true
            if movie.isRecording { movie.stopRecording() }
        }
    }

    func fileOutput(_ output: AVCaptureFileOutput, didStartRecordingTo fileURL: URL,
                    from connections: [AVCaptureConnection]) {
        queue.async { [self] in
            if stopRequested && movie.isRecording { movie.stopRecording() }
        }
    }

    func fileOutput(_ output: AVCaptureFileOutput, didFinishRecordingTo outputFileURL: URL,
                    from connections: [AVCaptureConnection], error: Error?) {
        let saved = (error as NSError?)?.userInfo[AVErrorRecordingSuccessfullyFinishedKey] as? Bool == true
        let file = ShotFile(url: outputFileURL)
        queue.async { [self] in
            let callback = pending
            pending = nil
            Task { @MainActor in
                if let error, !saved { callback?(.failure(error)) }
                else { callback?(.success(file)) }
            }
        }
    }
}

@MainActor @Observable
final class Camera {
    enum Status { case starting, live, denied, unavailable, interrupted }
    let engine = CaptureEngine()
    var training = false
    var lockedForTraining = false
    var status: Status = .starting
    var front = false
    private(set) var device: AVCaptureDevice?
    private var generation = 0
    private var rotation: AVCaptureDevice.RotationCoordinator?
    private var observation: NSKeyValueObservation?
    private weak var preview: AVCaptureVideoPreviewLayer?
    private var trainingAngle: CGFloat?
    var captureAngle: CGFloat { rotation?.videoRotationAngleForHorizonLevelCapture ?? 90 }

    func resume(flip: Bool = false) {
        generation += 1
        let ticket = generation
        status = .starting
        Task {
            #if targetEnvironment(simulator)
            status = .unavailable
            #else
            let authorized = await AVCaptureDevice.requestAccess(for: .video)
            guard ticket == generation else { return }
            guard authorized else { status = .denied; return }
            engine.start(front: flip ? !front : front, training: training) { device in
                guard self.generation == ticket else { return }
                self.device = device
                self.status = device == nil ? .unavailable : .live
                if let device { self.front = device.position == .front }
            }
            #endif
        }
    }

    func suspend() {
        generation += 1
        engine.suspend()
        observation = nil
        rotation = nil
        trainingAngle = nil
        device = nil
    }

    func attach(to layer: AVCaptureVideoPreviewLayer, device: AVCaptureDevice) {
        let coordinator = AVCaptureDevice.RotationCoordinator(device: device, previewLayer: layer)
        preview = layer
        rotation = coordinator
        if lockedForTraining, let angle = trainingAngle,
           let connection = layer.connection, connection.isVideoRotationAngleSupported(angle) {
            connection.videoRotationAngle = angle
        }
        if training, let connection = layer.connection, connection.isVideoMirroringSupported {
            connection.automaticallyAdjustsVideoMirroring = false
            connection.isVideoMirrored = false
        }
        observation = coordinator.observe(\.videoRotationAngleForHorizonLevelPreview, options: [.initial, .new]) {
            [weak self] _, _ in
            Task { @MainActor in
                if let self, !self.lockedForTraining, let angle = self.rotation?.videoRotationAngleForHorizonLevelPreview,
                   let connection = self.preview?.connection, connection.isVideoRotationAngleSupported(angle) {
                    connection.videoRotationAngle = angle
                    if self.training {
                        self.trainingAngle = angle
                        self.engine.live.rotate(angle)
                    }
                }
            }
        }
    }
}

struct CameraPreview: UIViewRepresentable {
    let camera: Camera
    let device: AVCaptureDevice

    final class Surface: UIView {
        override class var layerClass: AnyClass { AVCaptureVideoPreviewLayer.self }
        var preview: AVCaptureVideoPreviewLayer { layer as! AVCaptureVideoPreviewLayer }
    }

    func makeUIView(context: Context) -> Surface {
        let view = Surface()
        view.preview.videoGravity = .resizeAspect
        view.preview.session = camera.engine.session
        camera.attach(to: view.preview, device: device)
        return view
    }

    func updateUIView(_ uiView: Surface, context: Context) {}
}

extension View {
    func cameraEvents(_ camera: Camera, interrupted: @escaping () -> Void, resume: @escaping () -> Void) -> some View {
        let center = NotificationCenter.default
        let session = camera.engine.session
        return self
            .onReceive(center.publisher(for: AVCaptureSession.wasInterruptedNotification, object: session)) { _ in
                interrupted()
                camera.status = .interrupted
            }
            .onReceive(center.publisher(for: AVCaptureSession.interruptionEndedNotification, object: session)) { _ in
                resume()
            }
            .onReceive(center.publisher(for: AVCaptureSession.runtimeErrorNotification, object: session)) { _ in
                interrupted()
                camera.status = .unavailable
            }
    }
}
