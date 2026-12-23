import AVFoundation
import Vision

enum ShootingSide: String, CaseIterable, Sendable {
    case left = "Left", right = "Right"
    var key: String { rawValue.lowercased() }
    var opposite: ShootingSide { self == .left ? .right : .left }
}

/// Hands are matched to reliable body wrists in the original, unmirrored image.
/// A wrist match alone cannot establish finger placement or grip pressure.
struct HandReview: Sendable {
    struct Reading: Sendable {
        let ms: Int
        let side: ShootingSide
        let wrist: CGPoint
        let thumb, index, middle, little: CGPoint?
        let knuckle: CGPoint?
        var spread: Double? {
            guard let index, let little, let knuckle else { return nil }
            let palm = hypot(knuckle.x-wrist.x, knuckle.y-wrist.y)
            guard palm >= 18 else { return nil }
            return hypot(index.x-little.x, index.y-little.y) / palm
        }
    }

    var readings = [Reading]()

    /// Work only on the selected shot. At most nine frames are decoded and
    /// analyzed locally. The user can switch shooting hands without rescanning.
    @available(macOS 26, *)
    static func inspect(_ url: URL, track: PlayerTrack, release: Int?, start: Double = 0) async -> HandReview {
        guard let release else { return HandReview() }
        let generator = AVAssetImageGenerator(asset: AVURLAsset(url: url))
        generator.appliesPreferredTrackTransform = true
        generator.maximumSize = CGSize(width: 1920, height: 1920)
        generator.requestedTimeToleranceBefore = CMTime(value: 24, timescale: 1000)
        generator.requestedTimeToleranceAfter = generator.requestedTimeToleranceBefore
        var result = HandReview()
        var seen = Set<Int>()
        for delta in [-200, -133, -100, -66, -33, 0, 40, 85, 140] {
            let ms = release + delta
            guard !Task.isCancelled, ms >= 0 else { continue }
            guard let still = try? await generator.image(at: CMTime(seconds: start + Double(ms)/1000, preferredTimescale: 60000)) else { continue }
            let actual = (still.actualTime.seconds - start) * 1000
            guard abs(actual - Double(ms)) <= 28, let frame = track.frame(at: actual),
                  abs(Double(frame.tMs) - actual) <= 32, seen.insert(frame.tMs).inserted else { continue }
            let samples = autoreleasepool { detect(still.image, frame: frame) }
            result.readings.append(contentsOf: samples)
        }
        return result
    }

    static func cropRect(frame: PoseFrame, width w: Double, height h: Double) -> CGRect? {
        let points = frame.visible
        let wrists = ShootingSide.allCases.compactMap { points[$0.key + "_wrist"] }
        guard !wrists.isEmpty else { return nil }
        let pad = min(w,h) * 0.23
        let area = wrists.reduce(CGRect.null) { area, p in
            area.union(CGRect(x: p.x*w, y: p.y*h, width: 1, height: 1))
        }.insetBy(dx: -pad, dy: -pad).intersection(CGRect(x: 0, y: 0, width: w, height: h)).integral
        return area.isEmpty ? nil : area
    }

    static func closeUp(_ url: URL, start: Double, frame: PoseFrame) async -> CGImage? {
        let generator = AVAssetImageGenerator(asset: AVURLAsset(url: url))
        generator.appliesPreferredTrackTransform = true
        generator.maximumSize = CGSize(width: 1920, height: 1920)
        generator.requestedTimeToleranceBefore = CMTime(value: 25, timescale: 1000)
        generator.requestedTimeToleranceAfter = generator.requestedTimeToleranceBefore
        let t = CMTime(seconds: start + Double(frame.tMs)/1000, preferredTimescale: 60000)
        guard let still = try? await generator.image(at: t), !Task.isCancelled,
              let rect = cropRect(frame: frame, width: Double(still.image.width), height: Double(still.image.height)) else { return nil }
        return still.image.cropping(to: rect)
    }

