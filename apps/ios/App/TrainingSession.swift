import AVFoundation
import Photos
import PhotosUI
import SwiftUI

/// Training stays local. Long movies never enter the remote single-shot workflow.
@MainActor @Observable
final class TrainingSession {
    enum Stage { case setup, requesting, countdown, recording, finishing, reading, review }
    enum SaveState: Equatable {
        case none, saving, saved, pending, imported
    }
    let camera: Camera
    let playback = Playback()
    let store = WorkoutStore()
    private(set) var stage = Stage.setup
    private(set) var saveState = SaveState.none
    private(set) var workout: Workout
    private(set) var observation: CourtObservation?
    private(set) var remaining = 0
    private(set) var time = 0.0
    private(set) var fileURL: URL?
    var error: String?
    private var freeBytes: Int64?
    var quality = UserDefaults.standard.string(forKey: "workoutQuality").flatMap(RecordingQuality.init(rawValue:)) ?? .detail {
        didSet { UserDefaults.standard.set(quality.rawValue, forKey: "workoutQuality") }
    }
    var storageWarning: String? { RecordingGuard.warning(freeBytes, quality: quality) }
    private var photoPermissionMessage: String?
    private(set) var recordingNotice: String?
    var showLines = true
    var draftCorners: [CourtPoint] = []
    private var fallbackCorners: [CourtPoint] = []
    var acceptsDraft: Bool {
        canFit && draftCorners != fallbackCorners && CourtCalibration(corners: draftCorners,rim:nil) != nil
    }
    private(set) var proposedMap: CourtCalibration?
    private var lastProposalTime = -1.0
    private(set) var captureMap: CourtCalibration?
    var fitting: Bool { draftCorners.count == 4 }
    var canFit: Bool { observation?.rim != nil && stage == .setup }

    func fitCourt() {
        guard canFit, let rim = observation?.rim else { return }
        pinning = false
        showLines = true
        fallbackCorners = CourtCalibration.guide(rim)
        draftCorners = captureMap?.corners ?? proposedMap?.corners ?? fallbackCorners
    }

    func saveCourt() {
        guard acceptsDraft, let frame = observation, let rim = frame.rim,
              var map = CourtCalibration(corners: draftCorners, rim: rim) else { return }
        map.frameAspect = frame.aspect
        captureMap = map
        draftCorners = []
    }

    func resetCourt() {
        draftCorners = []
        proposedMap = nil
        captureMap = nil
        lastProposalTime = -1
    }

    private var lastBatch: RangeEdit?
    var canUndoRanges: Bool { (lastBatch?.count ?? 0) > 0 }

    func markRanges(_ ids: Set<UUID>, points: Int, overwrite: Bool) {
        guard stage == .review,
              let edit = RangeEdit.apply(to: &workout, ids: ids, points: points, overwrite: overwrite) else { return }
        lastBatch = edit
        persist()
    }

    func undoRanges() {
        guard stage == .review, let edit = lastBatch else { return }
        edit.undo(in: &workout)
        lastBatch = nil
        persist()
    }

    func range(_ id: UUID, _ points: Int?) {
        guard stage == .review, let i = workout.attempts.firstIndex(where: { $0.id == id }) else { return }
        lastBatch?.exclude(id)
        workout.attempts[i].rangeOverride = points
        persist()
    }
    var pinning = false
    var pinWidth = 0.085
    var editing: Attempt?
    private(set) var handoff = WorkoutHandoff()
    var focusedShot: UUID?
    enum Panel: String, CaseIterable { case trends = "Summary", shots = "Shots", reels = "Reels", court = "Court" }
    var panel = Panel.trends
    var showingCoach = false
    var coachQuestion: String?
    private var scanning: Task<Void, Never>?
    private(set) var scanned = 0
    private(set) var targetCount = 0
    private(set) var unavailable = 0
    var scanningForm: Bool { scanning != nil }
    var showingFilm = false
    var calibrating = false
    var locating: Attempt?
    private(set) var mapping = false
    private var mappingTask: Task<Void, Never>?
    let comparison = ShotComparison()
    var inForeground = true
    var previewingSample = false
    var sampleImage: CGImage?
    private var timer: Task<Void, Never>?
    private var importTask: Task<Void, Never>?
    private var imported: WorkoutImport?
    private(set) var linkingMovie = false
    private var epoch = UUID()
    private var backgroundID: UIBackgroundTaskIdentifier = .invalid
    private var recorder: LiveRecorder { camera.engine.live }
    var recording: Bool { stage == .recording }
    var canLeave: Bool { (stage == .setup || stage == .review) && saveState != .saving }
    private(set) var totals = ShotTotals([])
    private var nextCheckpoint = 1.0

