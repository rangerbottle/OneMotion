import SwiftUI
import PhotosUI

struct ReferencePlayer: View {
    let film: ReferenceFilm
    let playback: Playback

    var body: some View {
        Film(player: playback.player, frame: film.track.frame(at: playback.position * 1000))
            .background(.black)
            .overlay(alignment: .topLeading) {
                Text("Curry v3").font(.caption.bold()).padding(9)
                    .background(.black.opacity(0.72), in: Capsule()).padding(10)
            }
            .overlay(alignment: .bottomTrailing) {
                Button { playback.toggle() } label: {
                    Image(systemName: playback.playing ? "pause.fill" : "play.fill")
                        .frame(width: 44, height: 44).background(.black.opacity(0.75), in: Circle())
                }
                .accessibilityLabel(playback.playing ? "Pause Curry" : "Play Curry")
                .padding(8).padding(.bottom, 6)
            }
            .overlay(alignment: .bottom) {
                if let release = film.anchor("release") {
                    GeometryReader { geometry in
                        let width = geometry.size.width
                        Capsule().fill(.white.opacity(0.4)).frame(height: 3)
                        Capsule().fill(Color.mintCourt)
                            .frame(width: width * min(1, playback.position / film.duration), height: 3)
                        Capsule().fill(Color.orangeCourt).frame(width: 3, height: 10)
                            .offset(x: (width-3) * release / film.duration, y: -4)
                    }
                    .frame(height: 4).padding(.horizontal, 14).padding(.bottom, 8)
                    .allowsHitTesting(false)
                }
            }
            .clipShape(RoundedRectangle(cornerRadius: 18))
    }
}

struct LocalRelease: View {
    let coach: ShotCoach
    let hasFilm: Bool
    let inspect: (Int) -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 7) {
            HStack {
                Label("On device", systemImage: "iphone").font(.subheadline.weight(.semibold))
                    .foregroundStyle(Color.mintCourt)
                Spacer()
                if let ms = coach.release {
                    Button { inspect(ms) } label: {
                        Label(String(format: appText("Release · %.2fs"), Double(ms)/1000), systemImage: "scope")
                            .monospacedDigit().font(.subheadline.weight(.medium))
                            .padding(.horizontal, 12).frame(minHeight: 44)
                            .background(Color.slate, in: Capsule())
                    }.foregroundStyle(.white).accessibilityIdentifier("localRelease")
                }
            }
            if coach.release == nil {
                Text("Release unclear. Step through the clip and check the ball and wrists.")
            } else {
                let source = coach.usesFlight ? "ball flight" : "wrist lift"
                Text(hasFilm ? "Based on \(appText(source)). Curry’s speed is unverified." :
                        "Release estimated from \(appText(source)). Use the timeline to check the frame.")
            }
        }.font(.footnote).foregroundStyle(.secondary)
    }
}

/// Only an explicit confirmation can submit a clip, even with a saved endpoint.
struct ServerAnalysisButton: View {
    let endpoint: String
    let excerpt: Bool
    let submit: () -> Void
    @State private var confirm = false

    var body: some View {
        if let server = try? Server(endpoint) {
            Button("Compare on server", systemImage: "network") { confirm = true }
                .foregroundStyle(Color.mintCourt).frame(minHeight: 44)
                .confirmationDialog("Send video to \(server.url.host ?? "your server")?", isPresented: $confirm,
                                    titleVisibility: .visible) {
                    Button("Send clip", action: submit)
                    Button("Cancel", role: .cancel) {}
                } message: {
                    Text(excerpt ? "Only this silent excerpt will be sent for a scored Curry comparison." :
                            "The entire selected clip, including any original audio, will be sent for a scored Curry comparison.")
                }
        }
    }
}

