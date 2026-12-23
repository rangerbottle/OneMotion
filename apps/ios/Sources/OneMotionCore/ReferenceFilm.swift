import CryptoKit
import Foundation

/// Playback and visual phase anchors only. Never treat the reference as a
/// population, or score a Vision track against keypoints from another model.
struct ReferenceFilm: Sendable {
    let url: URL
    let track: PlayerTrack
    let phases: [Report.Phase]
    var releaseAngles: ReleaseAngles?

    var duration: Double {
        Double(track.frames.last?.tMs ?? 0) / 1000 + 1 / max(1, track.fps)
    }

    func anchor(_ name: String) -> Double? {
        guard let phase = phases.first(where: { $0.phase == name }),
              !phase.degraded, !phase.censored, let ms = phase.anchorMs,
              ms >= 0, Double(ms)/1000 <= duration else { return nil }
        return Double(ms) / 1000
    }

    static func remote(_ replay: AnalysisService.Replay, server: Server, report: Report? = nil) -> Self? {
        let path = "/api/v1/templates/curry_v3/video"
        guard replay.templateVideoUrl == path, !replay.templateSequence.frames.isEmpty else { return nil }
        var film = Self(url: server.url.appending(path: path), track: replay.templateSequence, phases: replay.templatePhases)
        if let report, report.analysisId == replay.analysisId {
            film.releaseAngles = ReleaseAngles.from(report,reference:true)
        }
        return film
    }

    private struct Pins: Decodable {
        let video, benchmark: String
    }
    private struct Benchmark: Decodable {
        struct Provenance: Decodable { let canonicalSha256: String }
        struct Metric: Decodable { let median: Double?; let n: Int }
        let metrics: [String: Metric]?
        let version, canonicalVideoFilename: String
        let canonicalSequence: PlayerTrack
        let canonicalPhases: [Report.Phase]
        let provenance: Provenance
    }

    /// Only a private build can include these three signed resources. A missing
    /// or invalid reference leaves all on-device checks available. No fetch.
    static func bundled(in directory: URL?) -> Self? {
        guard let directory, directory.isFileURL else { return nil }
        let movie = directory.appending(path: "curry_v3_reference.mp4")
        let benchmark = directory.appending(path: "curry_v3.json")
        let manifest = directory.appending(path: "ReferenceManifest.json")
        guard let data = try? Data(contentsOf: manifest),
              let pins = try? JSONDecoder().decode(Pins.self, from: data),
              let json = verified(benchmark, digest: pins.benchmark),
              let value = try? AnalysisService.decode(Benchmark.self, from: json),
              value.version == "curry_v3", value.canonicalVideoFilename == movie.lastPathComponent,
              value.provenance.canonicalSha256 == pins.video,
              verified(movie, digest: pins.video) != nil,
              !value.canonicalSequence.frames.isEmpty, value.canonicalSequence.fps > 0 else { return nil }
        return makeFilm(value, movie: movie)
    }

    #if os(macOS) && SWIFT_PACKAGE
    // The local service has verified its manifest. Check the exact bytes passed
    // across the worker boundary before deriving any display samples.
    static func desktop(_ benchmark: URL, digest: String) -> Self? {
        guard let data = verified(benchmark,digest:digest),
              let value = try? AnalysisService.decode(Benchmark.self,from:data),
              value.version == "curry_v3", value.canonicalVideoFilename == "curry_v3_reference.mp4"
        else { return nil }
        return makeFilm(value, movie:benchmark.deletingLastPathComponent().deletingLastPathComponent()
            .appending(path:"raw_videos/curry/curry_v3_reference.mp4"))
    }
    #endif

    private static func makeFilm(_ value: Benchmark, movie: URL) -> Self? {
        var film = Self(url: movie, track: value.canonicalSequence, phases: value.canonicalPhases)
        // Use the benchmark pipeline's selected arm, not a hardcoded left or right.
        if let a = value.metrics?["release_angle_deg"], let b = value.metrics?["elbow_angle_at_release_deg"],
           a.n == 1, b.n == 1, let elevation = a.median, let elbow = b.median {
            film.releaseAngles = ReleaseAngles(forearm: elevation, elbow: elbow)
        }
        return film.anchor("release") == nil ? nil : film
    }

