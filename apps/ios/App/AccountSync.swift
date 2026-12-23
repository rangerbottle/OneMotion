import SwiftUI
import Security
@preconcurrency import BackgroundTasks

private enum DeviceCredential {
    private static var query: [String: Any] {
        [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: "app.onemotion.private-sync",
         kSecAttrAccount as String: "linked-device"]
    }
    static func read() -> SyncLink? {
        var q = query
        q[kSecReturnData as String] = true
        var item: CFTypeRef?
        guard SecItemCopyMatching(q as CFDictionary, &item) == errSecSuccess, let data = item as? Data else { return nil }
        return try? JSONDecoder().decode(SyncLink.self, from: data)
    }
    static func save(_ link: SyncLink) throws {
        var q = query
        q[kSecValueData as String] = try JSONEncoder().encode(link)
        q[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        guard SecItemAdd(q as CFDictionary, nil) == errSecSuccess else { throw SyncFailure.storage }
    }
    static func clear() throws {
        let status = SecItemDelete(query as CFDictionary)
        if status != errSecSuccess && status != errSecItemNotFound { throw SyncFailure.storage }
    }
}

@MainActor @Observable
final class AccountSync {
    static let shared = AccountSync()
    private(set) var link = DeviceCredential.read()
    private(set) var working = false
    private(set) var message = "Waiting to sync"
    private(set) var lastUpdate: Date?
    private(set) var updateCount = 0
    private(set) var progress: Double?
    private(set) var replayIDs = Set<UUID>()
    private(set) var conflict: Conflict?
    private(set) var downloading: UUID?
    private let defaults = UserDefaults.standard
    private let store = WorkoutStore()
    private weak var practice: PracticeSession?
    private var job: Task<Void, Never>?
    private var movieJob: Task<Void, Never>?
    private var replayJob: Task<Void, Never>?
    private var wake: Task<Void, Never>?
    private var resolution: (UUID, Int, SyncRecord.Resolution)?
    private var shortTask: UIBackgroundTaskIdentifier = .invalid
    private let backgroundID = (Bundle.main.bundleIdentifier ?? "app.onemotion.practice") + ".workout-sync"
    private let prefKey = "account.language"
    private let versionKey = "account.languageRevision"
    struct Conflict { let id: UUID; let revision: Int; let date: String; let shot: Int }

    var videos: Bool {
        didSet {
            defaults.set(videos, forKey: "account.videos")
            if !videos { movieJob?.cancel() }
        }
    }

    init() {
        videos = UserDefaults.standard.bool(forKey: "account.videos")
    }

    func registerBackgroundSync() {
        BGTaskScheduler.shared.register(forTaskWithIdentifier: backgroundID, using: .main) { request in
            MainActor.assumeIsolated {
                let work = Task { @MainActor in
                    if self.link == nil { self.link = DeviceCredential.read() }
                    let ok = await self.drain()
                    request.setTaskCompleted(success: ok)
                    if !ok && self.link != nil { self.scheduleBackground() }
                }
                request.expirationHandler = {
                    work.cancel()
                    Task { @MainActor in self.job?.cancel(); self.movieJob?.cancel() }
                }
            }
        }
    }

    private func scheduleBackground() {
        let request = BGProcessingTaskRequest(identifier: backgroundID)
        request.requiresNetworkConnectivity = true
        request.earliestBeginDate = Date(timeIntervalSinceNow: 90)
        try? BGTaskScheduler.shared.submit(request)
    }

    private func drain() async -> Bool {
        guard link != nil else { return true }
        sync()
        await job?.value
        await movieJob?.value
        return !Task.isCancelled && message == "Up to date" && !hasQueuedVideo
    }

    func background() {
        guard link != nil, shortTask == .invalid else { return }
        scheduleBackground()
        shortTask = UIApplication.shared.beginBackgroundTask(withName: "Sync workout") {
            self.job?.cancel()
            self.movieJob?.cancel()
            self.finishBackground()
        }
        Task {
            _ = await drain()
            finishBackground()
        }
    }

    private func finishBackground() {
        if shortTask != .invalid {
            UIApplication.shared.endBackgroundTask(shortTask)
            shortTask = .invalid
        }
    }

    private var hasQueuedVideo = false

    func run(_ practice: PracticeSession) async {
        self.practice = practice
        while !Task.isCancelled {
            if link == nil { link = DeviceCredential.read() }
            trigger()
            do { try await Task.sleep(for: .seconds(12)) } catch { break }
        }
    }

