import Foundation

struct Drill: Decodable, Identifiable, Sendable {
    struct Spot: Decodable, Sendable {
        let x, y: Double
    }

    let id, title, category, cue: String
    let minutes, sets, reps: Int
    let spots: [Spot]
    let route: [Int]?

    static let catalog: [Drill] = {
        #if SWIFT_PACKAGE
        let bundle = Bundle.module
        #else
        let bundle = Bundle.main
        #endif
        guard let url = bundle.url(forResource: "Drills", withExtension: "json"),
              let data = try? Data(contentsOf: url),
              let drills = try? JSONDecoder().decode([Drill].self, from: data) else { return [] }
        return drills
    }()
}

enum ClipLimits {
    static let maxBytes = 50 * 1024 * 1024
    static let seconds = 12
}

/// Files owned by the recorder and multipart writer only. A process killed by
/// the OS cannot run deinit/defer, so clear that directory once on cold launch.
enum PracticeFiles {
    static let directory = FileManager.default.temporaryDirectory.appending(path: "OneMotionPractice", directoryHint: .isDirectory)

    static func clearAbandoned(in directory: URL = directory) throws {
        let files = FileManager.default
        guard files.fileExists(atPath: directory.path) else { return }
        for url in try files.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil) {
            guard ["mov", "mp4", "multipart"].contains(url.pathExtension),
                  UUID(uuidString: url.deletingPathExtension().lastPathComponent) != nil else { continue }
            try files.removeItem(at: url)
        }
    }

    static func temporaryURL(ext: String) throws -> URL {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        return directory.appending(path: UUID().uuidString).appendingPathExtension(ext)
    }
}

/// A change in available width (rotation, Split View) never advances this machine.
/// Commands are emitted only on edges, including when a file finishes asynchronously.
struct PracticeFlow: Equatable {
    enum Hinge: Equatable {
        case closed, partial, open

        /// Ignore initial observations and continuous angle updates. A half-open stand
        /// position keeps the current task, including an active recording.
        func transition(from old: Hinge?, enabled: Bool) -> Event? {
            guard let old, old != self else { return nil }
            switch self {
            case .closed: return .closed
            case .open where enabled: return .opened
            default: return nil
            }
        }
    }
    enum Stage: Equatable {
        case drills, monitor, countdown, recording, finishing, importing, review
    }
    enum ResultState: Equatable {
        case none, pending, complete, failed
    }
    enum Event: Equatable {
        case select, startTimer, cancelTimer, record, stop, pick, ready, discard, captureFailed
        case opened, closed, analyze, requestServer, hideReport, succeeded, failed, retry, leave
    }
    enum Command: Equatable { case finishCapture, analyze, upload }

    private(set) var stage: Stage = .drills
    private(set) var result: ResultState = .none
    private(set) var showingReport = false
    private var openAfterFinish = false

    var busy: Bool { [.countdown, .recording, .finishing, .importing].contains(stage) }

    @discardableResult
    mutating func send(_ event: Event) -> Command? {
        switch event {
        case .select where stage == .drills:
            stage = .monitor
        case .startTimer where stage == .monitor:
            stage = .countdown
        case .cancelTimer where stage == .countdown:
            stage = .monitor
        case .record where stage == .monitor || stage == .countdown:
            stage = .recording
        case .stop where stage == .recording:
            stage = .finishing
            return .finishCapture
        case .pick where stage == .monitor:
            stage = .importing
        case .ready where [.recording, .finishing, .importing].contains(stage):
            stage = .review
            if openAfterFinish {
                openAfterFinish = false
                return send(.analyze)
            }
        case .opened:
            switch stage {
            case .recording, .finishing, .importing:
                openAfterFinish = true
                return send(.stop)
            case .review:
                return send(.analyze)
            default:
                break
            }
        case .closed, .hideReport:
            openAfterFinish = false
            showingReport = false
        case .analyze where stage == .review:
            showingReport = true
            if result == .none {
                result = .pending
                return .analyze
            }
        case .requestServer where stage == .review && showingReport && (result == .complete || result == .failed):
            result = .pending
            return .upload
        case .succeeded where result == .pending:
            result = .complete
        case .failed where result == .pending:
            result = .failed
        case .retry where result == .failed:
            result = .none
            return send(.analyze)
        case .captureFailed where busy, .discard where stage == .review:
            self = PracticeFlow()
            stage = .monitor
        case .leave where !busy:
            self = PracticeFlow()
        default:
            break
        }
        return nil
    }
}
