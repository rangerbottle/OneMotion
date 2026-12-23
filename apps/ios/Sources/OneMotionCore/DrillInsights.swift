import Foundation

/// All ranges are indices into the original, ordered shot log. A review
/// consumes one slot in the timeline and breaks any unconfirmed streak.
struct DrillInsights: Sendable {
    struct Window: Identifiable, Sendable {
        let range: Range<Int>
        let time: Double
        let made, resolved, segment: Int
        var id: Int { range.upperBound }
        var fraction: Double? { resolved > 0 ? Double(made) / Double(resolved) : nil }
        var label: String { "\(made)/\(resolved)" }
    }
    let windows: [Window]
    let bestRuns: [Range<Int>]
    var bestRun: Range<Int> { bestRuns.first ?? 0..<0 }
    let perHundred: Double?
    let perHundredMakes: Double?
    let strongest: Window?
    let weakest: Window?
    let width: Int

    init(_ workout: Workout, width requested: Int = 10) {
        let shots = workout.attempts
        let width = min(max(1, requested), max(1, shots.count))
        self.width = width
        var runs = [Range<Int>]()
        var start = 0, made = 0, resolved = 0, total = 0
        var result = [Window]()
        var segment = 0
        for (index, shot) in shots.enumerated() {
            if shot.outcome == .made {
                total += 1
                made += 1
                let length = index+1-start
                let longest = runs.first?.count ?? 0
                if length > longest { runs.removeAll(keepingCapacity: true) }
                if length >= longest { runs.append(start..<(index+1)) }
            } else { start = index+1 }
            if shot.outcome != .review { resolved += 1 }
            if index >= width {
                let previous = shots[index-width].outcome
                if previous == .made { made -= 1 }
                if previous != .review { resolved -= 1 }
            }
            if index+1 >= width {
                if resolved < width { segment += 1 }
                result.append(.init(range: (index+1-width)..<(index+1), time: shot.seconds,
                                    made: made, resolved: resolved, segment: segment))
            }
        }
        bestRuns = runs
        windows = result
        let complete = result.filter { $0.resolved == width }
        strongest = complete.max { $0.made < $1.made }
        weakest = complete.min { $0.made < $1.made }
        // Wall time includes rests and ball retrieval, never extrapolate a zero denominator.
        let seconds = workout.duration
        perHundred = seconds > 0 && !shots.isEmpty ? seconds * 100 / Double(shots.count) : nil
        perHundredMakes = seconds > 0 && total > 0 ? seconds * 100 / Double(total) : nil
    }
}

enum Reel: String, CaseIterable, Identifiable, Sendable {
    case streak = "Best streak"
    case makes = "All makes"
    case misses = "All misses"
    case hottest = "Best 10"
    case coldest = "Toughest 10"
    case review = "Check calls"
    case all = "Every shot"

    var id: Self { self }
    var icon: String {
        switch self {
        case .streak: "flame.fill"
        case .makes: "checkmark.circle.fill"
        case .misses: "xmark.circle.fill"
        case .hottest: "chart.line.uptrend.xyaxis"
        case .coldest: "chart.line.downtrend.xyaxis"
        case .review: "questionmark.circle"
        case .all: "film.stack"
        }
    }
    func indices(_ workout: Workout, insights: DrillInsights) -> [Int] {
        let shots = workout.attempts
        switch self {
        case .streak: return Array(insights.bestRun)
        case .hottest, .coldest:
            guard insights.width == 10,
                  let window = self == .hottest ? insights.strongest : insights.weakest else { return [] }
            return Array(window.range)
        case .all: return Array(shots.indices)
        default:
            let outcome: Outcome = self == .makes ? .made : self == .misses ? .missed : .review
            return shots.indices.filter { shots[$0].outcome == outcome }
        }
    }
}

struct Pulse: Sendable {
    let date: Date
    let bpm: Double
}

/// Descriptive BPM bins, not training zones. No interpolation, persistence
/// or transfer of Health data. One nearest reading per logged contact.
struct PulseReport: Sendable {
    struct Band: Identifiable, Sendable {
        let id: Int
        var made = 0, missed = 0, review = 0
        var label: String { "\(id)–\(id+19)" }
        var resolved: Int { made + missed }
    }
    let bands: [Band]
    let matched: Int
    init(workout: Workout, start: Date, samples: [Pulse]) {
        let values = samples.filter { $0.bpm.isFinite && (1...400).contains($0.bpm) }.sorted { $0.date < $1.date }
        var bins = [Int: Band](), index = 0, count = 0
        for shot in workout.attempts where !values.isEmpty {
            let time = start.addingTimeInterval(shot.seconds)
            while index+1 < values.count,
                  abs(values[index+1].date.timeIntervalSince(time)) <= abs(values[index].date.timeIntervalSince(time)) {
                index += 1
            }
            let reading = values[index]
            guard abs(reading.date.timeIntervalSince(time)) <= 10 else { continue }
            count += 1
            let key = Int(reading.bpm)/20*20
            switch shot.outcome {
            case .made: bins[key, default: Band(id: key)].made += 1
            case .missed: bins[key, default: Band(id: key)].missed += 1
            case .review: bins[key, default: Band(id: key)].review += 1
            }
        }
        bands = bins.values.sorted { $0.id < $1.id }
        matched = count
    }
}