    init(camera: Camera, drill: Drill, hinge: PracticeFlow.Hinge? = nil) {
        self.camera = camera
        workout = Workout(drillID: drill.id)
        if let hinge { _ = handoff.change(from: nil, to: hinge, automatic: false, recording: false) }
    }

    init(camera: Camera, saved: Workout) {
        self.camera = camera
        workout = saved
        totals = saved.totals
        stage = .review
        handoff.show()
        let pending = store.video(saved.id)
        let replay = store.replay(saved.id)
        if FileManager.default.fileExists(atPath: replay.path) && !FileManager.default.fileExists(atPath: pending.path) {
            saveState = .imported
            fileURL = replay
            playback.load(replay, duration: saved.duration)
        } else if saved.savedToPhotos != true, FileManager.default.fileExists(atPath: pending.path) {
            saveState = .pending
            fileURL = pending
            playback.load(pending, duration: saved.duration)
        }
    }

    func linkMovie(_ item: PhotosPickerItem) {
        guard stage == .review, fileURL == nil, !linkingMovie else { return }
        linkingMovie = true
        error = nil
        importTask = Task {
            defer { linkingMovie = false }
            do {
                guard workout.photosIdentifier == nil || item.itemIdentifier == workout.photosIdentifier else {
                    throw PracticeError.unavailable("Choose the original recording for this drill.")
                }
                guard let file = try await item.loadTransferable(type: WorkoutImport.self) else { throw PracticeError.clip }
                let asset = AVURLAsset(url: file.url)
                let duration = try await asset.load(.duration).seconds
                guard workout.matchesMovie(identifier: item.itemIdentifier, seconds: duration),
                      try await !asset.loadTracks(withMediaType: .video).isEmpty else {
                    throw PracticeError.unavailable("The movie does not match this drill. Select the untrimmed original.")
                }
                try Task.checkCancellation()
                imported = file
                fileURL = file.url
                saveState = .imported
                playback.load(file.url, duration: duration)
                if let map = workout.calibration { calibrate(map) }
            } catch {
                if !Task.isCancelled { self.error = error.localizedDescription }
            }
        }
    }

    func foldChanged(from previous: PracticeFlow.Hinge?, to current: PracticeFlow.Hinge,
                     automatic: Bool, degrees: Double?) {
        if current == handoff.hinge && !(current == .partial && handoff.showsReceipt) { return }
        let shouldStop = handoff.change(from: previous, to: current, automatic: automatic,
                                        recording: recording, degrees: degrees,
                                        finishOnOpen: UserDefaults.standard.bool(forKey: "finishDrillOnOpen"))
        if shouldStop { stop() }
    }

    func showSummary() {
        handoff.show()
        showingFilm = false
        focusedShot = nil
        comparison.select(nil)
        playback.pause()
        playback.player.currentItem?.forwardPlaybackEndTime = .invalid
    }

    func reviewForm(_ shot: Attempt) {
        review(shot)
        if focusedShot == shot.id && comparison.current == nil { comparison.analyzeOnDevice(self) }
    }

    func review(_ shot: Attempt?) {
        cancelScan()
        guard stage == .review, let item = playback.player.currentItem else { return }
        playback.pause()
        showingFilm = true
        focusedShot = shot?.id
        comparison.select(shot?.id, window: currentWindow)
        item.forwardPlaybackEndTime = .invalid
        if let window = currentWindow {
            item.forwardPlaybackEndTime = .init(seconds: window.end, preferredTimescale: 60000)
            if let anchor = comparison.current?.coach?.release {
                comparison.inspect(anchor, matching: "release", in: self)
                return
            }
            playback.seek(to: window.start)
            playback.toggle()
        }
    }

    var currentWindow: ShotWindow? {
        guard let index = workout.attempts.firstIndex(where: { $0.id == focusedShot }) else { return nil }
        return ShotWindow(workout: workout, index: index)
    }

    func jumpToContact() {
        guard let shot = workout.attempts.first(where: { $0.id == focusedShot }) else { return }
        comparison.pause()
        playback.seek(to: shot.seconds)
    }

    func locate(_ id: UUID, at location: CourtPoint?) {
        guard let index = workout.attempts.firstIndex(where: { $0.id == id }) else { return }
        lastBatch?.exclude(id)
        workout.attempts[index].location = location
        workout.attempts[index].rangeOverride = nil
        persist()
    }

    func recordCoach(_ coach: ShotCoach, for id: UUID) {
        guard let i = workout.attempts.firstIndex(where: { $0.id == id }) else { return }
        workout.attempts[i].coaching = ShotCoach.Summary(coach)
        persist()
    }

