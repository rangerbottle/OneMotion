import SwiftUI

struct Review: View {
    let session: PracticeSession
    @AppStorage("autoAnalyze") private var automatic = true
    @Environment(\.accessibilityReduceMotion) private var reduced
    @Environment(\.dynamicTypeSize) private var type
    private var playback: Playback { session.playback }
    private var analyzing: Bool { session.flow.showingReport }

    var body: some View {
        GeometryReader { proxy in
            let wide = proxy.size.width >= 610 && !type.isAccessibilitySize
            let short = proxy.size.height < 390
            let split = wide && (analyzing || short)
            let gutter: CGFloat = split ? 20 : 0
            let width = split ? (proxy.size.width - gutter) * 0.54 : proxy.size.width
            let layout = split ? AnyLayout(HStackLayout(alignment: .top, spacing: gutter))
                               : AnyLayout(VStackLayout(spacing: 12))
            let available = proxy.size.height
            let height = max(145, split ? available - 98 : analyzing ? min(available * 0.47, 405) : available - 266)
            ScrollView {
                layout {
                    VStack(spacing: 8) {
                        HStack(spacing: 6) {
                            screen
                            if analyzing, let film = session.film {
                                ReferencePlayer(film: film, playback: session.reference)
                            }
                        }.frame(height: height)
                        transport
                    }
                    .frame(width: max(width, 0))
                    if analyzing {
                        Group {
                            if split {
                                ScrollView {
                                    AnalysisPane(session: session).padding(.bottom, 22)
                                }
                                .scrollIndicators(.hidden)
                                .frame(height: available)
                            } else {
                                AnalysisPane(session: session).padding(.bottom, 22)
                            }
                        }
                        .frame(maxWidth: .infinity)
                        .transition(reduced ? .opacity : .move(edge: split ? .trailing : .bottom).combined(with: .opacity))
                    } else {
                        clipOptions.frame(maxWidth: .infinity)
                            .transition(.opacity)
                    }
                }
                .frame(maxWidth: .infinity)
                .animation(reduced ? nil : .spring(response: 0.43, dampingFraction: 0.96), value: split)
            }
            .scrollIndicators(.hidden)
            .scrollBounceBehavior(.basedOnSize)
            .transaction { transaction in
                if reduced { transaction.animation = nil }
            }
        }
    }

    private var screen: some View {
        let pose = session.showPose && analyzing ? session.track?.frame(at: playback.position * 1000) : nil
        return ZStack {
            Color.black
            Film(player: playback.player, frame: pose)
                .accessibilityLabel("Your shot")
            VStack {
                HStack(alignment: .top) {
                    if analyzing, let current = currentPhase {
                        Label(current.degraded || current.censored ? appText(current.title) + " · " + appText("Limited") : appText(current.title), systemImage: "scope")
                            .font(.caption.bold())
                            .foregroundStyle(current.phase == session.report?.release?.id ? Color.orangeCourt : .white)
                            .padding(.horizontal, 12).frame(minHeight: 35)
                            .background(.black.opacity(0.75), in: Capsule())
                    } else {
                        Text(session.film == nil ? "YOUR CLIP" : "YOU").tracking(AppLanguage.shared.chinese ? 0 : 1)
                            .font(.caption2.bold())
                            .padding(.horizontal, 12).frame(minHeight: 35)
                            .background(.black.opacity(0.75), in: Capsule())
                    }
                    Spacer()
                    if analyzing, session.track != nil {
                        Button {
                            session.showPose.toggle()
                        } label: {
                            Image(systemName: "figure.basketball")
                                .font(.title3)
                                .foregroundStyle(session.showPose ? Color.mintCourt : .white)
                                .frame(width: 44, height: 44)
                                .background(.black.opacity(0.78), in: Circle())
                        }
                        .accessibilityLabel(session.showPose ? "Hide skeleton" : "Show skeleton")
                    }
                }
                Spacer()
            }.padding(12)
        }
        .clipShape(RoundedRectangle(cornerRadius: 22))
    }