struct ComparePanel: View {
    let session: TrainingSession
    let practice: PracticeSession
    private var comparison: ShotComparison { session.comparison }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            if let message = comparison.error { Text(appText(message)).font(.footnote).foregroundStyle(.secondary) }
            if let entry = comparison.current {
                if let report = entry.report {
                    phases(report, coach: entry.coach)
                    if entry.film == nil {
                        Text("Reference replay unavailable. The measurements are still available.")
                            .font(.footnote).foregroundStyle(.secondary)
                    } else if entry.coach?.usesFlight == true {
                        Text("Release estimated from the rising ball.").font(.footnote).foregroundStyle(.secondary)
                    }
                } else if let coach = entry.coach {
                    LocalRelease(coach: coach, hasFilm: entry.film != nil) { ms in
                        comparison.inspect(ms, matching: "release", in: session)
                    }
                }
                if let coach = entry.coach, let track = entry.player, let url = session.fileURL {
                    ShotTools(coach: coach, track: track, source: url, start: entry.origin,
                              playback: session.playback, workout: session.workout, film: entry.film,
                              attempt: session.workout.attempts.first { $0.id == session.focusedShot })
                        .id(entry.report?.analysisId ?? session.focusedShot?.uuidString)
                    if entry.report == nil {
                        LocalMatchPanel(coach: coach, track: track, source: entry.source, film: entry.film,
                                        url: url, start: entry.origin, playback: session.playback) { time in
                            comparison.inspect(time, matching: "release", in: session)
                        }.id(session.focusedShot)
                    }
                    if let report = entry.report, let film = entry.film, report.release?.censored == false,
                       film.anchor("release") != nil {
                        ReleaseButton(url:url,start:entry.origin,track:track,coach:coach,film:film,side:.right,
                                      source:.server,report:report) {
                            session.playback.pause()
                            comparison.pause()
                        }
                    }
                    DisclosureGroup("Body, hands & evidence") {
                        CoachPanel(coach: coach, report: entry.report, track: track,
                                   source: url, start: entry.origin, playback: session.playback) { ms, phase in
                            comparison.inspect(ms, matching: phase, in: session)
                        }.id(entry.report?.analysisId ?? session.focusedShot?.uuidString)
                    }.font(.subheadline.weight(.medium)).frame(minHeight: 44)
                } else if let report = entry.report {
                    if let item = report.feedback.first { Text(appText(item.message)); Text(appText(item.cue)).bold() }
                    FormComparison(report: report)
                }
            }
            if comparison.busy {
                ProgressView("Analyzing the selected shot…").frame(minHeight: 60)
            } else {
                if comparison.current == nil {
                    Button { comparison.analyzeOnDevice(session) } label: {
                        ActionLabel(title: "Analyze on iPhone", symbol: "figure.basketball")
                    }.accessibilityIdentifier("compareAttempt")
                    Text(ReferenceFilm.local == nil ? "Body and hand review works offline. Your clip stays on this device." :
                            "Review your form alongside Curry v3. Both clips stay on this device.")
                        .font(.footnote).foregroundStyle(.secondary)
                }
                if comparison.current?.report == nil {
                    ServerAnalysisButton(endpoint: practice.endpoint, excerpt: true) {
                        comparison.compare(session, endpoint: practice.endpoint)
                    }
                } else {
                    Button("Review on iPhone", systemImage: "iphone") { comparison.analyzeOnDevice(session) }
                        .frame(minHeight: 44)
                }
            }
        }.frame(maxWidth: .infinity, alignment: .leading)
    }

    private func phases(_ report: Report, coach: ShotCoach?) -> some View {
        ScrollView(.horizontal) {
            HStack(spacing: 6) {
                ForEach(report.phases) { phase in
                    Button {
                        comparison.jump(phase, in: session)
                    } label: {
                        VStack(spacing: 3) {
                            Text(appText(phase.title)).bold()
                            if phase.phase == "release", let coach {
                                Text(coach.release.map { String(format: "%.2fs", Double($0)/1000) } ?? "Limited")
                            } else {
                                Text(phase.degraded || phase.censored || phase.anchorMs == nil ? "Limited" :
                                        String(format: "%.2fs", Double(phase.time)/1000))
                            }
                        }
                        .font(.caption).monospacedDigit().padding(.horizontal, 10).frame(minHeight: 48)
                        .background(phase.phase == comparison.phase ? Color.orangeCourt : .slate, in: RoundedRectangle(cornerRadius: 12))
                        .foregroundStyle(phase.phase == comparison.phase ? .black : .white)
                    }
                    .disabled(phase.phase == "release" && coach != nil && coach?.release == nil)
                }
            }
        }.scrollIndicators(.hidden)
    }
}

/// Both drill excerpts and standalone shots use the same comparison and cue.
/// Imported clips are temporary, never sent to a server or saved to the log.
struct LocalMatchPanel: View {
    let coach: ShotCoach
    let track: PlayerTrack
    let source: ShotCoach.Source
    let film: ReferenceFilm?
    let url: URL
    let start: Double
    let playback: Playback
    let align: (Int) -> Void
    @AppStorage("shootingSide") private var side = ShootingSide.right
    @State private var imported: PhotosPickerItem?
    @State private var loading = false
    @State private var error: String?
    @State private var other: LocalPair?
    @State private var kind = 0