    func pair(_ code: String, includeVideos: Bool) async {
        guard !working, link == nil else { return }
        working = true
        defer { working = false }
        do {
            let (device, profile) = try await SyncLink.pair(code)
            do { try DeviceCredential.save(device) }
            catch {
                _ = try? await SyncClient(device).request("device", "DELETE") as [String: Bool]
                message = "Could not save the pairing in Keychain. Please try again."
                return
            }
            videos = includeVideos
            link = device
            apply(profile)
            message = "Paired. Checking workouts…"
            trigger()
        } catch {
            message = "Could not pair. Check Wi-Fi and get a new code on the Mac."
        }
    }

    func disconnect() async {
        guard let device = link else { return }
        BGTaskScheduler.shared.cancel(taskRequestWithIdentifier: backgroundID)
        job?.cancel()
        movieJob?.cancel()
        replayJob?.cancel()
        wake?.cancel()
        do { try DeviceCredential.clear() }
        catch { message = "Could not remove this device"; return }
        link = nil
        lastUpdate = nil
        conflict = nil
        resolution = nil
        replayIDs = []
        message = "Disconnected. Local workouts kept."
        let revoked = try? await SyncClient(device).request("device", "DELETE") as [String: Bool]
        if revoked == nil && link == nil { message = "Disconnected locally. Remove this device on the Mac too." }
        if let rows = try? await store.history() {
            for item in rows {
                try? FileManager.default.removeItem(at: store.queuedVideo(item.id, owner: device.account))
            }
        }
    }

    // Link before Photos cleanup. Only recordings made with sync enabled are
    // staged. A selected Photos import and a Health record are never queued.
    func stage(_ recording: URL, for id: UUID) {
        guard videos, let link else { return }
        scheduleBackground()
        let target = store.queuedVideo(id, owner: link.account)
        do { try FileManager.default.linkItem(at: recording, to: target) }
        catch { message = "Could not queue replay. The workout is saved locally." }
    }

    func trigger() {
        guard link != nil else { return }
        wake?.cancel()
        wake = Task {
            try? await Task.sleep(for: .milliseconds(350))
            if !Task.isCancelled { sync() }
        }
    }

    func sync(retryFailed: Bool = false) {
        guard let device = link, job == nil, !working, practice?.training?.recording != true else { return }
        job = Task {
            working = true
            defer { working = false; job = nil }
            do { try await exchange(device, retryFailed: retryFailed) }
            catch is CancellationError { }
            catch SyncFailure.revoked { message = "Access revoked. Disconnect and pair again." }
            catch SyncFailure.stale { message = "Changes pending. Retrying automatically." }
            catch { message = "Mac unavailable. Changes will sync when connected." }
        }
    }

    func resolve(_ choice: SyncRecord.Resolution) {
        if let conflict {
            resolution = (conflict.id, conflict.revision, choice)
            self.conflict = nil
            trigger()
        }
    }

    private func apply(_ profile: SyncProfile) {
        defaults.set(profile.language, forKey: prefKey)
        defaults.set(profile.revision, forKey: versionKey)
        if AppLanguage.shared.code != profile.language { AppLanguage.shared.code = profile.language }
    }

