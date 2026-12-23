import SwiftUI
import Charts

struct DayComparison: View {
    var current: Workout?
    let target: Int
    @State private var range: Int?

    init(current: Workout? = nil, initialRange: Int? = nil, target: Int? = nil) {
        self.current = current
        self.target = target ?? UserDefaults.standard.object(forKey: "releasePracticeMS") as? Int ?? 400
        _range = State(initialValue: initialRange == 0 ? nil : initialRange)
    }
    @Environment(\.dismiss) private var dismiss
    @State private var records: [Workout]?
    @State private var filter = ""
    @State private var selected: Date?
    @State private var baseline: Date?
    @State private var error = false

    var body: some View {
        NavigationStack {
            Group {
                if let records {
                    let days = ShootingDay.group(records, drillID: filter.isEmpty ? nil : filter, points: range)
                    ScrollView {
                        VStack(alignment: .leading, spacing: 16) {
                            Picker("Drill", selection: $filter) {
                                Text("All drills").tag("")
                                ForEach(Set(records.map(\.drillID)).sorted(), id: \.self) { id in
                                    Text(appText(records.first { $0.drillID == id }?.title ?? id)).tag(id)
                                }
                            }.tint(Color.mintCourt)
                                .onChange(of: filter) { baseline = nil; selected = nil }
                            ShotRangePicker(points: $range)
                            if let newest = days.last, days.count > 1 {
                                let right = days.first { $0.id == selected } ?? newest
                                let left = days.first { $0.id == baseline && $0.id != right.id } ??
                                    days.last { $0.id < right.id } ?? newest
                                compare(days, left: left, right: right)
                                daily(right)
                            } else if let day = days.last {
                                Text(day.id.formatted(.dateTime.year().month(.wide).day().locale(AppLanguage.shared.locale))).font(.headline)
                                Text("\(percent(day))  ·  \(day.made)/\(day.resolved) made")
                                    .font(.title.bold().monospacedDigit()).foregroundStyle(MotionStyle.accent)
                                daily(day)
                                PaceCard(fifty: day.pace50, hundred: day.pace, split: range != nil)
                            } else {
                                ContentUnavailableView("No training days",
                                    systemImage: "calendar.badge.plus",
                                    description: Text("Save a drill on another day or choose All drills."))
                            }
                        }.padding().frame(maxWidth: 760)
                    }
                } else if error {
                    ContentUnavailableView("Can’t read saved drills", systemImage: "exclamationmark.triangle")
                } else { ProgressView("Reading shot history…") }
            }
            .background(MotionStyle.background)
            .navigationTitle("Compare days").navigationBarTitleDisplayMode(.inline)
            .toolbar { Button("Done") { dismiss() } }
            .task {
                do {
                    var history = try await WorkoutStore().history()
                    if let current { history.insert(current, at: 0) }
                    records = history
                } catch { self.error = true }
            }
        }.preferredColorScheme(.dark)
    }

    @ViewBuilder private func daily(_ day: ShootingDay) -> some View {
        Text(day.id.formatted(.dateTime.month(.abbreviated).day().locale(AppLanguage.shared.locale)) + " · " + appText("Daily review"))
            .font(.headline)
        FocusCard(focus: ReviewFocus(day.sessions, points: range, target: target, translate: appText))
        GaugeCard(gauge: day.distribution(target: target), attempts: day.attempts)
    }

