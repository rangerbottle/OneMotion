import UniformTypeIdentifiers
import PhotosUI
import SwiftUI

struct WorkoutReview: View {
    @Bindable var session: TrainingSession
    let practice: PracticeSession
    @Environment(\.accessibilityReduceMotion) private var reduced
    @State private var filter: Outcome?
    @State private var block: Int?
    @State private var range: Int?
    @State private var evidence: Set<UUID>?
    @State private var marking = false
    @AppStorage("releasePersonalTarget") private var automatic = true
    @AppStorage("releasePracticeMS") private var practiceMS = 400
    @State private var baseline: ReleaseGauge.Target?
    private var target: Int { automatic ? baseline?.milliseconds ?? practiceMS : practiceMS }
    private var slice: ReviewSlice { ReviewSlice(workout, points: range) }
    private var visible: [Attempt] {
        let selected = slice.workout
        let report = DrillReview(selected)
        return selected.attempts.filter {
            (filter == nil || $0.outcome == filter) && (block == nil || report.block(for: $0) == block)
            && (evidence?.contains($0.id) ?? true)
        }
    }
    @State private var reel: Selection?
    @State private var exportDocument: WorkoutLogDocument?
    @State private var exportLog = false
    @State private var exportFailure = false
    @State private var compareDays = false
    @Environment(\.dynamicTypeSize) private var type

    private struct Selection: Identifiable {
        let id = UUID()
        let reel: Reel
        var run: Range<Int>?
    }
    @State private var original: PhotosPickerItem?
    private var workout: Workout { session.workout }
    var body: some View {
        ZStack {
            if session.showingFilm {
                AttemptReview(session: session, practice: practice, queue: visible)
                    .transition(reduced ? .opacity : .move(edge: .trailing).combined(with: .opacity))
            } else {
                dashboard.transition(.opacity)
            }
        }
        .animation(reduced ? .easeOut(duration: 0.15) : .spring(response: 0.35, dampingFraction: 1),
                   value: session.showingFilm)
        .fileExporter(isPresented: $exportLog, document: exportDocument, contentType: .json,
                      defaultFilename: "OneMotion-" + WorkoutExchange(workout).date) { result in
            if case .failure = result { exportFailure = true }
            exportDocument = nil
        }
        .alert("Unable to export this workout", isPresented: $exportFailure) {
            Button("OK", role: .cancel) {}
        } message: {
            Text("Check the workout duration and shot times. Web imports support up to two hours and 1,500 shots.")
        }
        .sheet(item: $reel) { choice in
            if let source = session.fileURL { ReelPlayer(workout: workout, source: source, reel: choice.reel, run: choice.run, points: range) }
        }
        .sheet(isPresented: $session.showingCoach) { DrillCoach(workout: workout, prompt: session.coachQuestion, points: range) }
        .sheet(isPresented: $compareDays) { DayComparison(current: workout, initialRange: range, target: target) }
        .sheet(isPresented: $marking) {
            BatchRanges(session: session, shots: visible)
        }
        .task(id: workout.id) {
            guard let records = try? await WorkoutStore().history(), !Task.isCancelled else { return }
            baseline = ReleaseGauge.baseline(history: records, before: workout.date, drillID: workout.drillID)
        }
        .sheet(isPresented: $session.calibrating) { CourtSetup(session: session) }
        .sheet(item: $session.locating) { item in LocateAttempt(session: session, shot: item) }
    }