    static func detect(_ image: CGImage, frame: PoseFrame, region: CGRect? = nil) -> [Reading] {
        let points = frame.visible
        let w = Double(image.width), h = Double(image.height)
        let targets: [(ShootingSide, CGPoint)] = ShootingSide.allCases.compactMap { side in
            guard let p = points[side.key + "_wrist"], p.confidence >= 0.6 else { return nil }
            return (side, CGPoint(x: p.x*w, y: p.y*h))
        }
        guard targets.count == 2 else { return [] }
        let pad = min(w,h) * 0.23
        guard let area = region ?? cropRect(frame: frame, width: w, height: h),
              let crop = image.cropping(to: area) else { return [] }
        let request = VNDetectHumanHandPoseRequest()
        request.maximumHandCount = 2
        do { try VNImageRequestHandler(cgImage: crop).perform([request]) } catch { return [] }
        var readings: [Reading] = []
        for hand in request.results ?? [] {
            func point(_ name: VNHumanHandPoseObservation.JointName) -> CGPoint? {
                guard let joint = try? hand.recognizedPoint(name), joint.confidence >= 0.62 else { return nil }
                return CGPoint(x: area.minX + area.width * joint.location.x,
                               y: area.maxY - area.height * joint.location.y)
            }
            guard let wrist = point(.wrist) else { continue }
            let ranked = targets.map { ($0.0, hypot($0.1.x - wrist.x, $0.1.y - wrist.y)) }.sorted { $0.1 < $1.1 }
            guard ranked[0].1 < pad * 0.25, ranked[1].1 - ranked[0].1 > pad * 0.075 else { continue }
            readings.append(.init(ms: frame.tMs, side: ranked[0].0, wrist: wrist, thumb: point(.thumbTip),
                                  index: point(.indexTip), middle: point(.middleTip), little: point(.littleTip),
                                  knuckle: point(.middleMCP)))
        }
        return readings.count == 2 && readings[0].side == readings[1].side ? [] : readings
    }

    func checks(side: ShootingSide, release: Int?) -> [ShotCoach.Check] {
        let set = readings.filter { $0.side == side && $0.ms <= (release ?? -1) && $0.spread != nil }
        let guide = readings.filter { $0.side != side && $0.thumb != nil && $0.index != nil }
        let finish = readings.filter { $0.side == side && $0.ms >= (release ?? .max) && $0.middle != nil }
        let ratios = set.compactMap(\.spread).sorted()
        let clear = ratios.count >= 3
        let spread = clear ? String(format: "Visible index-to-pinky span was %.1f× palm length across %d frames. Grip pressure is unknown.",
                                    ratios[ratios.count / 2], ratios.count) :
            "Finger spacing is unclear. Check that the ball sits on the finger pads without squeezing it."
        let guideClear = guide.count >= 3
        let finishClear = finish.count >= 3
        return [
            .init(id: .support, level: clear ? .observed : .manual, message: spread,
                  drill: "For smaller hands, spread your fingers comfortably behind and under the ball. Try 5 close shots. See whether light guide-hand support helps you lift without twisting.",
                  ms: set.last?.ms ?? release.map { max(0,$0-100) }),
            .init(id: .guide, level: guideClear ? .observed : .manual,
                  message: guideClear ? "Guide thumb and index visible in \(guide.count) frames. Check for a push as the hands separate." :
                    "The guide thumb is unclear. Film closer from the front to check for a last-second flick.",
                  drill: "Try 5 shots with the guide hand resting on the side. Let it peel away without pushing across the ball.",
                  ms: guide.min { abs($0.ms - (release ?? 0)) < abs($1.ms - (release ?? 0)) }?.ms ?? release),
            .init(id: .finish, level: finishClear ? .observed : .manual,
                  message: finishClear ? "Shooting fingertips visible in \(finish.count) finish frames. Compare the finish with your target line." :
                    "A single shot cannot establish a left–right pattern. Check your fingertip direction across several attempts.",
                  drill: "Shoot 10 from one spot. Hold the wrist relaxed toward the rim for one beat. Compare left and right misses before changing your grip.",
                  ms: finish.last?.ms ?? release.map { $0+100 })
        ]
    }
}