    /// Serial, cancellable on-device pass. Keep only evidence summaries.
    /// Changing focus or backgrounding releases the decoder before another review.
    func scanForm() {
        guard stage == .review, let fileURL, scanning == nil else { return }
        let snapshot = workout
        let pending = snapshot.attempts.indices.filter { snapshot.attempts[$0].coaching?.timingChecked != true }
        scanned = 0
        unavailable = 0
        targetCount = pending.count
        scanning = Task {
            defer {
                if !Task.isCancelled {
                    scanning = nil
                    persist()
                }
            }
            for index in pending {
                guard !Task.isCancelled else { return }
                let shot = snapshot.attempts[index]
                if let window = ShotWindow(workout: snapshot, index: index) {
                    let local = try? await LocalShot.analyze(fileURL, window: window, attempt: shot.path.isEmpty ? nil : shot)
                    guard !Task.isCancelled else { return }
                    if let local, let i = workout.attempts.firstIndex(where: { $0.id == shot.id }),
                       ShotWindow(workout: workout, index: i) == window {
                        workout.attempts[i].coaching = ShotCoach.Summary(local.coach)
                    } else { unavailable += 1 }
                } else { unavailable += 1 }
                scanned += 1
                if scanned % 20 == 0 { persist() }
            }
        }
    }

    func cancelScan() {
        guard let task = scanning else { return }
        task.cancel()
        scanning = nil
        persist()
    }

    func calibrate(_ calibration: CourtCalibration?) {
        cancelScan()
        mappingTask?.cancel()
        mapping = false
        workout.calibration = calibration
        persist()
        guard calibration != nil, let fileURL else { return }
        mapping = true
        mappingTask = Task {
            defer { if !Task.isCancelled { mapping = false } }
            let finder = StanceFinder(fileURL)
            for shot in workout.attempts where shot.stance == nil && shot.location == nil {
                guard !Task.isCancelled else { return }
                guard let time = shot.stanceTime else { continue }
                let stance = try? await finder.stance(at: time)
                guard let stance, !Task.isCancelled,
                      let index = workout.attempts.firstIndex(where: { $0.id == shot.id }),
                      workout.attempts[index].location == nil else { continue }
                workout.attempts[index].feet = stance.midpoint
                workout.attempts[index].stance = stance
            }
            if !Task.isCancelled { persist() }
        }
    }

    func prepare(flip: Bool = false) {
        guard stage == .setup, inForeground else { return }
        pinning = false
        resetCourt()
        camera.training = true
        camera.lockedForTraining = false
        epoch = UUID()
        let ticket = epoch
        observation = nil
        Task {
            let bytes = await Task.detached(priority: .utility) {
                RecordingGuard.capacity(.temporaryDirectory)
            }.value
            if ticket == epoch { freeBytes = bytes }
        }
        recorder.monitor { [weak self] result, capturing in
            guard let self, ticket == self.epoch else { return }
            if capturing || self.stage == .setup { self.consume(result) }
        }
        camera.resume(flip: flip)
    }

    func pin(_ center: CourtPoint?) {
        resetCourt()
        recorder.pin(center.map { Basket(center: $0, width: pinWidth) })
        pinning = false
    }

    func shutter(delay: Int) {
        if recording { stop(); return }
        if stage == .countdown { cancelTimer(); return }
        guard stage == .setup, camera.status == .live else { return }
        error = nil
        pinning = false
        stage = .requesting
        timer = Task {
            // Request only the right to add videos. A denied prompt leaves an in-app copy.
            _ = await PHPhotoLibrary.requestAuthorization(for: .addOnly)
            guard inForeground, !Task.isCancelled else { cancelTimer(); return }
            remaining = delay
            stage = .countdown
            while remaining > 0 {
                do { try await Task.sleep(for: .seconds(1)) } catch { return }
                remaining -= 1
            }
            guard camera.status == .live, inForeground else { cancelTimer(); return }
            start()
        }
    }

    func cancelTimer() {
        timer?.cancel()
        remaining = 0
        if stage == .countdown || stage == .requesting { stage = .setup }
    }

    private func start() {
        do {
            if let reason = RecordingGuard.stopReason(silence: 0,
                    critical: ProcessInfo.processInfo.thermalState == .critical,
                    freeBytes: RecordingGuard.capacity(.temporaryDirectory)) {
                throw PracticeError.unavailable(reason == .storage ? "Free up space before recording." : reason.rawValue)
            }
            var record = Workout(drillID: workout.drillID)
            record.calibration = captureMap
            let url = try store.start(record)
            workout = record
            totals = ShotTotals([])
            nextCheckpoint = 1
            time = 0
            stage = .recording
            camera.lockedForTraining = true
            recorder.start(url: url, quality: quality) { [weak self] result in
                guard let self else { return }
                self.complete(result, url: url)
            }
        } catch {
            stage = .setup
            self.error = error.localizedDescription
        }
    }