    private var dashboard: some View {
        let scoped = slice
        let report = DrillReview(scoped.workout)
        let shots = visible
        let missing = workout.attempts.filter { $0.range(on: workout.calibration) == nil }.count
        let numbers = Dictionary(workout.attempts.enumerated().map { ($0.element.id, $0.offset+1) }, uniquingKeysWith: min)
        return GeometryReader { space in
            let wide = space.size.width >= MotionStyle.wide && !type.isAccessibilitySize
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    let controls = wide ? AnyLayout(HStackLayout(spacing: 20)) : AnyLayout(VStackLayout(spacing: 7))
                    controls {
                        ShotRangePicker(points: $range, unplaced: missing > 0)
                            .onChange(of: range) { filter = nil; block = nil; evidence = nil }
                        if !wide { score }
                        Picker("Review", selection: $session.panel) {
                            ForEach(TrainingSession.Panel.allCases, id: \.self) { Text(appText($0.rawValue)).tag($0) }
                        }.pickerStyle(.segmented)
                    }
                    if wide { score }
                    if session.panel != .trends { mediaStatus }
                    switch session.panel {
                    case .trends:
                        let layout = wide ? AnyLayout(HStackLayout(alignment: .top, spacing: 20))
                                          : AnyLayout(VStackLayout(alignment: .leading, spacing: 14))
                        layout {
                            VStack(alignment: .leading, spacing: 14) {
                                FocusCard(focus: ReviewFocus([workout], points: range, target: target, translate: appText), select: showEvidence)
                                GaugeCard(gauge: ReleaseDistribution(scoped.workout.attempts, target: target),
                                          attempts: scoped.indices.count, select: showEvidence)
                                if missing > 0 {
                                    Button("Place \(missing) shots", systemImage: "mappin.and.ellipse") {
                                        range = 0
                                        session.panel = .shots
                                    }.frame(minHeight: MotionStyle.touch)
                                }
                                if session.mapping {
                                    ProgressView("Locating pre-jump stances…")
                                } else if session.fileURL != nil && workout.calibration == nil {
                                    Button("Map 2PT and 3PT", systemImage: "sportscourt") { session.calibrating = true }
                                        .frame(minHeight: MotionStyle.touch)
                                }
                                if wide { summary(report) }
                            }.frame(maxWidth: .infinity)
                            VStack(alignment: .leading, spacing: 14) {
                                PaceCard(fifty: scoped.pace50, hundred: scoped.pace100, split: range != nil)
                                DrillTrends(session: session, slice: scoped)
                                Button("Compare days", systemImage: "chart.bar.xaxis") { compareDays = true }
                                    .font(.subheadline.bold()).foregroundStyle(MotionStyle.accent)
                                    .frame(minHeight: MotionStyle.touch)
                                if !wide { summary(report) }
                                mediaStatus
                            }.frame(maxWidth: .infinity)
                        }
                    case .shots:
                        HStack {
                            Button("Batch tagging", systemImage: "checklist") { marking = true }.disabled(shots.isEmpty)
                            Spacer()
                            if session.canUndoRanges {
                                Button("Undo batch", systemImage: "arrow.uturn.backward") { session.undoRanges() }
                            }
                        }.frame(minHeight: MotionStyle.touch)
                        if let evidence {
                            Button("Clear selection · \(evidence.count) shots", systemImage: "xmark.circle") {
                                self.evidence = nil
                            }.frame(minHeight: MotionStyle.touch)
                        }
                        shotLog(report, shots, numbers)
                        Button("Export workout log to Web", systemImage: "square.and.arrow.up") {
                            let log = WorkoutExchange(workout)
                            guard log.canExport, let document = try? WorkoutLogDocument(log) else {
                                exportFailure = true
                                return
                            }
                            exportDocument = document
                            exportLog = true
                        }.frame(minHeight: 44)
                        Text("Includes outcomes, timing and available shot ranges. Open the JSON in OneMotion Web. Video and Health data stay on this phone.")
                            .font(.footnote).foregroundStyle(.secondary)
                    case .reels:
                        reels
                    case .court:
                        if filter != nil || block != nil || evidence != nil {
                            Button("Clear shot filters", systemImage: "line.3.horizontal.decrease.circle") {
                                filter = nil
                                evidence = nil
                                block = nil
                            }.frame(minHeight: 44)
                        }
                        chart(shots)
                    }
                }.padding(.bottom, 24)
            }.scrollBounceBehavior(.basedOnSize)
        }.accessibilityIdentifier("drillSummary")
    }

    private func showEvidence(_ ids: [UUID]) {
        filter = nil
        block = nil
        evidence = Set(ids)
        session.panel = .shots
    }

    private var score: some View {
        let t = slice.workout.totals
        let resolved = t.makes + t.misses
        let percent = resolved > 0 ? String(format: "%.1f%%", Double(t.makes)*100/Double(resolved)) : "—"
        let layout = type >= .xxLarge ? AnyLayout(VStackLayout(alignment: .leading, spacing: 10))
                                              : AnyLayout(HStackLayout(spacing: 12))
        return VStack(spacing: 4) {
            layout {
                headline(percent, "Accuracy", tint: MotionStyle.accent)
                headline("\(t.makes)/\(resolved)", "Makes / confirmed")
                Button { session.panel = .reels } label: {
                    headline("\(t.longest)", "Longest streak", tint: MotionStyle.success)
                }.buttonStyle(.plain).disabled(t.longest == 0)
            }.padding(.vertical, 5)
            if t.review > 0 {
                Button("\(t.count) attempts · \(t.review) excluded · Review") {
                    block = nil
                    evidence = nil
                    filter = .review
                    session.panel = .shots
                }.font(.footnote.weight(.medium)).frame(minHeight: MotionStyle.touch)
                    .accessibilityLabel("\(t.review) unresolved shots excluded from FG%. Review calls.")
            }
        }
    }

    private func headline(_ value: String, _ title: String, tint: Color = .primary) -> some View {
        VStack(spacing: 2) {
            Text(value).font(.title.bold()).monospacedDigit()
                .foregroundStyle(tint).lineLimit(1).minimumScaleFactor(0.65)
            Text(appText(title)).font(.footnote.weight(.medium)).foregroundStyle(.secondary)
                .multilineTextAlignment(.center).lineLimit(type >= .xxLarge ? nil : 1)
                .minimumScaleFactor(0.78)
        }.frame(maxWidth: .infinity)
            .accessibilityElement(children: .combine)
    }

    @ViewBuilder private var mediaStatus: some View {
        if session.saveState == .pending || session.saveState == .saving || session.recordingNotice != nil || session.error != nil {
            SaveStatus(session: session)
        }
        if session.fileURL == nil && workout.duration > 0 {
            if session.linkingMovie {
                ProgressView("Opening recording…")
            } else {
                PhotosPicker(selection: $original, matching: .videos, preferredItemEncoding: .current,
                             photoLibrary: .shared()) {
                    Label("Choose original for replay", systemImage: "photo.on.rectangle")
                        .font(.subheadline.bold()).foregroundStyle(Color.mintCourt).frame(minHeight: 44)
                }
                .onChange(of: original) { _, item in
                    guard let item else { return }
                    original = nil
                    session.linkMovie(item)
                }
                if workout.photosIdentifier == nil {
                    Text("Choose this drill’s unedited video. Only its duration can be checked.")
                        .font(.footnote).foregroundStyle(.secondary)
                }
            }
        }
        if session.scanningForm {
            HStack {
                ProgressView("Checking form · \(session.scanned)/\(session.targetCount)",
                             value: Double(session.scanned), total: Double(max(1, session.targetCount)))
                Button("Stop") { session.cancelScan() }.frame(minHeight: 44)
            }
        }
    }

    private var reels: some View {
        let workout = slice.workout
        let insights = DrillInsights(workout)
        return LazyVGrid(columns: [GridItem(.adaptive(minimum: 258), spacing: 12)], spacing: 12) {
            ForEach(Reel.allCases) { choice in
                if choice == .streak && insights.bestRun.count > 1 && insights.bestRuns.count > 1 {
                    ForEach(insights.bestRuns, id: \.lowerBound) { run in
                        reelButton(choice, indices: Array(run), run: run)
                    }
                } else {
                    reelButton(choice, indices: choice.indices(workout, insights: insights))
                }
            }
        }
    }

    private func reelButton(_ choice: Reel, indices: [Int], run: Range<Int>? = nil) -> some View {
        Button { reel = Selection(reel: choice, run: run) } label: {
            HStack(spacing: 12) {
                Image(systemName: choice.icon).frame(width: 28)
                    .foregroundStyle(choice == .makes ? Color.mintCourt : .orangeCourt)
                VStack(alignment: .leading, spacing: 4) {
                    Text(appText(choice.rawValue)).font(.headline)
                    if let a = indices.first, let b = indices.last {
                        let span = choice == .streak || choice == .hottest || choice == .coldest
                        Text(span ? "\(indices.count) shots · #\(slice.number(a))–\(slice.number(b))" : "\(indices.count) shots")
                            .font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                    } else { Text("No matching shots").font(.caption) }
                }
                Spacer()
                Image(systemName: "play.circle").font(.title2)
            }.padding(16).background(Color.slate, in: RoundedRectangle(cornerRadius: 16))
        }.disabled(indices.isEmpty || session.fileURL == nil).opacity(indices.isEmpty ? 0.45 : 1)
    }

    private func chart(_ shots: [Attempt]) -> some View {
        let located = shots.filter { $0.spot(on: workout.calibration) != nil }
        return VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text("Shot chart").font(.title2.bold()).tracking(AppLanguage.shared.chinese ? 0 : -0.6)
                Spacer()
                if session.mapping {
                    ProgressView()
                } else if session.fileURL != nil {
                    Button(workout.calibration == nil ? "Map court" : "Realign", systemImage: "scope") {
                        session.calibrating = true
                    }.font(.subheadline.bold()).foregroundStyle(Color.mintCourt).frame(minHeight: 44)
                }
            }
            HalfCourt(shots: shots, calibration: workout.calibration, onPlay: { session.review($0) })
                .frame(maxHeight: 420)
                .disabled(session.fileURL == nil)
                .accessibilityIdentifier("shotChart")
            HStack(spacing: 12) {
                ForEach(Outcome.allCases, id: \.self) { value in
                    Label(appText(value.label), systemImage: value.symbol).foregroundStyle(value.color)
                }
                Spacer(minLength: 0)
                Text("\(located.count)/\(shots.count) mapped").foregroundStyle(.secondary)
            }.font(.caption.weight(.medium)).lineLimit(1).minimumScaleFactor(0.75)
            if !shots.isEmpty && located.count < shots.count {
                Text(session.fileURL == nil ? "Tap a pin in the shot log to mark a position." :
                        workout.calibration == nil ? "Map the lane to estimate positions, or tap a pin in the shot log." :
                        "Missing locations need a manual pin. Check that both feet and the lane are visible.")
                    .font(.footnote).foregroundStyle(.secondary)
            }
            if session.fileURL != nil {
                Button("Full recording", systemImage: "play.rectangle") { session.review(nil) }
                    .frame(minHeight: 44).foregroundStyle(Color.mintCourt)
            }
        }
    }

    private func summary(_ report: DrillReview) -> some View {
        let workout = slice.workout
        let pattern = report.patterns.first
        let example = pattern.flatMap { focus in workout.attempts.first { $0.id == focus.example } }
        let pick = example ?? workout.attempts.last { $0.outcome == .missed && $0.stanceTime != nil }
                           ?? workout.attempts.last
        return VStack(alignment: .leading, spacing: 12) {
            if let shot = pick {
                VStack(alignment: .leading, spacing: 12) {
                    Text("FORM FOCUS").font(.caption.bold()).tracking(AppLanguage.shared.chinese ? 0 : 1).foregroundStyle(.secondary)
                    if let pattern {
                        Text(appText(pattern.id.rawValue)).font(.title2.bold())
                        if pattern.id == .rhythm {
                            Text("Compare when your wrists and hips begin to rise.").font(.subheadline)
                        }
                        Text("\(pattern.count) of \(pattern.assessed) measurable shots flagged.")
                            .font(.subheadline).foregroundStyle(.secondary)
                    } else {
                        Text("Review your release").font(.title2.bold())
                    }
                    if session.fileURL != nil {
                        Button { session.reviewForm(shot) } label: {
                            ActionLabel(title: ReferenceFilm.local == nil ? "Review form" : "Compare with Curry",
                                        symbol: "figure.basketball")
                        }
                    }
                }.frame(maxWidth: .infinity, alignment: .leading).padding(16)
                    .background(Color.slate, in: RoundedRectangle(cornerRadius: 20))
            }
            HStack {
                Button("Ask OneMotion", systemImage: "bubble.left.and.text.bubble.right") {
                    session.coachQuestion = nil
                    session.showingCoach = true
                }
                Spacer()
                if session.fileURL != nil {
                    Button("Full video", systemImage: "play.rectangle") { session.review(nil) }
                }
            }.font(.subheadline.bold()).foregroundStyle(Color.mintCourt).frame(minHeight: 44)

            if report.compared > 0 || (session.fileURL != nil && !workout.attempts.isEmpty) {
                Divider()
                DisclosureGroup("Form details") {
                    formDetails(report)
                }.font(.subheadline.weight(.medium)).frame(minHeight: 44)
            }
        }
    }

    private func formDetails(_ report: DrillReview) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            if !session.scanningForm && session.fileURL != nil &&
                workout.attempts.contains(where: { $0.coaching?.timingChecked != true }) {
                Button("Check remaining shots on iPhone", systemImage: "figure.basketball") { session.scanForm() }
                    .foregroundStyle(Color.mintCourt).frame(minHeight: 44).disabled(session.mapping)
                Text("Keep this screen open. Completed checks are saved.")
                    .font(.caption).foregroundStyle(.secondary)
            }
            if session.unavailable > 0 {
                Text("\(session.unavailable) clips lacked a usable review.").font(.caption).foregroundStyle(.secondary)
            }
            if report.compared > 0 {
                let durations = slice.workout.attempts.compactMap { $0.coaching?.liftToReleaseMS }
                if let median = ReleaseGauge.median(durations) {
                    Text("Lift to release · \(median) ms median · \(durations.count) timed")
                        .font(.subheadline.bold()).monospacedDigit()
                }
                Text("Pose found in \(report.compared) shots. At least one movement measurable in \(report.assessed).")
                    .font(.footnote).foregroundStyle(.secondary)
                ForEach(report.patterns) { pattern in
                    Button {
                        if let shot = workout.attempts.first(where: { $0.id == pattern.example }) {
                            session.reviewForm(shot)
                        }
                    } label: {
                        HStack {
                            Text(appText(pattern.id.rawValue))
                            Spacer()
                            Text("\(pattern.count) of \(pattern.assessed)")
                            Image(systemName: "play.circle")
                        }.foregroundStyle(Color.mintCourt).frame(minHeight: 44)
                    }.disabled(session.fileURL == nil)
                }
            }
        }.padding(.top, 8)
    }

    private func shotLog(_ report: DrillReview, _ shots: [Attempt], _ numbers: [UUID: Int]) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            if report.blocks.count > 1 {
                DisclosureGroup(block == nil ? "Shooting splits" : "Time filter active") { splits(report) }
                    .frame(minHeight: 44)
            }
            if let misses = report.misses {
                DisclosureGroup("Miss direction") {
                    Text("\(misses.count) tracked misses · Camera view just before rim contact")
                        .font(.footnote).foregroundStyle(.secondary)
                    HStack {
                        missButton("Left", shots: misses.left)
                        missButton("Center", shots: misses.center)
                        missButton("Right", shots: misses.right)
                    }
                    if misses.bothSides {
                        Text("Misses reached both sides. Try 10 from one spot. Compare the release line and guide hand on a left and a right miss before changing your grip.")
                            .font(.subheadline)
                    }
                }.frame(minHeight: 44)
            }
            Picker("Filter shots", selection: $filter) {
                Text("All").tag(Outcome?.none)
                Text("Makes").tag(Outcome?.some(.made))
                Text("Misses").tag(Outcome?.some(.missed))
                Text("Unconfirmed").tag(Outcome?.some(.review))
            }.pickerStyle(.segmented)
            if shots.isEmpty {
                Text(workout.attempts.isEmpty ? (session.fileURL == nil ? "No shots recorded." :
                        "No shots detected. Open the full recording and use + to log a shot.") :
                        "No attempts in this filter.").font(.subheadline).foregroundStyle(.secondary)
            }
            LazyVStack(spacing: 0) {
                ForEach(shots) { shot in
                    row(shot, number: numbers[shot.id] ?? 0)
                    Divider()
                }
            }
        }
    }

    private func missButton(_ title: String, shots: [UUID]) -> some View {
        Button {
            if let shot = workout.attempts.first(where: { $0.id == shots.first }) { session.review(shot) }
        } label: {
            HStack(spacing: 4) {
                cell("\(shots.count)", title)
                if !shots.isEmpty && session.fileURL != nil { Image(systemName: "play.circle") }
            }.foregroundStyle(Color.mintCourt).frame(minHeight: 44)
        }.disabled(shots.isEmpty || session.fileURL == nil)
    }

    private func splits(_ report: DrillReview) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text("Shooting splits").font(.headline)
                Spacer()
                Button("All times") { block = nil }.foregroundStyle(Color.mintCourt)
                    .font(.subheadline.weight(.medium)).frame(minHeight: 44).disabled(block == nil)
            }
            HStack(alignment: .bottom, spacing: 4) {
                ForEach(report.blocks) { section in
                    let pct = section.totals.percentage
                    let selected = block == nil || block == section.id
                    Button {
                        block = block == section.id ? nil : section.id
                    } label: {
                        VStack(spacing: 5) {
                            RoundedRectangle(cornerRadius: 5).fill(Color.slate)
                                .frame(height: 52)
                                .overlay(alignment: .bottom) {
                                    if let pct {
                                        RoundedRectangle(cornerRadius: 5).fill(Color.mintCourt)
                                            .frame(height: max(3, CGFloat(pct)*0.52))
                                    }
                                }
                            Text(pct.map { "\($0)" } ?? "–").font(.caption2.monospacedDigit())
                                .lineLimit(1).minimumScaleFactor(0.65)
                        }.opacity(selected ? 1 : 0.4)
                    }
                    .accessibilityLabel("From \(courtTime(section.start)), \(section.totals.makes) makes, \(section.totals.misses) misses, \(section.totals.review) to review")
                    .accessibilityAddTraits(block == section.id ? .isSelected : [])
                    .disabled(section.totals.count == 0)
                }
            }
            if let block, report.blocks.indices.contains(block) {
                let item = report.blocks[block], t = item.totals
                Text("\(courtTime(item.start)) – \(courtTime(item.end))  ·  \(t.makes) made, \(t.misses) missed, \(t.review) to review")
                    .font(.footnote.monospacedDigit()).foregroundStyle(Color.mintCourt)
            } else {
                Text("FG% every \(Int(report.interval / 60)) min. Tap a bar to filter the chart and shot log.")
                    .font(.footnote).foregroundStyle(.secondary)
            }
        }
    }

    private func cell(_ value: String, _ label: String) -> some View {
        VStack(spacing: 4) {
            Text(value).font(.headline.monospacedDigit())
            Text(appText(label)).font(.caption2.weight(.medium)).foregroundStyle(.secondary)
        }.frame(maxWidth: .infinity).lineLimit(1).minimumScaleFactor(0.7)
    }

    private func row(_ shot: Attempt, number: Int) -> some View {
        HStack(spacing: 2) {
            Button { session.review(shot) } label: {
                HStack(spacing: 10) {
                    Image(systemName: shot.outcome.symbol).foregroundStyle(shot.outcome.color)
                    VStack(alignment: .leading, spacing: 3) {
                        let zone = shot.range(on: workout.calibration).map { "\($0)PT" } ?? "—"
                        Text("#\(number) · \(appText(shot.outcome.label)) · \(appText(zone))").font(.headline)
                        Text(courtTime(shot.seconds) + (shot.manual ? " · " + appText("Manual") : ""))
                            .font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                    }
                    Spacer()
                    Image(systemName: "play.fill").font(.caption)
                }.contentShape(.rect).frame(minHeight: 60)
            }.disabled(session.fileURL == nil)
            Button { session.locating = shot } label: {
                Image(systemName: shot.spot(on: workout.calibration) == nil ? "mappin" : "mappin.circle.fill")
                    .foregroundStyle(shot.location == nil ? Color.secondary : Color.mintCourt)
                    .frame(width: 44, height: 44)
            }.accessibilityLabel("Set shot location at \(courtTime(shot.seconds))")
            Button { session.editing = shot } label: {
                Image(systemName: "pencil").frame(width: 44, height: 44)
            }.accessibilityLabel("Correct shot at \(courtTime(shot.seconds))")
        }
    }
}

