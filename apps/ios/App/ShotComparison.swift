import SwiftUI

@MainActor @Observable
final class ShotComparison {
    struct Entry {
        let report: Report?
        let player: PlayerTrack?
        let film: ReferenceFilm?
        let coach: ShotCoach?
        let window: ShotWindow
        let origin: Double
        var source: ShotCoach.Source = .server
    }

    let reference = Playback()
    private(set) var current: Entry?
    private(set) var busy = false
    private(set) var error: String?
    private(set) var phase: String?

    // Only local results may reopen automatically. Returning to a shot must
    // never start a server video stream, even if the device is now online.
    private var cache = [UUID: Entry]()
    private var recent = [UUID]()
    private var task: Task<Void, Never>?
    private var token = UUID()

    func select(_ id: UUID?, window: ShotWindow? = nil) {
        task?.cancel()
        token = UUID()
        busy = false
        error = nil
        phase = nil
        current = id.flatMap { cache[$0] }.flatMap { $0.window == window ? $0 : nil }
        reference.load(current?.film)
    }

    private func remember(_ entry: Entry, for id: UUID) {
        guard entry.report == nil else { return }
        recent.removeAll { $0 == id }
        recent.append(id)
        cache[id] = entry
        if recent.count > 4 { cache[recent.removeFirst()] = nil }
    }

    func analyzeOnDevice(_ session: TrainingSession) {
        run(session, server: nil)
    }

    func compare(_ session: TrainingSession, endpoint: String) {
        guard let server = try? Server(endpoint) else { return }
        run(session, server: server)
    }

    private func run(_ session: TrainingSession, server: Server?) {
        guard let id = session.focusedShot, let window = session.currentWindow,
              let source = session.fileURL, !busy,
              let shot = session.workout.attempts.first(where: { $0.id == id }) else { return }
        session.playback.pause()
        reference.pause()
        error = nil
        let ticket = token
        let cached = cache[id]
        busy = true
        task = Task { [weak self, weak session] in
            do {
                let entry: Entry
                if let server {
                    entry = try await Self.upload(source, window: window, shot: shot, server: server)
                } else if let cached, cached.window == window {
                    entry = cached
                } else {
                    let local = try await LocalShot.analyze(source, window: window, attempt: shot.path.isEmpty ? nil : shot)
                    entry = Entry(report: nil, player: local.track, film: ReferenceFilm.local,
                                  coach: local.coach, window: window, origin: local.origin, source: local.source)
                }
                guard let self, let session, self.token == ticket, !Task.isCancelled else { return }
                self.busy = false
                guard session.focusedShot == id, session.currentWindow == window else { return }
                self.current = entry
                self.remember(entry, for: id)
                self.reference.load(entry.film)
                self.phase = nil
                if let coach = entry.coach { session.recordCoach(coach, for: id) }
                if let ms = entry.coach?.release {
                    self.inspect(ms, matching: "release", in: session)
                } else {
                    session.playback.seek(to: entry.origin)
                }
            } catch {
                guard let self, self.token == ticket, !Task.isCancelled else { return }
                self.busy = false
                self.error = error.localizedDescription
            }
        }
    }

    private static func upload(_ source: URL, window: ShotWindow, shot: Attempt, server: Server) async throws -> Entry {
        let client = AnalysisService(server: server)
        try await client.check()
        try Task.checkCancellation()
        let file = try ShotFile(url: PracticeFiles.temporaryURL(ext: "mp4"))
        defer { withExtendedLifetime(file) {} }
        let origin = try await WorkoutClip.export(from: source, window: window, to: file.url)
        _ = try await file.validatedDuration()
        try Task.checkCancellation()
        let report = try await client.analyze(file: file.url)
        try Task.checkCancellation()
        let replay = try? await client.replay(id: report.analysisId)
        let coach = replay.map {
            ShotCoach(track: $0.playerSequence, releaseMS: report.release?.time,
                      flightMS: ShotCoach.flightAnchor(shot: shot, start: origin, track: $0.playerSequence,
                                                      poseMS: report.release?.time),
                      contactMS: shot.path.isEmpty ? nil : Int((shot.seconds-origin) * 1000))
        }
        return Entry(report: report, player: replay?.playerSequence,
                     film: replay.flatMap { ReferenceFilm.remote($0, server: server, report: report) },
                     coach: coach, window: window, origin: origin)
    }

    func jump(_ selected: Report.Phase, in session: TrainingSession) {
        if selected.phase == "release", let coach = current?.coach, coach.release == nil { return }
        let ms = selected.phase == "release" ? current?.coach?.release ?? selected.time : selected.time
        inspect(ms, matching: selected.phase, in: session)
    }

    func inspect(_ ms: Int, matching name: String, in session: TrainingSession) {
        guard let window = session.currentWindow else { return }
        phase = name
        let origin = current?.origin ?? window.start
        session.playback.seek(to: min(window.end, origin + Double(ms) / 1000))
        reference.align(current?.film, phase: name)
    }

    func pause() { reference.pause() }

    func clear() {
        cache.removeAll()
        recent.removeAll()
        select(nil)
    }
}
