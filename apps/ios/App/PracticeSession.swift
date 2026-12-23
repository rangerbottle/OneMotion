import AVFoundation
import PhotosUI
import SwiftUI

@MainActor @Observable
final class PracticeSession {
    private(set) var flow = PracticeFlow()
    private(set) var drill: Drill?
    private(set) var training: TrainingSession?
    private(set) var hinge: PracticeFlow.Hinge?
    var showHistory = false
    let camera = Camera()
    let playback = Playback()
    private(set) var shot: ShotFile?
    let reference = Playback()
    private(set) var local: LocalShot?
    private(set) var report: Report?
    private var reportedFilm: ReferenceFilm?
    var film: ReferenceFilm? { report == nil ? (local == nil ? nil : ReferenceFilm.local) : reportedFilm }
    var release: Int? { report == nil ? local?.coach.release : report?.release?.time }
    private(set) var track: PlayerTrack?
    private(set) var service: AnalysisService?
    var countdown = 0
    var startedAt = Date()
    var message: String?
    var trackError = false
    var showSettings = false
    var confirmDiscard = false
    var showPose = true
    var active = true
    private var timer: Task<Void, Never>?
    private var analysis: Task<Void, Never>?
    private var replay: Task<Void, Never>?
    #if DEBUG && targetEnvironment(simulator)
    var sampleMonitor = false
    var previewWidth: CGFloat?
    let demoMode = ProcessInfo.processInfo.arguments.contains("-duoDemo")
    var demoAngle = 0.0
    var demoComplete = false
    var demoCaption = "Cover display   ·   Choose a drill"
    #endif

    var endpoint: String {
        didSet {
            if oldValue != endpoint { training?.comparison.clear() }
            UserDefaults.standard.set(endpoint, forKey: "server")
        }
    }
    var webEndpoint: String {
        didSet { UserDefaults.standard.set(webEndpoint, forKey: "webServer") }
    }

    init() {
        #if targetEnvironment(simulator)
        let initial = ProcessInfo.processInfo.environment["ONEMOTION_API"] ?? ""
        let initialWeb = ProcessInfo.processInfo.environment["ONEMOTION_WEB"] ?? ""
        #else
        let initial = ""
        let initialWeb = ""
        #endif
        endpoint = UserDefaults.standard.string(forKey: "server") ?? initial
        webEndpoint = UserDefaults.standard.string(forKey: "webServer") ?? initialWeb
    }

    func select(_ drill: Drill, continuous: Bool = false) {
        guard flow.stage == .drills, training == nil else { return }
        UserDefaults.standard.set(drill.id, forKey: "latestDrill")
        if continuous {
            let workout = TrainingSession(camera: camera, drill: drill, hinge: hinge)
            training = workout
            workout.prepare()
            return
        }
        self.drill = drill
        dispatch(.select)
        camera.resume()
    }

    func reopen(_ saved: Workout) {
        guard flow.stage == .drills, training == nil else { return }
        showHistory = false
        training = TrainingSession(camera: camera, saved: saved)
    }

    func closeTraining() {
        guard let training, training.canLeave else { return }
        training.leave()
        self.training = nil
    }

    func dispatch(_ event: PracticeFlow.Event) {
        switch flow.send(event) {
        case .finishCapture: camera.engine.stop()
        case .analyze: analyzeOnDevice()
        case .upload: upload()
        case nil: break
        }
        if !flow.showingReport { reference.pause() }
    }

    func foldChanged(from previous: PracticeFlow.Hinge?, to current: PracticeFlow.Hinge,
                     automatic: Bool, degrees: Double? = nil) {
        if hinge != current { hinge = current }
        let enabled = automatic && active && !showSettings && !confirmDiscard
        if let training {
            training.foldChanged(from: previous, to: current, automatic: enabled, degrees: degrees)
            return
        }
        if let event = current.transition(from: previous, enabled: enabled) { dispatch(event) }
    }

    func shutter(delay: Int) {
        switch flow.stage {
        case .recording: dispatch(.stop)
        case .countdown: cancelCountdown()
        case .monitor where camera.status == .live:
            message = nil
            if delay == 0 { record(); return }
            countdown = delay
            dispatch(.startTimer)
            timer = Task {
                do {
                    while countdown > 0 {
                        try await Task.sleep(for: .seconds(1))
                        countdown -= 1
                    }
                    record()
                } catch {}
            }
        default: break
        }
    }

