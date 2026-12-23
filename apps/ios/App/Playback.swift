import AVFoundation
import SwiftUI

@MainActor @Observable
final class Playback {
    let player = AVPlayer()
    private(set) var position = 0.0
    private(set) var duration = 0.0
    private(set) var playing = false
    var rate: Float = 1
    private var observer: Any?
    private var ended: NSObjectProtocol?

    func load(_ film: ReferenceFilm?) {
        guard let film else { clear(); return }
        load(film.url, duration: film.duration)
    }

    func align(_ film: ReferenceFilm?, phase: String) {
        if let seconds = film?.anchor(phase) { seek(to: seconds) }
        else { pause() }
    }

    func load(_ url: URL, duration: Double) {
        clear()
        self.duration = duration
        player.isMuted = true
        let item = AVPlayerItem(url: url)
        player.replaceCurrentItem(with: item)
        observer = player.addPeriodicTimeObserver(forInterval: CMTime(value: 1, timescale: duration > 12 ? 30 : 120), queue: .main) {
            [weak self] time in
            MainActor.assumeIsolated {
                if let self, self.playing, time.isNumeric { self.position = min(time.seconds, self.duration) }
            }
        }
        ended = NotificationCenter.default.addObserver(forName: AVPlayerItem.didPlayToEndTimeNotification,
                                                        object: item, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.pause() }
        }
    }

    func clear() {
        pause()
        if let observer { player.removeTimeObserver(observer) }
        if let ended { NotificationCenter.default.removeObserver(ended) }
        observer = nil
        ended = nil
        player.replaceCurrentItem(with: nil)
        duration = 0
        position = 0
        rate = 1
    }

    func toggle() {
        if playing { pause(); return }
        if position >= duration - 0.035 { seek(to: 0) }
        playing = true
        player.playImmediately(atRate: rate)
    }

    func slowDown() {
        rate = rate == 1 ? 0.5 : rate == 0.5 ? 0.25 : 1
        if playing { player.rate = rate }
    }

    func pause() {
        player.pause()
        playing = false
    }

    func seek(to seconds: Double) {
        pause()
        position = min(max(0, seconds), duration)
        player.seek(to: CMTime(seconds: position, preferredTimescale: 60000), toleranceBefore: .zero, toleranceAfter: .zero)
    }
}

struct Film: UIViewRepresentable {
    let player: AVPlayer
    let frame: PoseFrame?

    func makeUIView(context: Context) -> FilmSurface {
        let surface = FilmSurface()
        surface.video.player = player
        return surface
    }
    func updateUIView(_ view: FilmSurface, context: Context) {
        view.pose = frame
        view.setNeedsLayout()
    }
}

final class FilmSurface: UIView {
    override class var layerClass: AnyClass { AVPlayerLayer.self }
    var video: AVPlayerLayer { layer as! AVPlayerLayer }
    var pose: PoseFrame?
    private let lines = CAShapeLayer()
    private let joints = CAShapeLayer()
    private var observation: NSKeyValueObservation?
    private static let bones = [
        ("left_shoulder", "right_shoulder"), ("left_shoulder", "left_hip"),
        ("right_shoulder", "right_hip"), ("left_hip", "right_hip"),
        ("left_shoulder", "left_elbow"), ("left_elbow", "left_wrist"),
        ("right_shoulder", "right_elbow"), ("right_elbow", "right_wrist"),
        ("left_hip", "left_knee"), ("left_knee", "left_ankle"),
        ("right_hip", "right_knee"), ("right_knee", "right_ankle")
    ]

    override init(frame: CGRect) {
        super.init(frame: frame)
        video.videoGravity = .resizeAspect
        lines.lineWidth = 2.5
        lines.lineCap = .round
        lines.fillColor = nil
        lines.strokeColor = UIColor(red: 0.28, green: 1, blue: 0.83, alpha: 1).cgColor
        joints.fillColor = UIColor.white.cgColor
        joints.lineWidth = 1.2
        joints.strokeColor = UIColor.black.cgColor
        for shape in [lines, joints] {
            shape.shadowColor = UIColor.black.cgColor
            shape.shadowRadius = 2
            shape.shadowOpacity = 0.65
            shape.shadowOffset = .zero
            layer.addSublayer(shape)
        }
        observation = video.observe(\.videoRect, options: [.new]) { [weak self] _, _ in
            Task { @MainActor in self?.setNeedsLayout() }
        }
    }
    required init?(coder: NSCoder) { nil }

    override func layoutSubviews() {
        super.layoutSubviews()
        let rect = video.videoRect
        let points = pose?.visible.mapValues {
            CGPoint(x: rect.minX + $0.x * rect.width, y: rect.minY + $0.y * rect.height)
        } ?? [:]
        let line = CGMutablePath(), dots = CGMutablePath()
        var seen = Set<String>()
        for (a, b) in Self.bones {
            guard let first = points[a], let second = points[b] else { continue }
            line.move(to: first)
            line.addLine(to: second)
            for (name, point) in [(a, first), (b, second)] where seen.insert(name).inserted {
                dots.addEllipse(in: CGRect(x: point.x - 3.2, y: point.y - 3.2, width: 6.4, height: 6.4))
            }
        }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        lines.path = line
        joints.path = dots
        CATransaction.commit()
    }
}
