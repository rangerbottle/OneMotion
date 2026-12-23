import SwiftUI
import Charts
import HealthKit

struct DrillTrends: View {
    let session: TrainingSession
    let slice: ReviewSlice
    @State private var size = 10
    @State private var selection: Double?
    @State private var showHealth = false

    var body: some View {
        let workout = slice.workout
        let insights = DrillInsights(workout, width: size)
        let trend = insights.windows
        let start = slice.points == nil ? 0 : workout.attempts.first?.seconds ?? 0
        let end = slice.points == nil ? workout.duration : workout.attempts.last?.seconds ?? 0
        let active = selection.flatMap { time in trend.min { abs($0.time-time) < abs($1.time-time) } }
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text("Rolling accuracy").font(.headline).tracking(AppLanguage.shared.chinese ? 0 : -0.5)
                Spacer()
                Menu {
                    Picker("Rolling window", selection: $size) {
                        ForEach([5, 10, 20, 50], id: \.self) { Text("\($0) shots").tag($0) }
                    }
                } label: {
                    Label("\(insights.width) shots", systemImage: "chevron.down")
                        .font(.subheadline.bold()).foregroundStyle(Color.mintCourt).frame(minHeight: 44)
                }.disabled(workout.attempts.count < 6)
            }
            if workout.attempts.count == 1 {
                Text("One shot logged. Record more attempts to compare your shooting rhythm.").foregroundStyle(.secondary)
                Button("Review shot", systemImage: "play.circle") { session.review(workout.attempts[0]) }
                    .frame(minHeight: 44).disabled(session.fileURL == nil)
            } else if !trend.isEmpty {
                Chart {
                    if let pct = workout.totals.percentage {
                        RuleMark(y: .value("Drill FG%", pct)).lineStyle(StrokeStyle(lineWidth: 1, dash: [4,4]))
                            .foregroundStyle(Color.secondary)
                    }
                    ForEach(trend) { point in
                        if let pct = point.fraction {
                            if point.resolved == insights.width && trend.count > 1 {
                                AreaMark(x: .value("Time", point.time), y: .value("FG%", pct * 100),
                                         series: .value("Run", point.segment))
                                    .foregroundStyle(LinearGradient(colors: [.mintCourt.opacity(0.25), .clear],
                                                                     startPoint: .top, endPoint: .bottom))
                                LineMark(x: .value("Time", point.time), y: .value("FG%", pct * 100),
                                         series: .value("Run", point.segment))
                                    .foregroundStyle(Color.mintCourt).lineStyle(StrokeStyle(lineWidth: 2))
                            } else {
                                PointMark(x: .value("Time", point.time), y: .value("FG%", pct * 100))
                                    .foregroundStyle(point.resolved == insights.width ? Color.mintCourt : .orangeCourt)
                                    .symbolSize(17)
                            }
                        }
                    }
                    if let active {
                        RuleMark(x: .value("Selection", active.time)).foregroundStyle(.white.opacity(0.36))
                        if let pct = active.fraction {
                            PointMark(x: .value("Selection", active.time), y: .value("FG%", pct * 100))
                                .foregroundStyle(.white).symbolSize(50)
                        }
                    }
                }
                .chartYScale(domain: 0...100)
                .chartXScale(domain: start...max(start + 1,end))
                .chartYAxis { AxisMarks(values: [0, 50, 100]) }
                .chartXAxis {
                    AxisMarks(values: .automatic(desiredCount: 4)) { value in
                        AxisValueLabel { if let t = value.as(Double.self) { Text(courtTime(t)) } }
                    }
                }
                .chartXSelection(value: $selection).frame(height: 150)
                .onChange(of: size) { selection = nil }
                .onChange(of: slice.points) { selection = nil }
                if let active {
                    HStack {
                        Button { selection = nil } label: {
                            Image(systemName: "xmark.circle.fill").frame(width: 44, height: 44)
                        }.accessibilityLabel("Clear selection")
                        VStack(alignment: .leading, spacing: 2) {
                            Text("#\(slice.number(active.range.lowerBound))–\(slice.number(active.id-1))  ·  \(courtTime(active.time))")
                            Text("\(active.label) made\(active.resolved == insights.width ? "" : appText(" · Pending excluded"))")
                                .foregroundStyle(.secondary)
                        }.font(.subheadline.monospacedDigit())
                        Spacer()
                        if session.fileURL != nil {
                            RoundControl(symbol: "play.fill", title: "Play last shot in window") {
                                session.review(workout.attempts[active.id-1])
                            }
                        }
                    }
                } else if let high = insights.strongest, let low = insights.weakest, high.made > low.made {
                    HStack {
                        window("Best", high)
                        window("Low", low)
                    }
                } else {
                    Text("Select a point to review that window.").font(.caption).foregroundStyle(.secondary)
                }
                Divider()
                DisclosureGroup("Heart rate & details") {
                    if slice.points == nil {
                        metric("100 makes", time: insights.perHundredMakes)
                    }
                    Text("The dashed line shows average FG%. Orange dots omit pending calls.")
                        .font(.caption).foregroundStyle(.secondary)
                    Button("Compare heart rate", systemImage: "heart.text.square.fill") { showHealth = true }
                        .foregroundStyle(Color.mintCourt).frame(minHeight: 44)
                        .sheet(isPresented: $showHealth) { HeartReview(workout: workout) }
                }.font(.subheadline.weight(.medium)).frame(minHeight: 44)
            } else {
                Text("Log a shot to start the timeline.").foregroundStyle(.secondary)
            }
        }
    }

    private func window(_ label: String, _ point: DrillInsights.Window) -> some View {
        Button { selection = point.time } label: {
            VStack(alignment: .leading, spacing: 4) {
                HStack {
                    Text(appText(label))
                    Text(point.label).bold().monospacedDigit()
                }.font(.subheadline)
                Text("#\(slice.number(point.range.lowerBound))–\(slice.number(point.id-1))").font(.caption).foregroundStyle(.secondary)
            }.frame(maxWidth: .infinity, alignment: .leading).padding(12)
                .background(Color.slate, in: RoundedRectangle(cornerRadius: 14))
        }.foregroundStyle(Color.primary)
    }

    private func metric(_ name: String, time: Double?) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(appText(name)).font(.caption.weight(.medium)).foregroundStyle(.secondary)
            Text(time.map { courtTime($0.rounded()) } ?? "—").font(.title3.bold().monospacedDigit())
        }.padding(12).frame(maxWidth: .infinity, alignment: .leading)
            .background(Color.slate, in: RoundedRectangle(cornerRadius: 14))
    }
}