    func cancelCountdown() {
        timer?.cancel()
        countdown = 0
        dispatch(.cancelTimer)
    }

    private func record() {
        guard active, camera.status == .live else { cancelCountdown(); return }
        startedAt = Date()
        dispatch(.record)
        camera.engine.record(angle: camera.captureAngle) { [weak self] result in
            guard let self else { return }
            Task {
                do { try await self.accept(result.get()) }
                catch { self.failCapture(error) }
            }
        }
    }

    func pick(_ item: PhotosPickerItem) async {
        guard flow.stage == .monitor else { return }
        message = nil
        dispatch(.pick)
        camera.suspend()
        do {
            guard let file = try await item.loadTransferable(type: ShotFile.self) else { throw PracticeError.clip }
            try await accept(file)
        } catch { failCapture(error) }
    }

    private func accept(_ file: ShotFile) async throws {
        let seconds = try await file.validatedDuration()
        camera.suspend()
        playback.load(file.url, duration: seconds)
        shot = file
        message = nil
        dispatch(.ready)
    }

    private func failCapture(_ error: Error) {
        dispatch(.captureFailed)
        message = error.localizedDescription
        if active { camera.resume() }
    }

    func reset(leave: Bool) {
        guard !flow.busy else { return }
        analysis?.cancel()
        replay?.cancel()
        camera.suspend()
        playback.clear()
        reference.clear()
        local = nil
        shot = nil
        report = nil
        reportedFilm = nil
        track = nil
        service = nil
        message = nil
        trackError = false
        showPose = true
        dispatch(leave ? .leave : .discard)
        if leave { drill = nil }
        else if active { camera.resume() }
    }

    func background() {
        active = false
        if let training { training.background(); return }
        if flow.stage != .review { dispatch(.closed) }
        playback.pause()
        reference.pause()
        cancelCountdown()
        if flow.stage == .recording { dispatch(.stop) }
        if flow.stage == .monitor { camera.suspend() }
    }

    func resume() {
        guard !active else { return }
        active = true
        if let training { training.resume(); return }
        if flow.stage == .monitor { camera.resume() }
    }

    private func analyzeOnDevice() {
        guard let shot else { return }
        message = nil
        analysis = Task {
            do {
                let result = try await LocalShot.analyze(shot.url)
                guard !Task.isCancelled, self.shot === shot else { return }
                local = result
                showLocal()
                dispatch(.succeeded)
            } catch {
                guard !Task.isCancelled, self.shot === shot else { return }
                message = error.localizedDescription
                dispatch(.failed)
            }
        }
    }

    func showLocal() {
        guard let local else { return }
        replay?.cancel()
        report = nil
        reportedFilm = nil
        service = nil
        trackError = false
        track = local.track
        reference.load(film)
        if flow.showingReport, !playback.playing, let ms = local.coach.release {
            inspect(ms, phase: "release")
        }
    }

    func inspect(_ ms: Int, phase: String) {
        playback.seek(to: Double(ms) / 1000)
        reference.align(film, phase: phase)
    }

    private func upload() {
        guard let shot else { return }
        message = nil
        analysis = Task {
            do {
                let client = try AnalysisService(server: Server(endpoint))
                try await client.check()
                try Task.checkCancellation()
                let result = try await client.analyze(file: shot.url)
                guard !Task.isCancelled, self.shot === shot else { return }
                reference.clear()
                service = client
                track = nil
                reportedFilm = nil
                report = result
                dispatch(.succeeded)
                if flow.showingReport, !playback.playing, let release = result.release {
                    playback.seek(to: Double(release.time) / 1000)
                }
                loadTrack()
            } catch {
                guard !Task.isCancelled, self.shot === shot else { return }
                message = error.localizedDescription
                dispatch(local == nil ? .failed : .succeeded)
            }
        }
    }

    func loadTrack() {
        guard let service, let report else { return }
        replay?.cancel()
        trackError = false
        replay = Task {
            do {
                let result = try await service.replay(id: report.analysisId)
                guard !Task.isCancelled, self.report?.analysisId == result.analysisId else { return }
                track = result.playerSequence
                reportedFilm = ReferenceFilm.remote(result,server:service.server,report:report)
                reference.load(reportedFilm)
            } catch {
                if !Task.isCancelled { trackError = true }
            }
        }
    }
}