    @ViewBuilder
    private func compare(_ days: [ShootingDay], left: ShootingDay, right: ShootingDay) -> some View {
        let recent = days.suffix(30)
        let plotted = days.filter { $0.id == left.id || $0.id == right.id || $0.id >= (recent.first?.id ?? right.id) }
        HStack {
            Text("Daily FG%").font(.headline)
            Spacer()
            if let a = left.accuracy, let b = right.accuracy {
                Text(String(format: AppLanguage.shared.chinese ? "%+.1f 个百分点" : "%+.1f pp", b-a)).font(.title3.bold().monospacedDigit())
                    .foregroundStyle(b < a ? MotionStyle.accent : Color.mintCourt)
            }
        }
        Chart(plotted) { day in
            if let value = day.accuracy {
                BarMark(x: .value("Day", day.id, unit: .day), y: .value("FG%", value), width: .ratio(0.64))
                    .cornerRadius(5)
                    .foregroundStyle(day.id == right.id ? Color.orangeCourt : day.id == left.id ? Color.mintCourt : .secondary.opacity(0.55))
                    .accessibilityLabel(day.id.formatted(.dateTime.year().month(.abbreviated).day().locale(AppLanguage.shared.locale)))
                    .accessibilityValue(percent(day))
            }
        }.chartYScale(domain: 0...100)
            .chartYAxis { AxisMarks(values: [0, 50, 100]) }
            .chartXAxis { AxisMarks(values: [left.id,right.id].sorted()) { AxisValueLabel(format: .dateTime.month().day().locale(AppLanguage.shared.locale)) } }
            .frame(height: 145)
        if days.count > 30 { Text("Latest 30 training days and selected dates").font(.caption).foregroundStyle(.secondary) }
        HStack {
            dayMenu("Baseline", days, day: left, other: right, tint: .mintCourt)
            Button {
                baseline = right.id
                selected = left.id
            } label: {
                Image(systemName: "arrow.left.arrow.right").frame(width: 44, height: 44)
            }.accessibilityLabel("Swap dates")
            dayMenu("Compare", days, day: right, other: left, tint: .orangeCourt)
        }
        VStack(spacing: 12) {
            row("Accuracy", percent(left), percent(right), bold: true)
            Divider()
            row("Makes / confirmed", "\(left.made)/\(left.resolved)", "\(right.made)/\(right.resolved)")
            if range == nil {
                row("2PT", split(left,2), split(right,2))
                row("3PT", split(left,3), split(right,3))
                row("Unplaced", "\(left.unplaced)", "\(right.unplaced)")
            }
            row("Unresolved", "\(left.review)", "\(right.review)")
            row("Longest streak", "\(left.longest)", "\(right.longest)")
            row("50-shot pace", pace(left.pace50), pace(right.pace50))
            row("100-shot pace", pace(left.pace), pace(right.pace))
            row("Perfect release", onTime(left), onTime(right))
            row("Release time", timing(left), timing(right))
            row("Timed shots", "\(left.measured)", "\(right.measured)")
        }.padding(16).background(Color.slate, in: RoundedRectangle(cornerRadius: 18))
        Text("FG% excludes unresolved shots. Runs stop between drills. Pace includes rests and skips range changes in split views. Both dates use a \(target) ms target.")
            .font(.footnote).foregroundStyle(.secondary)
    }

    private func dayMenu(_ title: String, _ days: [ShootingDay], day: ShootingDay, other: ShootingDay, tint: Color) -> some View {
        Menu {
            ForEach(days.reversed()) { option in
                Button(option.id.formatted(.dateTime.year().month(.abbreviated).day().locale(AppLanguage.shared.locale))) {
                    if title == "Baseline" { baseline = option.id; selected = other.id }
                    else { selected = option.id; baseline = other.id }
                }.disabled(option.id == other.id)
            }
        } label: {
            VStack(alignment: .leading, spacing: 4) {
                Text(appText(title)).font(.caption)
                HStack(spacing: 5) {
                    Text(day.id.formatted(.dateTime.year().month(.abbreviated).day().locale(AppLanguage.shared.locale)))
                        .font(.subheadline.bold())
                    Image(systemName: "chevron.down").font(.caption)
                }
            }.foregroundStyle(tint).frame(maxWidth: .infinity, minHeight: 52)
        }
    }

    private func row(_ title: String, _ a: String, _ b: String, bold: Bool = false) -> some View {
        HStack(spacing: 6) {
            Text(a).frame(maxWidth: .infinity)
            Text(appText(title)).font(.caption.weight(.medium)).foregroundStyle(.secondary)
                .multilineTextAlignment(.center).frame(maxWidth: .infinity)
            Text(b).frame(maxWidth: .infinity)
        }.font(bold ? .title3.bold() : .subheadline.weight(.semibold)).monospacedDigit()
    }

    private func split(_ day: ShootingDay, _ range: Int) -> String {
        guard let n = day.fieldAttempts[range], n > 0 else { return "—" }
        let made = day.fieldGoals[range] ?? 0
        return "\(made)/\(n) · \(Int((100*Double(made)/Double(n)).rounded()))%"
    }

    private func percent(_ day: ShootingDay) -> String { day.accuracy.map { String(format: "%.1f%%", $0) } ?? "—" }
    private func onTime(_ day: ShootingDay) -> String {
        let gauge = day.distribution(target: target)
        return gauge.measured > 0 ? "\(gauge.perfect)/\(gauge.measured)" : "—"
    }
    private func pace(_ seconds: Double?) -> String { seconds.map { courtTime($0.rounded()) } ?? "—" }
    private func timing(_ day: ShootingDay) -> String { day.medianMS.map { "\($0) ms" } ?? "—" }
}