    private var currentPhase: Report.Phase? {
        guard let report = session.report else { return nil }
        let ms = playback.position * 1000
        if let release = report.release, abs(ms - Double(release.time)) < 10 { return release }
        return report.phases.last { Double($0.startMs) <= ms }
    }

    private var transport: some View {
        VStack(spacing: 0) {
            Slider(value: Binding(get: { playback.position }, set: { playback.seek(to: $0) }),
                   in: 0...max(playback.duration, 0.001))
                .accessibilityLabel("Shot timeline")
                .accessibilityValue(String(format: "%.2f seconds", playback.position))
                .overlay(alignment: .topLeading) {
                    if analyzing, let release = session.release {
                        GeometryReader { proxy in
                            let progress = Double(release) / max(playback.duration * 1000, 1)
                            Capsule().fill(Color.orangeCourt).frame(width: 3, height: 8)
                                .offset(x: 13 + max(0, proxy.size.width - 28) * min(1, max(progress, 0)), y: -2)
                        }.allowsHitTesting(false)
                    }
                }
            HStack(spacing: 4) {
                Button { playback.toggle() } label: {
                    Image(systemName: playback.playing ? "pause.fill" : "play.fill")
                        .font(.headline).frame(width: 44, height: 44)
                }
                .accessibilityLabel(playback.playing ? "Pause" : "Play")
                Text(String(format: "%.2f / %.2fs", playback.position, playback.duration))
                    .monospacedDigit().font(.caption.weight(.semibold)).foregroundStyle(.secondary)
                    .lineLimit(1).minimumScaleFactor(0.78)
                Spacer(minLength: 1)
                if let track = session.track, analyzing, !track.frames.isEmpty {
                    ForEach([-1, 1], id: \.self) { direction in
                        Button {
                            let target = track.step(from: playback.position * 1000, forward: direction > 0)
                            playback.seek(to: Double(target) / 1000)
                        } label: {
                            Image(systemName: direction < 0 ? "backward.frame" : "forward.frame")
                                .frame(width: 44, height: 44)
                        }
                        .accessibilityLabel(direction < 0 ? "Previous frame" : "Next frame")
                    }
                }
                Button { playback.slowDown() } label: {
                    Text(String(format: "%g×", playback.rate))
                        .font(.subheadline.bold().monospacedDigit())
                        .frame(minWidth: 52, minHeight: 44).contentShape(.rect)
                }
                .accessibilityLabel("Playback speed, \(playback.rate.formatted()) times")
            }
        }
    }

    private var clipOptions: some View {
        VStack(spacing: 14) {
            Button { session.dispatch(.analyze) } label: {
                ActionLabel(title: session.flow.result == .none ? "Analyze on iPhone" : "View analysis",
                            symbol: "waveform.path.ecg")
            }.accessibilityIdentifier("analyzeShot")
            if session.flow.result == .none {
                Text(automatic ? "Unfold or tap to analyze on this iPhone. Your clip stays here." :
                         "Analyze offline. Your clip stays on this iPhone.")
                    .font(.footnote).foregroundStyle(.secondary).multilineTextAlignment(.center)
            }
            Button("Retake shot") { session.confirmDiscard = true }
                .font(.subheadline.weight(.semibold)).frame(minHeight: 44)
        }.padding(.horizontal, 6).padding(.bottom, 10)
    }
}

private struct AnalysisPane: View {
    let session: PracticeSession

