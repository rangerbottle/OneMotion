import Foundation

enum RecordingQuality: String, CaseIterable, Sendable {
    case compact = "Compact"
    case balanced = "Balanced"
    case detail = "Detail"

    func bitRate(hevc: Bool) -> Int {
        switch self {
        case .compact: hevc ? 480_000 : 950_000
        case .balanced: hevc ? 680_000 : 1_350_000
        case .detail: hevc ? 1_100_000 : 2_000_000
        }
    }

    func estimatedMB(hevc: Bool) -> Int { bitRate(hevc: hevc) * 7200 / 8_000_000 }
    var spaceBudget: Int64 { Int64(estimatedMB(hevc: false) * 2 + 370) * 1_000_000 }
}

/// Device-local guardrails. Budget for the H.264 fallback plus a Photos copy
/// and container overhead. A warning still lets the user record shorter sets.
struct RecordingGuard {
    static let reserve: Int64 = 160_000_000
    static let maxSilence = 5.0

    enum Reason: String, Error, LocalizedError {
        case stalled = "The camera stopped sending frames. Check the saved portion."
        case heat = "The phone got too hot. Let it cool before starting another drill."
        case storage = "Recording stopped to protect the file. Free up space before continuing."
        var errorDescription: String? { rawValue }
    }

    static func stopReason(silence: Double, critical: Bool, freeBytes: Int64?) -> Reason? {
        if critical { return .heat }
        if let freeBytes, freeBytes < reserve { return .storage }
        if silence >= maxSilence { return .stalled }
        return nil
    }

    static func capacity(_ url: URL) -> Int64? {
        try? url.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey])
            .volumeAvailableCapacityForImportantUsage
    }

    static func warning(_ bytes: Int64?, quality: RecordingQuality = .detail) -> String? {
        guard let bytes, bytes < quality.spaceBudget else { return nil }
        if bytes < reserve { return "Free up space to record." }
        return String(format: "Low storage for a 2-hour drill. Allow %.1f GB including Photos.",
                      ceil(Double(quality.spaceBudget)/1e8) / 10)
    }
}
