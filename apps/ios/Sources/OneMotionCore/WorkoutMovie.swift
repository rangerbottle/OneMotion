import AVFoundation

/// One encoder per recording. Calls are serialized on the camera output queue.
/// Capture supplies upright 720p buffers, so there is no second transcode or full-size staging movie.
@available(macOS 26, *)
final class WorkoutMovie {
    typealias Sample = CMReadySampleBuffer<CMSampleBuffer.DynamicContent>
    private let writer: AVAssetWriter
    private let receiver: AVAssetWriterInput.SampleBufferReceiver
    private var origin: CMTime?
    private(set) var accepted = 0
    private(set) var dropped = 0
    private(set) var reachedLimit = false
    private var last: CMTime?
    private(set) var codec: String
    static let durationLimit = 120.0 * 60

    static func settings(width: Int, height: Int, hevc: Bool, quality: RecordingQuality = .detail) -> [String: Any] {
        [
            AVVideoCodecKey: hevc ? AVVideoCodecType.hevc : AVVideoCodecType.h264,
            AVVideoWidthKey: width, AVVideoHeightKey: height,
            AVVideoCompressionPropertiesKey: [
                AVVideoAverageBitRateKey: quality.bitRate(hevc: hevc),
                AVVideoExpectedSourceFrameRateKey: 30,
                AVVideoMaxKeyFrameIntervalKey: 60,
                AVVideoAllowFrameReorderingKey: false
            ]
        ]
    }

    init(url: URL, width: Int, height: Int, useHEVC: Bool = true, quality: RecordingQuality = .detail) throws {
        let output = try AVAssetWriter(outputURL: url, fileType: .mov)
        let preferred = Self.settings(width: width, height: height, hevc: true, quality: quality)
        let hevc = useHEVC
            && output.canApply(outputSettings: preferred, forMediaType: .video)
        let settings = hevc ? preferred : Self.settings(width: width, height: height, hevc: false, quality: quality)
        let input = AVAssetWriterInput(mediaType: .video, outputSettings: settings)
        guard output.canAdd(input) else { throw PracticeError.unavailable("Video encoder unavailable.") }
        // Periodic fragments make an interrupted long recording more recoverable.
        output.initialMovieFragmentInterval = CMTime(seconds: 2, preferredTimescale: 600)
        output.movieFragmentInterval = CMTime(seconds: 4, preferredTimescale: 600)
        receiver = output.inputReceiver(for: input)
        writer = output
        codec = hevc ? "HEVC" : "H.264"
        try output.start()
    }

    @discardableResult
    func append(_ sample: Sample) throws -> Double {
        let time = sample.withUnsafeSampleBuffer { $0.presentationTimeStamp }
        guard time.isNumeric else { throw PracticeError.unavailable("The camera clock stopped.") }
        if origin == nil {
            writer.startSession(atSourceTime: time)
            origin = time
        }
        guard let origin else { throw PracticeError.clip }
        let elapsed = (time - origin).seconds
        guard elapsed >= 0, last.map({ time >= $0 }) ?? true else {
            throw PracticeError.unavailable("Camera time changed. Review the saved portion.")
        }
        if elapsed >= Self.durationLimit {
            reachedLimit = true
            return Self.durationLimit
        }
        if let last, (time - last).seconds < 1.0 / 32 { return elapsed }
        if try receiver.appendImmediately(sample) {
            accepted += 1
            last = time
        } else {
            dropped += 1
            if writer.status == .failed || elapsed - ((last ?? origin) - origin).seconds > 2 {
                throw writer.error ?? PracticeError.unavailable("The phone couldn’t keep up with video encoding.")
            }
        }
        return elapsed
    }

    func finish() async throws {
        guard writer.status == .writing else {
            throw writer.error ?? PracticeError.unavailable("Video encoder stopped. Check free storage.")
        }
        guard accepted > 0 else {
            writer.cancelWriting()
            throw PracticeError.unavailable("No video frames were recorded.")
        }
        if reachedLimit, let origin { writer.endSession(atSourceTime: origin + CMTime(seconds: Self.durationLimit, preferredTimescale: 600)) }
        receiver.finish()
        await writer.finishWriting()
        guard writer.status == .completed else {
            throw writer.error ?? PracticeError.unavailable("Recording could not be finalized. Check free storage.")
        }
    }
}