    var body: some View {
        VStack(alignment: .leading, spacing: 22) {
            if session.flow.result == .pending {
                ProgressView(session.local == nil ? "Analyzing your shot…" : "Comparing on server…")
                    .frame(minHeight: 60)
            } else if let report = session.report {
                if session.local != nil {
                    Button("Back to on-device review", systemImage: "iphone") { session.showLocal() }
                        .frame(minHeight: 44)
                }
                phases(report)
                if session.trackError {
                    Button("Retry skeleton overlay", systemImage: "arrow.clockwise") { session.loadTrack() }
                        .foregroundStyle(Color.mintCourt).font(.subheadline).frame(minHeight: 44)
                } else if session.track == nil {
                    ProgressView("Loading skeleton…").font(.footnote)
                }
                summary(report)
                if let server = (try? Server(session.webEndpoint)) ?? session.service?.server {
                    Link(destination: server.athleteLink(id: report.analysisId, inferWebPort: session.webEndpoint.isEmpty)) {
                        HStack {
                            Image(systemName: "figure.basketball")
                            Text("Open Athlete view").font(.subheadline.bold())
                            Spacer()
                            Image(systemName: "arrow.up.right")
                        }.padding(16).background(Color.slate, in: RoundedRectangle(cornerRadius: 16))
                    }
                }
                if let track = session.track, let shot = session.shot {
                    let coach = ShotCoach(track: track, releaseMS: report.release?.time)
                    if let film = session.film, report.release?.censored == false, film.anchor("release") != nil {
                        ReleaseButton(url:shot.url,start:0,track:track,coach:coach,film:film,side:.right,
                                      source:.server,report:report) {
                            session.playback.pause()
                            session.reference.pause()
                        }
                    }
                    ShotTools(coach: coach, track: track, source: shot.url, start: 0, playback: session.playback, film: session.film)
                    CoachPanel(coach: coach,
                               report: report, track: track, source: shot.url, start: 0, playback: session.playback) { ms, _ in
                        session.playback.seek(to: Double(ms)/1000)
                    }.id(report.analysisId)
                } else {
                    FormComparison(report: report)
                }
                Button { session.confirmDiscard = true } label: {
                    ActionLabel(title: "Record another shot", symbol: "video.fill")
                }
            } else if let result = session.local, let file = session.shot {
                LocalRelease(coach: result.coach, hasFilm: session.film != nil) { ms in
                    session.inspect(ms, phase: "release")
                }
                ShotTools(coach: result.coach, track: result.track, source: file.url,
                          start: 0, playback: session.playback, film: session.film)
                LocalMatchPanel(coach: result.coach, track: result.track, source: result.source, film: session.film,
                                url: file.url, start: 0, playback: session.playback) { time in
                    session.inspect(time, phase: "release")
                }.id(file.url)
                CoachPanel(coach: result.coach, report: nil, track: result.track, source: file.url,
                           start: 0, playback: session.playback, seek: session.inspect)
                if let message = session.message { Text(appText(message)).font(.footnote).foregroundStyle(.secondary) }
                serverButton
                Button { session.confirmDiscard = true } label: {
                    ActionLabel(title: "Record another shot", symbol: "video.fill")
                }
            } else if session.flow.result == .failed {
                VStack(alignment: .leading, spacing: 14) {
                    Label("Analysis unavailable", systemImage: "exclamationmark.circle").font(.headline)
                    Text(appText(session.message ?? "Your clip is still available.")).foregroundStyle(.secondary)
                    serverButton
                    Button("Try again on iPhone", systemImage: "arrow.clockwise") { session.dispatch(.retry) }
                        .frame(maxWidth: .infinity, minHeight: 44).font(.headline)
                }
                .padding(18).background(Color.slate, in: RoundedRectangle(cornerRadius: 22))
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private var serverButton: some View {
        ServerAnalysisButton(endpoint: session.endpoint, excerpt: false) { session.dispatch(.requestServer) }
    }

    private func phases(_ report: Report) -> some View {
        VStack(alignment: .leading, spacing: 13) {
            Text("Shot phases").font(.title3.bold()).tracking(AppLanguage.shared.chinese ? 0 : -0.4)
            HStack(alignment: .top, spacing: 4) {
                ForEach(report.phases) { phase in
                    let release = phase.id == report.release?.id
                    Button {
                        session.playback.seek(to: Double(phase.time) / 1000)
                    } label: {
                        VStack(spacing: 8) {
                            Capsule().fill(release ? Color.orangeCourt : .white.opacity(0.24)).frame(height: 4)
                            Text(appText(phase.title)).font(.caption.bold())
                                .foregroundStyle(release ? Color.orangeCourt : .white)
                            Text(phase.degraded || phase.censored || phase.anchorMs == nil ? "Limited" : String(format: "%.2fs", Double(phase.time) / 1000))
                                .font(.caption2.monospacedDigit()).foregroundStyle(.secondary)
                        }
                        .lineLimit(1).minimumScaleFactor(0.7)
                        .frame(maxWidth: .infinity, minHeight: 50).contentShape(.rect)
                    }
                    .accessibilityIdentifier("phase-\(phase.phase)")
                }
            }
        }
    }

    private func summary(_ report: Report) -> some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                Text("Shot review").font(.title3.bold()).tracking(AppLanguage.shared.chinese ? 0 : -0.4)
                Spacer()
                if let score = report.similarityScore {
                    Text("\(Int(score.rounded()))/100").font(.title2.bold().monospacedDigit())
                        .foregroundStyle(Color.mintCourt).accessibilityLabel("Similarity \(score.formatted()) out of 100")
                }
            }
            if let capture = report.captureQuality, capture.status != "pass", let tip = capture.guidance?.first {
                Label(appText(tip), systemImage: "viewfinder").foregroundStyle(Color.orangeCourt).font(.subheadline)
            }
            if let feedback = report.feedback.first {
                Text(appText(feedback.message)).font(.subheadline).foregroundStyle(.secondary)
                Text(appText(feedback.cue)).font(.headline)
            } else if let reason = report.quality?.reasons.first, report.similarityScore == nil {
                Text("No score · \(appText(reason))").font(.subheadline).foregroundStyle(.secondary)
            } else if let drill = session.drill {
                Text(appText(drill.cue)).font(.subheadline)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(18).background(Color.slate, in: RoundedRectangle(cornerRadius: 20))
    }

}

struct FormComparison: View {
    let report: Report
    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Form comparison").font(.title3.bold()).tracking(AppLanguage.shared.chinese ? 0 : -0.4)
            Text("Curry v3 · Single reference").foregroundStyle(.secondary).font(.footnote)
            if !report.timingReliable {
                Text("Timing comparison unavailable for this clip.").font(.footnote).foregroundStyle(.secondary)
            }
            if report.metrics.contains(where: \.reliable) {
                reliableMetrics(report)
            }
            let unavailable = report.metrics.filter { !$0.reliable }
            if !unavailable.isEmpty {
                Text("Limited measurements").font(.subheadline.bold())
                let grouped = Dictionary(grouping: unavailable) { $0.unavailableReason ?? "Insufficient evidence" }
                ForEach(grouped.keys.sorted(), id: \.self) { reason in
                    VStack(alignment: .leading, spacing: 6) {
                        Text((grouped[reason] ?? []).map { appText($0.title) }.joined(separator: " · "))
                            .font(.subheadline.weight(.medium))
                        Text(appText(reason)).font(.footnote).foregroundStyle(.secondary)
                    }
                    Divider()
                }
            }
        }
    }

    private func reliableMetrics(_ report: Report) -> some View {
        Grid(alignment: .leading, horizontalSpacing: 12, verticalSpacing: 11) {
            GridRow {
                Text("Metric").frame(maxWidth: .infinity, alignment: .leading)
                Text("You").gridColumnAlignment(.trailing)
                Text("Ref.").gridColumnAlignment(.trailing)
            }.font(.caption.bold()).foregroundStyle(.secondary)
            ForEach(report.metrics.filter(\.reliable)) { metric in
                GridRow {
                    Text(appText(metric.title))
                    Text(metric.display(metric.value)).foregroundStyle(Color.mintCourt)
                    Text(metric.display(metric.benchmarkMedian)).foregroundStyle(.secondary)
                }
                .font(.subheadline.monospacedDigit())
                Divider()
            }
        }
    }
}