private struct HeartReview: View {
    let workout: Workout
    @State private var start: Date
    @State private var result: PulseReport?
    @State private var busy = false
    @State private var message: String?
    @Environment(\.dismiss) private var dismiss

    init(workout: Workout) {
        self.workout = workout
        _start = State(initialValue: workout.date)
    }

    var body: some View {
        NavigationStack {
            Form {
                Section("Match the original clock") {
                    DatePicker("Video start", selection: $start, in: ...Date.now)
                        .onChange(of: start) { result = nil; message = nil }
                    Text("Confirm the original start time, especially for imports. Use an uncut recording. Edited reels cannot be aligned.")
                    Button("Read heart rate from Health") { Task { await query() } }
                    if busy { ProgressView() }
                    if let message { Text(appText(message)) }
                }.disabled(busy)
                if let result {
                    Section("Field goals by heart rate") {
                        Text("\(result.matched) of \(workout.attempts.count) shots matched")
                        ForEach(result.bands) { bin in
                            VStack(alignment: .leading, spacing: 8) {
                                HStack {
                                    Text("\(bin.label) bpm")
                                    Spacer()
                                    Text("\(bin.made)/\(bin.resolved)").monospacedDigit()
                                    if bin.resolved > 0 {
                                        let fg = Double(bin.made) / Double(bin.resolved)
                                        Text(fg.formatted(.percent.precision(.fractionLength(0)))).bold()
                                    }
                                }
                                if bin.resolved > 0 {
                                    ProgressView(value: Double(bin.made)/Double(bin.resolved)).tint(Color.mintCourt)
                                }
                                if bin.review > 0 { Text("\(bin.review) pending review").font(.caption) }
                            }
                        }
                        if result.bands.isEmpty { Text("No readable samples nearby. Check the time, Watch sync and Health access.") }
                    }
                }
                Section {
                    Text("Uses the nearest available Health reading within 10 seconds of each shot, including synced Apple Watch data. Bands describe this drill only. Shot distance and rest can also change FG%.")
                    Text("Read only. Heart rate stays on this screen and is excluded from saved logs, coaching prompts and exports.")
                }.font(.footnote).foregroundStyle(.secondary)
            }
            .navigationTitle("Heart rate")
            .toolbar { Button("Done") { dismiss() } }
        }
    }

    private func query() async {
        guard !busy else { return }
        busy = true
        defer { busy = false }
        message = nil
        result = nil
        guard HKHealthStore.isHealthDataAvailable() else {
            message = "Health is unavailable on this device."
            return
        }
        do {
            let store = HKHealthStore()
            let type = HKQuantityType(.heartRate)
            try await store.requestAuthorization(toShare: [], read: [type])
            let dates = HKQuery.predicateForSamples(withStart: start.addingTimeInterval(-10),
                                                     end: start.addingTimeInterval(workout.duration + 10))
            let query = HKSampleQueryDescriptor(predicates: [.quantitySample(type: type, predicate: dates)],
                                                sortDescriptors: [SortDescriptor(\.startDate)])
            let samples = try await query.result(for: store)
            let unit = HKUnit.count().unitDivided(by: .minute())
            result = PulseReport(workout: workout, start: start, samples: samples.map {
                Pulse(date: $0.startDate, bpm: $0.quantity.doubleValue(for: unit))
            })
        } catch { message = "Health is unavailable. Check HealthKit signing and permissions." }
    }
}
