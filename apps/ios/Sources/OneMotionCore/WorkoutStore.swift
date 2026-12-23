import Foundation

struct WorkoutStore: Sendable {
    let directory: URL
    private static let io = DispatchQueue(label: "app.onemotion.workout-log", qos: .utility)

    struct Change: Codable, Sendable {
        let seconds: Double
        var attempt: Attempt?
        var removed: UUID?
    }

    private func journal(_ id: UUID) -> URL {
        directory.appending(path: id.uuidString).appendingPathExtension("log")
    }

    /// Live events and a sparse heartbeat are ordered ahead of the final
    /// snapshot. No frame, video or pose data is copied into this queue.
    func enqueue(_ operation: @escaping @Sendable () throws -> Void,
                 failure: @escaping @MainActor @Sendable () -> Void) {
        Self.io.async {
            do { try operation() }
            catch { DispatchQueue.main.async { failure() } }
        }
    }

    func append(_ change: Change, to id: UUID) throws {
        var line = try JSONEncoder().encode(change)
        line.append(10)
        let url = journal(id)
        if !FileManager.default.fileExists(atPath: url.path) {
            try line.write(to: url, options: .atomic)
            return
        }
        let file = try FileHandle(forWritingTo: url)
        defer { try? file.close() }
        try file.seekToEnd()
        try file.write(contentsOf: line)
    }

    func history() async throws -> [Workout] {
        try await withCheckedThrowingContinuation { continuation in
            Self.io.async { continuation.resume(with: Result { try list() }) }
        }
    }

    init(root: URL = .applicationSupportDirectory) {
        directory = root.appending(path: "Workouts", directoryHint: .isDirectory)
    }

    private func prepare() throws {
        var folder = directory
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        var flags = URLResourceValues()
        flags.isExcludedFromBackup = true
        try folder.setResourceValues(flags)
    }

    func video(_ id: UUID) -> URL {
        directory.appending(path: id.uuidString).appendingPathExtension("mov")
    }

    func start(_ workout: Workout) throws -> URL {
        try save(workout)
        return video(workout.id)
    }

    /// Delete only confirmed Photos exports from earlier runs. Pending recordings
    /// remain playable even if Photos permission was denied or the app was killed.
    func cleanExports() throws {
        let fm = FileManager.default
        guard fm.fileExists(atPath: directory.path) else { return }
        for url in try fm.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)
            where url.pathExtension == "mov" {
            let file = url.deletingPathExtension().appendingPathExtension("json")
            if let item = load(file), item.savedToPhotos == true { try fm.removeItem(at: url) }
        }
    }

    /// This runs after all pending writes. Keep the file if the Photos
    /// confirmation never made it to the durable index.
    func discardExport(_ id: UUID) {
        Self.io.async {
            let url = video(id)
            let file = url.deletingPathExtension().appendingPathExtension("json")
            if load(file)?.savedToPhotos == true { try? FileManager.default.removeItem(at: url) }
        }
    }

    func save(_ workout: Workout) throws {
        try prepare()
        let file = directory.appending(path: workout.id.uuidString).appendingPathExtension("json")
        try JSONEncoder().encode(workout).write(to: file, options: .atomic)
        try? FileManager.default.removeItem(at: journal(workout.id))
    }

    // A response may arrive after the athlete edits again. Compare and commit on
    // the same queue as journal writes, preserving all non-network observations.
    func accept(_ record: SyncRecord, replacing expected: SyncRecord?, owner: UUID) async throws -> Workout? {
        try await withCheckedThrowingContinuation { continuation in
            Self.io.async {
                continuation.resume(with: Result {
                    let file = directory.appending(path: record.id.uuidString).appendingPathExtension("json")
                    let local = load(file)
                    guard local.map(SyncRecord.init) == expected, local?.syncOwner == nil || local?.syncOwner == owner,
                          local != nil || !FileManager.default.fileExists(atPath: file.path) else { return nil }
                    let updated = record.applying(to: local, account: owner)
                    try save(updated)
                    return updated
                })
            }
        }
    }

    func queuedVideo(_ id: UUID, owner: UUID) -> URL {
        directory.appending(path: owner.uuidString+"-"+id.uuidString+".upload")
    }

    func replay(_ id: UUID) -> URL {
        URL.cachesDirectory.appending(path: "replay-"+id.uuidString+".mp4")
    }

    private func load(_ file: URL) -> Workout? {
        let decoder = JSONDecoder()
        guard let data = try? Data(contentsOf: file),
              var item = try? decoder.decode(Workout.self, from: data),
              item.id.uuidString == file.deletingPathExtension().lastPathComponent else { return nil }
        // A nonempty atomic snapshot supersedes any log left behind by a crash
        // between replacement and unlink. Only complete newline records count.
        guard item.duration == 0, item.attempts.isEmpty,
              let lines = try? Data(contentsOf: journal(item.id)),
              let last = lines.lastIndex(of: 10) else { return item }
        var order = [UUID]()
        var shots = [UUID: Attempt]()
        for line in lines[..<last].split(separator: 10) {
            guard let change = try? decoder.decode(Change.self, from: Data(line)) else { continue }
            item.duration = max(item.duration, change.seconds)
            if let id = change.removed { shots[id] = nil }
            if let shot = change.attempt {
                if shots[shot.id] == nil { order.append(shot.id) }
                shots[shot.id] = shot
            }
        }
        item.attempts = order.compactMap { shots[$0] }.sorted { $0.seconds < $1.seconds }
        return item
    }

    func list() throws -> [Workout] {
        let fm = FileManager.default
        guard fm.fileExists(atPath: directory.path) else { return [] }
        let urls = try fm.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)
        return urls.filter { $0.pathExtension == "json" }.compactMap(load).sorted { $0.date > $1.date }
    }
}