    private static func verified(_ file: URL, digest: String) -> Data? {
        guard let data = try? Data(contentsOf: file, options: .mappedIfSafe),
              SHA256.hash(data: data).map({ String(format: "%02x", $0) }).joined() == digest else { return nil }
        return data
    }

    static let local = bundled(in: Bundle.main.resourceURL)
}

/// A side-view visual check. The local pose anchor and the benchmark's
/// canonical anchor can differ from the server pipeline. No similarity score.
struct ReleaseAngles: Sendable {
    let forearm, elbow: Double

    static func from(_ report: Report, reference: Bool) -> Self? {
        guard report.captureQuality?.status != "fail", report.release?.censored == false else { return nil }
        func metric(_ name: String) -> Double? {
            guard let m = report.metrics.first(where: { $0.name == name }), m.reliable else { return nil }
            return reference ? m.benchmarkMedian : m.value
        }
        guard let arm = metric("release_angle_deg"), let elbow = metric("elbow_angle_at_release_deg") else { return nil }
        return .init(forearm: arm, elbow: elbow)
    }

    func matchingSide(_ track: PlayerTrack, time: Int) -> ShootingSide? {
        let matches = ShootingSide.allCases.compactMap { side -> (ShootingSide,Double)? in
            guard let other = Self(track: track, time: time, side: side) else { return nil }
            return (side,abs(elbow-other.elbow)+abs(forearm-other.forearm))
        }
        guard let best = matches.min(by: { $0.1 < $1.1 }), best.1 < 4 else { return nil }
        return best.0
    }

    fileprivate init?(forearm: Double, elbow: Double) {
        guard (0...90).contains(forearm), (0...180).contains(elbow) else { return nil }
        self.forearm = forearm
        self.elbow = elbow
    }

    init?(track: PlayerTrack, time: Int, side: ShootingSide) {
        guard let w = track.width, let h = track.height, w > 0, h > 0,
              let frame = track.frame(at: Double(time)), abs(frame.tMs - time) <= 45,
              let i = track.frames.firstIndex(where: { $0.tMs == frame.tMs }),
              i >= 2, i+2 < track.frames.count else { return nil }
        let frames = track.frames[i-2...i+2]
        guard zip(frames, frames.dropFirst()).allSatisfy({ (1...90).contains($1.tMs - $0.tMs) }) else { return nil }
        let points = frames.map(\.visible)
        func point(_ name: String) -> CGPoint? {
            var x = 0.0, y = 0.0
            for frame in points {
                guard let p = frame[name], p.confidence >= 0.60,
                      (0...1).contains(p.x), (0...1).contains(p.y) else { return nil }
                x += p.x
                y += p.y
            }
            return CGPoint(x: x * Double(w) / 5, y: y * Double(h) / 5)
        }
        guard let a = point(side.key + "_shoulder"), let b = point(side.key + "_elbow"),
              let c = point(side.key + "_wrist"), let hip = point(side.key + "_hip"),
              let other = point(side.opposite.key + "_shoulder") else { return nil }
        let torso = hip.y - a.y
        let upper = hypot(b.x-a.x, b.y-a.y), lower = hypot(c.x-b.x, c.y-b.y)
        guard torso >= Double(h)*0.055, abs(a.x-other.x) < 0.43*torso,
              c.y < b.y, b.y < a.y, upper > torso*0.18, lower > torso*0.18 else { return nil }
        let dot = (a.x-b.x)*(c.x-b.x) + (a.y-b.y)*(c.y-b.y)
        forearm = atan2(b.y-c.y, abs(c.x-b.x)) * 180 / .pi
        elbow = acos(min(1,max(-1,dot/(lower*upper)))) * 180 / .pi
    }
}