    private var yours: ReleaseAngles? {
        coach.release.flatMap { ReleaseAngles(track: track, time: $0, side: side) }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Compare your release").font(.headline)
            Picker("Reference", selection: $kind) {
                Text("Curry v3").tag(0)
                Text("My shot").tag(1)
                Text("Another player").tag(2)
            }.pickerStyle(.segmented).disabled(loading)
            if let ms = coach.release {
                if kind == 0 {
                    if let film, film.anchor("release") != nil {
                        ReleaseButton(url:url,start:start,track:track,coach:coach,film:film,side:side,source:source) {
                            playback.pause()
                            align(ms)
                        }
                        Button {
                            align(ms)
                        } label: {
                            Label("Align both release frames", systemImage: "scope").frame(minHeight: 44)
                        }.accessibilityIdentifier("alignCurryRelease")
                        Picker("Shooting hand", selection: $side) {
                            ForEach(ShootingSide.allCases, id: \.self) { Text(appText($0.rawValue)).tag($0) }
                        }.pickerStyle(.segmented)
                        if source == .coreML, let sample = film.releaseAngles, let yours {
                            AngleComparison(yours: yours, sample: sample, name: "Curry v3")
                        } else {
                            Text(source == .vision ? "Visual comparison only. These two poses use different detectors." :
                                 "Need five clear side-view frames with shoulder, elbow, wrist and hip visible.")
                                .font(.footnote).foregroundStyle(.secondary)
                        }
                        Text("One reference shot. Playback speed is unverified. Compare positions, not tempo.")
                            .font(.caption).foregroundStyle(.secondary)
                    } else {
                        Text("No verified Curry clip on this device. Pair with a clip from Photos or use the optional server comparison.")
                            .font(.footnote).foregroundStyle(.secondary)
                    }
                } else {
                    let pickerTitle = appText(kind == 1 ? "Choose an earlier shot" : "Choose a player's shot")
                    PhotosPicker(selection: $imported, matching: .videos, preferredItemEncoding: .current) {
                        Label(pickerTitle, systemImage: "photo.on.rectangle.angled").frame(minHeight: 44)
                    }.disabled(loading)
                    Text("One shot, up to 12 seconds and 50 MB. Use a matching camera angle. Processed on this device.")
                        .font(.caption).foregroundStyle(.secondary)
                    if loading { ProgressView("Finding the release…") }
                    if let error { Text(appText(error)).font(.footnote).foregroundStyle(.secondary) }
                }
            } else {
                Text("No clear release. Keep the shooting arm visible throughout the shot.").font(.footnote)
            }
            if let cue = coach.checks.first(where: { $0.level == .review }) {
                Divider()
                Label("Next set · \(appText(cue.id.rawValue))", systemImage: "lightbulb")
                    .font(.subheadline.bold()).foregroundStyle(Color.mintCourt)
                Text(appText(cue.message)).font(.footnote).foregroundStyle(.secondary)
                Text(appText(cue.drill)).font(.subheadline)
            }
        }
        .padding(14).background(Color.slate, in: RoundedRectangle(cornerRadius: 16))
        .task(id: imported) {
            guard let imported, let ms = coach.release else { return }
            error = nil
            loading = true
            playback.pause()
            defer { loading = false }
            do {
                guard let file = try await imported.loadTransferable(type: ShotFile.self) else { throw PracticeError.clip }
                let duration = try await file.validatedDuration()
                try Task.checkCancellation()
                let next = try await LocalShot.analyze(file.url)
                try Task.checkCancellation()
                guard let release = next.coach.release else {
                    throw PracticeError.unavailable("No clear release in that clip. Choose a side view of one shot.")
                }
                other = LocalPair(file: file, duration: duration, track: next.track, anchor: release,
                                  original: ms, matched: source == next.source, name: kind == 1 ? "Earlier" : "Player")
            } catch {
                if !Task.isCancelled { self.error = error.localizedDescription }
            }
            self.imported = nil
        }
        .sheet(item: $other) { pair in
            PairedRelease(pair: pair, url: url, start: start, track: track, side: side)
        }
    }
}

struct AngleComparison: View {
    let yours, sample: ReleaseAngles
    let name: String