/// The report and the shot player adapt to the actual window, including Split View.
struct ReviewColumns<Primary: View, Detail: View>: View {
    @Environment(\.dynamicTypeSize) private var type
    @ViewBuilder let primary: () -> Primary
    @ViewBuilder let detail: () -> Detail

    var body: some View {
        GeometryReader { proxy in
            let width = proxy.size.width
            if width >= 555 && !type.isAccessibilitySize {
                HStack(alignment: .top, spacing: 20) {
                    ScrollView { primary().padding(.bottom, 18) }
                        .frame(width: (width - 20) * 0.5)
                    ScrollView { detail().padding(.bottom, 18) }
                        .frame(maxWidth: .infinity)
                }.scrollBounceBehavior(.basedOnSize)
            } else {
                ScrollView {
                    VStack(spacing: 18) {
                        primary()
                        detail()
                    }.padding(.bottom, 24)
                }.scrollBounceBehavior(.basedOnSize)
            }
        }
    }
}

private struct WorkoutLogDocument: FileDocument {
    static var readableContentTypes: [UTType] { [.json] }
    private let data: Data

    init(_ log: WorkoutExchange) throws {
        data = try JSONEncoder().encode(log)
    }

    init(configuration: ReadConfiguration) throws {
        guard let bytes = configuration.file.regularFileContents else { throw CocoaError(.fileReadCorruptFile) }
        data = bytes
    }

    func fileWrapper(configuration: WriteConfiguration) throws -> FileWrapper {
        FileWrapper(regularFileWithContents: data)
    }
}