    private func exchange(_ device: SyncLink, retryFailed: Bool) async throws {
        let client = SyncClient(device)
        let info: SyncIndex = try await client.request("index")
        try Task.checkCancellation()
        guard info.profile.id == device.account else { throw SyncFailure.invalid }
        let language = AppLanguage.shared.code
        if let previous = defaults.string(forKey: prefKey), previous != language {
            do {
                let result = try await client.language(language, revision: defaults.integer(forKey: versionKey))
                try Task.checkCancellation()
                if language == AppLanguage.shared.code { apply(result) }
                else { defaults.set(result.language, forKey: prefKey); defaults.set(result.revision, forKey: versionKey) }
            } catch SyncFailure.stale { apply(info.profile) }
        } else { apply(info.profile) }

        let rows = try await store.history()
        let remote = Dictionary(uniqueKeysWithValues: info.sessions.map { ($0.id, $0) })
        let local = Dictionary(uniqueKeysWithValues: rows.map { ($0.id, $0) })
        let all = rows.map(\.id) + info.sessions.map(\.id).filter { local[$0] == nil }
        var pending = false
        var blocked: Conflict?
        var nextVideo: (UUID, URL)?
        var failed = false
        replayIDs = Set(info.sessions.filter(\.movie).map(\.id))
        for id in all {
            try Task.checkCancellation()
            if practice?.training?.recording == true { return }
            if let current = practice?.training, current.workout.id == id && current.stage != .review { continue }
            if let owner = local[id]?.syncOwner, owner != device.account { continue }
            let expected = local[id].map(SyncRecord.init)
            let entry = remote[id]
            do {
                let response: SyncRecord
                if let expected {
                    if expected.shots.isEmpty || expected.duration <= 0 {
                        if entry != nil { pending = true }
                        continue
                    }
                    if let entry {
                        let old = local[id]?.syncBase
                        if old?.revision == entry.revision && old == expected {
                            response = expected
                        } else {
                            let latest: SyncRecord
                            if let old, old.revision == entry.revision { latest = old }
                            else { latest = try await client.fetch(id) }
                            let choice = resolution?.0 == id && resolution?.1 == latest.revision ? resolution!.2 : .ask
                            let combined = try expected.merging(base: old, remote: latest, resolution: choice)
                            if combined == latest { response = latest }
                            else { response = try await client.put(combined) }
                            if resolution?.0 == id { resolution = nil }
                        }
                    } else {
                        guard expected.revision == 0 else { pending = true; continue }
                        response = try await client.put(expected)
                    }
                } else { response = try await client.fetch(id) }
                try Task.checkCancellation()
                if expected != response || local[id]?.syncBase != response {
                    guard let updated = try await store.accept(response, replacing: expected, owner: device.account) else {
                        pending = true
                        continue
                    }
                    practice?.training?.receive(updated, expected: expected)
                    updateCount += 1
                }
                let movie = store.queuedVideo(id, owner: device.account)
                if FileManager.default.fileExists(atPath: movie.path) {
                    if entry?.movie == true { try? FileManager.default.removeItem(at: movie) }
                    else if videos {
                        let size = try? movie.resourceValues(forKeys: [.fileSizeKey]).fileSize
                        if !(16...2_147_483_648).contains(size ?? 0) || (entry?.media == "failed" && !retryFailed) {
                            failed = true
                        } else if nextVideo == nil && entry?.media != "processing" {
                            nextVideo = (id, movie)
                        }
                    }
                }
            } catch let error as SyncRecord.Collision {
                if let expected, let entry, blocked == nil {
                    blocked = Conflict(id: id, revision: entry.revision, date: expected.date, shot: error.shot)
                }
            } catch SyncFailure.stale { pending = true }
            catch SyncFailure.unsupported { failed = true }
        }
        hasQueuedVideo = nextVideo != nil
        conflict = blocked
        lastUpdate = Date()
        message = blocked != nil ? "Review conflicting edits" :
            failed ? "Some items need attention. Local copies kept." :
            pending ? "Changes pending. Retrying automatically." :
            info.sessions.contains(where: { $0.media == "processing" }) ? "Workouts synced. Preparing replay…" : "Up to date"
        if let nextVideo, movieJob == nil { sendVideo(nextVideo, client: client) }
    }

    private func sendVideo(_ item: (UUID, URL), client: SyncClient) {
        movieJob = Task {
            defer { progress = nil; movieJob = nil }
            progress = 0
            do {
                let result = try await client.upload(item.0, file: item.1) { value in
                    await MainActor.run { self.progress = value }
                }
                if result == "available" { try? FileManager.default.removeItem(at: item.1) }
                trigger()
            } catch {
                if !Task.isCancelled { message = "Replay paused. Will retry on Wi-Fi." }
            }
        }
    }

    func replay(_ item: Workout, open: @escaping (Workout) -> Void) {
        guard let link, item.syncOwner == link.account, replayIDs.contains(item.id), replayJob == nil else { return }
        downloading = item.id
        replayJob = Task {
            defer { replayJob = nil; downloading = nil }
            do {
                let destination = store.replay(item.id)
                if !FileManager.default.fileExists(atPath: destination.path) {
                    try await SyncClient(link).download(item.id, to: destination)
                }
                try Task.checkCancellation()
                let updated = try await store.history().first { $0.id == item.id } ?? item
                open(updated)
            } catch { if !Task.isCancelled { message = "Replay unavailable. Check your Mac." } }
        }
    }
}