    private func consume(_ result: CourtObservation) {
        observation = result
        if (stage == .setup || stage == .recording), let map = captureMap, let rim = result.rim,
           !map.matches(rim,aspect:result.aspect) {
            resetCourt()
            if stage == .recording { recordingNotice = "Camera moved. Recheck shot ranges." }
        }
        if stage == .setup {
            if let map = proposedMap, captureMap == nil, let rim = result.rim,
               !map.matches(rim, aspect: result.aspect) { resetCourt() }
            if !fitting, captureMap == nil, let rim = result.rim,
               result.seconds - lastProposalTime >= 0.5 {
                lastProposalTime = result.seconds
                if var map = CourtCalibration.proposal(result.lines, rim: rim) {
                    map.frameAspect = result.aspect
                    proposedMap = map
                }
            }
        }
        guard recording || stage == .finishing || stage == .reading else { return }
        time = result.seconds
        if let shot = result.event {
            log(shot)
        } else if recording && time >= nextCheckpoint {
            checkpoint()
        }
    }

    private func log(_ shot: Attempt) {
        let merged = workout.logLive(shot, duration: time)
        totals = workout.totals
        checkpoint(merged)
    }

    private func checkpoint(_ shot: Attempt? = nil, removing: UUID? = nil) {
        nextCheckpoint = time + 10
        let change = WorkoutStore.Change(seconds: time, attempt: shot, removed: removing)
        let id = workout.id
        store.enqueue({ [store] in try store.append(change, to: id) }, failure: logFailure)
    }

    func stop() {
        guard recording else { return }
        handoff.finish()
        stage = .finishing
        recorder.stop()
    }

    func interrupted() {
        cancelTimer()
        if recording {
            recordingNotice = "Recording was interrupted. Check the saved portion."
            stop()
        }
    }

    func background() {
        cancelScan()
        inForeground = false
        playback.pause()
        comparison.pause()
        if backgroundID == .invalid && (recording || stage == .finishing || saveState == .saving) {
            backgroundID = UIApplication.shared.beginBackgroundTask(withName: "Save workout") { [weak self] in
                self?.endBackgroundTask()
            }
        }
        interrupted()
        if stage == .setup { camera.suspend() }
    }

    func resume() {
        inForeground = true
        if stage == .setup { prepare() }
    }

    private func endBackgroundTask() {
        guard backgroundID != .invalid else { return }
        UIApplication.shared.endBackgroundTask(backgroundID)
        backgroundID = .invalid
    }

    private func complete(_ result: Result<String, Error>, url: URL) {
        handoff.finish()
        camera.suspend()
        epoch = UUID()
        stage = .finishing
        previewingSample = false
        sampleImage = nil
        Task {
            defer { endBackgroundTask() }
            let duration = try? await AVURLAsset(url: url).load(.duration).seconds
            let hasMovie = duration.map { $0 > 0 && $0.isFinite } ?? false
            workout.duration = hasMovie ? duration ?? time : time
            persist()
            stage = .review
            if case let .failure(error) = result { recordingNotice = error.localizedDescription }
            guard hasMovie else {
                self.error = self.error ?? "Movie unavailable. Your shot log was kept."
                return
            }
            fileURL = url
            playback.load(url, duration: workout.duration)
            if let event = workout.attempts.first { playback.seek(to: event.seconds) }
            saveState = .pending
            if let map = workout.calibration { calibrate(map) }
            AccountSync.shared.stage(url, for: workout.id)
            await saveToPhotos()
        }
    }

    func saveToPhotos() async {
        guard let url = fileURL, saveState == .pending else { return }
        saveState = .saving
        defer { endBackgroundTask() }
        do {
            let identifier = try await PhotoExporter.save(url)
            if error == photoPermissionMessage { error = nil }
            saveState = .saved
            workout.savedToPhotos = true
            workout.photosIdentifier = identifier
            persist()
        } catch {
            saveState = .pending
            photoPermissionMessage = error.localizedDescription
            self.error = error.localizedDescription
        }
    }

    func read(_ item: PhotosPickerItem) {
        guard stage == .setup else { return }
        stage = .reading
        camera.suspend()
        epoch = UUID()
        error = nil
        importTask = Task {
            do {
                guard let file = try await item.loadTransferable(type: WorkoutImport.self) else {
                    throw PracticeError.unavailable("Choose a MOV or MP4 workout.")
                }
                try Task.checkCancellation()
                imported = file
                try await process(file.url, identifier: item.itemIdentifier)
            } catch { failImport(error) }
        }
    }

