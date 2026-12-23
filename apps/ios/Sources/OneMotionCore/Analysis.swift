import Foundation

struct Report: Decodable, Sendable {
    struct Quality: Decodable, Sendable {
        let status: String
        let reasons: [String]
        let guidance: [String]?
    }
    struct Phase: Decodable, Identifiable, Sendable {
        let phase: String
        let startMs: Int
        let anchorMs: Int?
        let degraded, censored: Bool
        var id: String { phase }
        var time: Int { anchorMs ?? startMs }
        var title: String {
            phase == "follow_through" ? "Finish" : phase.capitalized
        }
    }
    struct Metric: Decodable, Identifiable, Sendable {
        let name: String
        let value, benchmarkMedian: Double?
        let reliable: Bool
        let unavailableReason: String?
        var id: String { name }
        var title: String {
            switch name {
            case "elbow_angle_at_release_deg": "Elbow at release"
            case "follow_through_hold_s": "Follow-through"
            case "hip_shoulder_offset_ratio": "Hip–shoulder offset"
            case "knee_flexion_deg": "Knee flexion"
            case "release_angle_deg": "Release angle"
            case "set_point_ratio": "Set point"
            case "shot_tempo_s": "Shot tempo"
            default: name.replacingOccurrences(of: "_", with: " ").capitalized
            }
        }

        func display(_ number: Double?) -> String {
            guard reliable, let number else { return "—" }
            if name.hasSuffix("_deg") { return String(format: "%.1f°", number) }
            if name.hasSuffix("_s") { return String(format: "%.2fs", number) }
            return String(format: "%.2f", number)
        }
    }
    struct Feedback: Decodable, Sendable {
        let message, cue: String
    }

    let analysisId: String
    let similarityScore, formScore, timingScore: Double?
    let timingReliable: Bool
    let phases: [Phase]
    let metrics: [Metric]
    let feedback: [Feedback]
    let quality, captureQuality: Quality?

    var release: Phase? { phases.first { $0.phase == "release" && !$0.degraded && $0.anchorMs != nil } }
}

struct PoseFrame: Decodable, Sendable {
    struct Joint: Decodable, Sendable {
        let name: String
        let x, y, confidence: Double
    }
    let tMs: Int
    let keypoints: [Joint]

    var visible: [String: Joint] {
        var points = [String: Joint]()
        for joint in keypoints where joint.confidence >= 0.5 {
            points[joint.name] = joint
        }
        return points
    }
}

struct PlayerTrack: Decodable, Sendable {
    let frames: [PoseFrame]
    let fps: Double
    var width: Int?
    var height: Int?

    /// Use real frame times, including in variable-rate movies and around dropped frames.
    func step(from milliseconds: Double, forward: Bool) -> Int {
        if forward {
            return (frames.first { Double($0.tMs) > milliseconds + 0.5 } ?? frames.last)?.tMs ?? 0
        }
        return (frames.last { Double($0.tMs) < milliseconds - 0.5 } ?? frames.first)?.tMs ?? 0
    }

    /// Pick the nearest source frame. Don't freeze the last valid pose across gaps.
    func frame(at milliseconds: Double) -> PoseFrame? {
        guard fps > 0, milliseconds.isFinite, !frames.isEmpty else { return nil }
        var low = 0, high = frames.count
        while low < high {
            let mid = (low + high) / 2
            if Double(frames[mid].tMs) < milliseconds { low = mid + 1 }
            else { high = mid }
        }
        let before = frames[max(low - 1, 0)]
        let after = frames[min(low, frames.count - 1)]
        let best = milliseconds - Double(before.tMs) < Double(after.tMs) - milliseconds ? before : after
        return abs(Double(best.tMs) - milliseconds) <= (500 / fps + 1) ? best : nil
    }
}