    var body: some View {
        Grid(alignment: .leading, horizontalSpacing: 12, verticalSpacing: 9) {
            GridRow { Text("2D"); Text("You"); Text(appText(name)); Text("Gap") }.foregroundStyle(.secondary)
            row("Elbow", yours.elbow, sample.elbow)
            row("Forearm", yours.forearm, sample.forearm)
        }.font(.subheadline.monospacedDigit()).minimumScaleFactor(0.8)
        Text("Five-frame averages. Gap = you − reference. The forearm angle is measured above horizontal.")
            .font(.caption).foregroundStyle(.secondary)
    }

    private func row(_ title: String, _ a: Double, _ b: Double) -> some View {
        GridRow {
            Text(appText(title))
            Text("\(Int(a.rounded()))°").foregroundStyle(Color.mintCourt)
            Text("\(Int(b.rounded()))°")
            Text(String(format: "%+d°", Int(a.rounded())-Int(b.rounded())))
        }
    }
}

private struct LocalPair: Identifiable {
    let id = UUID()
    let file: ShotFile
    let duration: Double
    let track: PlayerTrack
    let anchor, original: Int
    let matched: Bool
    let name: String
}

/// A shared frame offset with no rescaling or synthetic view reconstruction.
private struct PairedRelease: View {
    let pair: LocalPair
    let url: URL
    let start: Double
    let track: PlayerTrack
    let side: ShootingSide
    @State private var a = Playback()
    @State private var b = Playback()
    @State private var offset = 0.0
    @State private var peerSide: ShootingSide = .right
    @Environment(\.dismiss) private var dismiss

    private var span: ClosedRange<Double> {
        let before = min(600, pair.original, pair.anchor)
        let after = min(400, (track.frames.last?.tMs ?? 0)-pair.original, (pair.track.frames.last?.tMs ?? 0)-pair.anchor)
        return Double(-max(0,before))...Double(max(0,after))
    }

    private func seek() {
        a.seek(to: start+(Double(pair.original)+offset)/1000)
        b.seek(to: (Double(pair.anchor)+offset)/1000)
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    HStack(spacing: 5) {
                        film(a, track, Double(pair.original), "You")
                        film(b, pair.track, Double(pair.anchor), pair.name)
                    }.frame(height: 230)
                    HStack {
                        Button("Align releases", systemImage: "scope") { offset = 0; seek() }.frame(minHeight: 44)
                        Spacer()
                        Text(String(format: "%+.0f ms", offset)).monospacedDigit()
                    }
                    if span.lowerBound < span.upperBound {
                        Slider(value: $offset, in: span).onChange(of: offset) { _,_ in seek() }
                            .accessibilityLabel("Time from each release")
                    }
                    Text("Reference shooting hand").font(.subheadline.bold())
                    Picker("Reference hand", selection: $peerSide) {
                        ForEach(ShootingSide.allCases, id: \.self) { Text(appText($0.rawValue)).tag($0) }
                    }.pickerStyle(.segmented)
                    if pair.matched, let mine = ReleaseAngles(track: track, time: pair.original, side: side),
                       let theirs = ReleaseAngles(track: pair.track, time: pair.anchor, side: peerSide) {
                        Text("At release").font(.headline)
                        AngleComparison(yours: mine, sample: theirs, name: pair.name)
                    } else {
                        Text("Visual comparison only. Matched detectors and two clear side views are needed for angles.")
                            .font(.footnote).foregroundStyle(.secondary)
                    }
                }.padding().frame(maxWidth: 760)
            }
            .navigationTitle("Release comparison").navigationBarTitleDisplayMode(.inline)
            .toolbar { Button("Done") { dismiss() } }
            .onAppear {
                peerSide = side
                a.load(url, duration: start+Double(track.frames.last?.tMs ?? 0)/1000)
                b.load(pair.file.url, duration: pair.duration)
                seek()
            }
            .onDisappear { a.clear(); b.clear() }
        }.preferredColorScheme(.dark).tint(Color.mintCourt)
    }

    private func film(_ playback: Playback, _ track: PlayerTrack, _ anchor: Double, _ name: String) -> some View {
        Film(player: playback.player, frame: track.frame(at: anchor+offset))
            .background(.black)
            .overlay(alignment: .topLeading) {
                Text(appText(name)).font(.caption.bold()).padding(8).background(.black.opacity(0.7), in: Capsule()).padding(6)
            }.clipShape(RoundedRectangle(cornerRadius: 14))
    }
}