    func cancelImport() {
        importTask?.cancel()
    }

    private func process(_ url: URL, identifier: String? = nil) async throws {
        let asset = AVURLAsset(url: url)
        let duration = try await asset.load(.duration).seconds
        let metadata = try? await asset.load(.creationDate)
        let recorded = try? await metadata?.load(.dateValue)
        guard duration.isFinite, duration > 0 else { throw PracticeError.unavailable("Empty movie.") }
        workout = Workout(drillID: workout.drillID, date: min(recorded ?? .now, .now),
                          duration: duration, photosIdentifier: identifier)
        fileURL = url
        playback.load(url, duration: duration)
        let id = workout.id
        let result = try await CourtImport.analyze(url: url) { [weak self] update in
            guard let self, self.workout.id == id, self.stage == .reading else { return }
            self.observation = update
            self.time = update.seconds
            if let event = update.event {
                self.workout.add(event)
                self.totals = self.workout.totals
            }
        }
        try Task.checkCancellation()
        workout.attempts = result
        totals = workout.totals
        saveState = .imported
        stage = .review
        previewingSample = false
        playback.seek(to: result.first?.seconds ?? 0)
        persist()
    }

    private func failImport(_ failure: Error) {
        playback.clear()
        fileURL = nil
        imported = nil
        error = failure is CancellationError ? nil : failure.localizedDescription
        workout = Workout(drillID: workout.drillID)
        totals = ShotTotals([])
        stage = .setup
        prepare()
    }

    func add(_ outcome: Outcome) {
        guard recording || stage == .review else { return }
        let timestamp = recording ? time : playback.position
        let attempt = Attempt(seconds: timestamp, outcome: outcome, manual: true)
        if recording { log(attempt); return }
        workout.add(attempt)
        totals = workout.totals
        persist()
    }

    func correct(_ id: UUID, to outcome: Outcome?) {
        guard recording || stage == .review else { return }
        workout.correct(id, to: outcome)
        totals = workout.totals
        if recording {
            if let edited = workout.attempts.first(where: { $0.id == id }) { checkpoint(edited) }
            else { checkpoint(removing: id) }
            return
        }
        if outcome == nil && focusedShot == id { showSummary() }
        persist()
    }

    func receive(_ updated: Workout, expected: SyncRecord?) {
        guard stage == .review, workout.id == updated.id, SyncRecord(workout) == expected else { return }
        if expected?.shots != updated.syncBase?.shots { lastBatch = nil }
        workout = updated
        totals = updated.totals
        if let focusedShot, !updated.attempts.contains(where: { $0.id == focusedShot }) { showSummary() }
    }

    private func persist() {
        if workout.syncOwner == nil { workout.syncOwner = AccountSync.shared.link?.account }
        AccountSync.shared.trigger()
        store.enqueue({ [store, workout] in try store.save(workout) }, failure: logFailure)
    }

    private func logFailure() {
        error = "Shot log could not be saved. Check free storage."
    }

    func leave() {
        cancelScan()
        importTask?.cancel()
        if mapping { persist() }
        mappingTask?.cancel()
        comparison.clear()
        epoch = UUID()
        camera.training = false
        camera.lockedForTraining = false
        camera.suspend()
        playback.clear()
        imported = nil
        // Only a confirmed Photos write permits removing our staging copy.
        if saveState == .saved { store.discardExport(workout.id) }
        fileURL = nil
    }

    #if DEBUG && targetEnvironment(simulator)
    func attachDemoVideo(_ url: URL) async throws {
        let duration = try await AVURLAsset(url: url).load(.duration).seconds
        guard workout.matchesMovie(identifier: nil, seconds: duration) else { throw PracticeError.clip }
        fileURL = url
        playback.load(url, duration: duration)
        saveState = .imported
    }

    /// Feed real local pixels to the same serial encoder and bounded vision worker
    /// used by the camera. No media or camera substitute ships in Release.
    func simulate(_ fixture: URL, record: Bool) async {
        do {
            if record {
                previewingSample = true
                recorder.samplePreview { [weak self] image in self?.sampleImage = image }
                start()
                let source = recorder
                try await CourtReader.read(fixture, pace: true) { @Sendable sample, _, _ in
                    source.feed(sample)
                }
                stop()
            } else {
                stage = .reading
                try await process(fixture)
            }
        } catch {
            if recording { stop() } else { failImport(error) }
        }
    }
    #endif
}