#if DEBUG && targetEnvironment(simulator)
extension PracticeSession {
    /// Development builds can replay a fixture placed in this Simulator's own temporary directory.
    func runSimulatorScenario() async {
        if demoMode { try? await runDuoDemo(); return }
        let arguments = ProcessInfo.processInfo.arguments
        if arguments.contains("-longReview") {
            // Simulator layout fixture only. Nothing is saved on launch.
            var record = Workout(drillID: "five-spots", duration: 7200)
            for i in 0..<1200 {
                let result: Outcome = i % 47 == 0 ? .review : (i * 73) % 100 < 66 - i / 60 ? .made : .missed
                let angle = Double(i % 175) / 174 * .pi
                let radius = 0.28 + Double((i * 17) % 41) / 250
                let spot = CourtPoint(x: 0.5 + radius * cos(angle), y: 0.11 + radius * sin(angle))
                record.add(.init(seconds: Double(i*6)+3, outcome: result, location: spot))
            }
            reopen(record)
            return
        }
        if arguments.contains("-courtDemo") || arguments.contains("-courtRecord"),
           let drill = Drill.catalog.first(where: { $0.id == "five-spots" }) {
            select(drill, continuous: true)
            let fixture = FileManager.default.temporaryDirectory.appending(path: "fixture.mp4")
            await training?.simulate(fixture, record: arguments.contains("-courtRecord"))
            let serverCheck = arguments.contains("-coachCheck") && (try? Server(endpoint))?.url.host == "127.0.0.1"
            if serverCheck || arguments.contains("-localCheck"), let training {
                for _ in 0..<80 where training.stage != .review {
                    try? await Task.sleep(for: .milliseconds(75))
                }
                guard let shot = training.workout.attempts.first else { return }
                training.showSummary()
                training.review(shot)
                if serverCheck { training.comparison.compare(training, endpoint: endpoint) }
                else { training.comparison.analyzeOnDevice(training) }
            }
            return
        }
        let demo = arguments.contains("-practiceDemo")
        guard demo || arguments.contains("-monitor"),
              let drill = Drill.catalog.first(where: { $0.id == "five-spots" }),
              flow.stage == .drills else { return }
        if demo {
            previewWidth = 366
            try? await Task.sleep(for: .seconds(2))
        }
        select(drill)
        guard demo || arguments.contains("-clip") else { return }
        let fixture = FileManager.default.temporaryDirectory.appending(path: "fixture.mp4")
        do {
            let sample = try ShotFile.copy(from: fixture)
            if demo {
                let seconds = try await sample.validatedDuration()
                playback.load(sample.url, duration: seconds)
                sampleMonitor = true
                try await Task.sleep(for: .milliseconds(950))
                dispatch(.startTimer)
                for value in [3, 2, 1] {
                    countdown = value
                    try await Task.sleep(for: .seconds(1))
                }
                startedAt = Date()
                dispatch(.record)
                playback.toggle()
                try await Task.sleep(for: .seconds(seconds))
                playback.pause()
                dispatch(.stop)
                sampleMonitor = false
            } else {
                dispatch(.pick)
            }
            try await accept(sample)
            if demo {
                try await Task.sleep(for: .milliseconds(1400))
                withAnimation(.spring(response: 0.52, dampingFraction: 0.97)) {
                    previewWidth = 672
                }
            }
            if demo || arguments.contains("-unfold") {
                try await Task.sleep(for: .milliseconds(demo ? 160 : 750))
                foldChanged(from: .partial, to: .open, automatic: true)
            }
            if demo || arguments.contains("-refold") {
                for _ in 0..<160 {
                    if track != nil || trackError || flow.result == .failed { break }
                    try await Task.sleep(for: .milliseconds(100))
                }
            }
            if demo, let release {
                try await Task.sleep(for: .seconds(1.5))
                let anchor = Double(release) / 1000
                playback.seek(to: anchor - 1)
                playback.slowDown()
                playback.toggle()
                try await Task.sleep(for: .seconds(2.7))
                playback.seek(to: anchor)
            }
            if arguments.contains("-refold") {
                guard let frameCount = local?.track.frames.count else { return }
                let playhead = playback.position
                let playerItem = playback.player.currentItem
                try await Task.sleep(for: .milliseconds(800))
                foldChanged(from: .partial, to: .closed, automatic: true)
                try await Task.sleep(for: .milliseconds(900))
                foldChanged(from: .closed, to: .open, automatic: true)
                assert(flow.showingReport && local?.track.frames.count == frameCount && flow.result == .complete)
                assert(playback.position == playhead && playback.player.currentItem === playerItem)
            }
        } catch { failCapture(error) }
    }
}
#endif
