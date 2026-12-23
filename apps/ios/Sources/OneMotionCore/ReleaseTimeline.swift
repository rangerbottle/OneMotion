import Foundation

/// Position 0 is always the estimated release of each source. Only common
/// support is playable. Clocks are never stretched to match a different shot.
struct ReleaseTimeline: Sendable {
    struct Clip: Sendable {
        let track: PlayerTrack
        let anchor: Int
        var range: ClosedRange<Int>? {
            guard let first = track.frames.first, let last = track.frames.last,
                  track.fps > 0, first.tMs <= anchor, anchor <= last.tMs,
                  track.frame(at: Double(anchor)) != nil else { return nil }
            return (first.tMs-anchor)...(last.tMs-anchor)
        }
        func at(_ offset: Int) -> PoseFrame? { track.frame(at: Double(anchor+offset)) }
    }
    let a, b: Clip
    let span: ClosedRange<Int>
    let offsets: [Int]

    init?(_ a: Clip, _ b: Clip) {
        guard let x = a.range, let y = b.range else { return nil }
        let start = max(-900, x.lowerBound, y.lowerBound)
        let end = min(350, x.upperBound, y.upperBound)
        guard start <= 0, end >= 0 else { return nil }
        self.a = a
        self.b = b
        span = start...end
        // At most 39 paired samples, including exactly zero even for VFR inputs.
        let ticks = ((start*30/1000)...(end*30/1000)).map { Int((Double($0)*1000/30).rounded()) }
        offsets = ticks.filter { a.at($0) != nil && b.at($0) != nil }
    }

    func nearest(_ offset: Int) -> Int? {
        offsets.min { abs($0-offset) < abs($1-offset) }
    }
}
