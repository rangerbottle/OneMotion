import SwiftUI

/// Per-clip checks and benchmark evidence stay separate. Reopening a section
/// never submits another clip, and frame controls operate on the original.
struct CoachPanel: View {
    let coach: ShotCoach
    let report: Report?
    let track: PlayerTrack
    let source: URL
    let start: Double
    let playback: Playback
    let seek: (Int, String) -> Void
    @State private var hands: HandReview?
    @State private var tab = 0
    @AppStorage("shootingSide") private var side = ShootingSide.right
    @State private var image: CGImage?
    @State private var unavailable = false

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                Text("Shot coach").font(.title2.bold()).tracking(AppLanguage.shared.chinese ? 0 : -0.5)
                Spacer()
                if let score = report?.similarityScore {
                    Text("\(Int(score.rounded()))/100").font(.headline.monospacedDigit())
                        .foregroundStyle(Color.mintCourt).accessibilityLabel("Similarity \(score.formatted()) out of 100")
                }
            }
            Picker("Review focus", selection: $tab) {
                Text("Body").tag(0)
                Text("Hands").tag(1)
                if report != nil { Text("Curry v3").tag(2) }
            }.pickerStyle(.segmented)
            if tab == 0 {
                if let feedback = report?.feedback.first {
                    Label(appText(feedback.cue), systemImage: "lightbulb").font(.headline)
                    Text(appText(feedback.message)).font(.subheadline).foregroundStyle(.secondary)
                }
                if let priority = coach.checks.first(where: { $0.level == .review }) {
                    check(priority)
                    DisclosureGroup("Other checks") {
                        ForEach(coach.checks.filter { $0.id != priority.id }) { item in check(item) }
                    }
                } else {
                    let visible = coach.checks.filter { $0.level == .observed }
                    if let first = visible.first { check(first) }
                    else { Text("Limited view. Check the release frame manually.").font(.subheadline) }
                    DisclosureGroup("All checks") {
                        ForEach(coach.checks.filter { $0.id != visible.first?.id }) { item in check(item) }
                    }
                }
                Text("These checks describe this clip only. Camera angle can change how a movement looks.")
                    .font(.footnote).foregroundStyle(.secondary)
            } else if tab == 1 {
                handPanel
            } else if let report {
                if report.quality?.status == "insufficient" {
                    Text(appText(report.quality?.reasons.first ?? "Limited comparison evidence."))
                        .font(.subheadline).foregroundStyle(.secondary)
                }
                if let quality = report.captureQuality, quality.status != "pass", let tip = quality.guidance?.first {
                    Label(appText(tip), systemImage: "viewfinder").font(.subheadline).foregroundStyle(Color.orangeCourt)
                }
                FormComparison(report: report)
            }
        }
        .accessibilityIdentifier("shotCoach")
        #if DEBUG && targetEnvironment(simulator)
        .onAppear {
            if ProcessInfo.processInfo.arguments.contains("-handsCheck") { tab = 1 }
        }
        #endif
    }

    private var handPanel: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text("Shooting hand").font(.subheadline.weight(.medium))
                Picker("Shooting hand", selection: $side) {
                    ForEach(ShootingSide.allCases, id: \.self) { Text(appText($0.rawValue)).tag($0) }
                }.pickerStyle(.segmented).frame(maxWidth: 150)
            }
            if let anchor = coach.release {
                let ms = playback.playing ? nil : Int((max(0, playback.position - start)*1000).rounded())
                ZStack {
                    Color.black
                    if ms == nil {
                        Button("Pause to inspect hands", systemImage: "pause.circle") { playback.pause() }
                            .foregroundStyle(Color.mintCourt).frame(minHeight: 44)
                    } else if let image {
                        Image(decorative: image, scale: 1).resizable().scaledToFit()
                    } else if unavailable {
                        Text("Hands out of view at this frame").font(.footnote).foregroundStyle(.secondary)
                    } else { ProgressView() }
                }
                .frame(height: 190).clipShape(RoundedRectangle(cornerRadius: 16))
                .task(id: ms) {
                    unavailable = false
                    image = nil
                    if let ms, let frame = track.frame(at: Double(ms)) {
                        let crop = await HandReview.closeUp(source, start: start, frame: frame)
                        guard !Task.isCancelled else { return }
                        image = crop
                    }
                    unavailable = image == nil
                }
                HStack {
                    step("backward.frame", forward: false, at: ms ?? anchor)
                    Spacer()
                    Button {
                        seek(anchor, "release")
                    } label: {
                        Text(ms.map { String(format: appText("Release  %+.0f ms"), Double($0 - anchor)) } ?? appText("Go to release"))
                            .monospacedDigit().font(.subheadline.weight(.medium)).frame(minHeight: 44)
                    }
                    Spacer()
                    step("forward.frame", forward: true, at: ms ?? anchor)
                }.foregroundStyle(Color.mintCourt)
                if hands == nil { ProgressView("Checking hand visibility…").font(.footnote) }
            } else {
                Text("No clear release frame. Film the ball and both wrists through the finish.")
                    .font(.footnote).foregroundStyle(.secondary)
            }
            if let spacing = coach.spacing { check(spacing) }
            ForEach((hands ?? HandReview()).checks(side: side, release: coach.release)) { item in check(item) }
        }
        .task {
            guard hands == nil else { return }
            let result = await HandReview.inspect(source, track: track, release: coach.release, start: start)
            if !Task.isCancelled { hands = result }
        }
        .onAppear {
            if let ms = coach.release { seek(ms, "release") }
        }
    }

    private func step(_ icon: String, forward: Bool, at ms: Int) -> some View {
        let next = track.step(from: Double(ms), forward: forward)
        return Button {
            seek(next, "release")
        } label: {
            Image(systemName: icon).frame(width: 44, height: 44)
        }
        .accessibilityLabel(forward ? "Next frame" : "Previous frame")
        .disabled(next == ms || playback.playing)
    }

    private func check(_ check: ShotCoach.Check) -> some View {
        let color: Color = switch check.level {
        case .review: .orangeCourt
        case .observed: .mintCourt
        case .manual, .limited: .secondary
        }
        return VStack(alignment: .leading, spacing: 9) {
            HStack {
                Text(appText(check.id.rawValue)).font(.headline)
                Spacer()
                Text(appText(check.level.rawValue)).font(.caption.bold()).foregroundStyle(color)
            }
            Text(appText(check.message)).font(.subheadline).foregroundStyle(.secondary)
            if check.level != .limited {
                Label(appText(check.drill), systemImage: "figure.basketball")
                    .font(.subheadline.weight(.medium)).foregroundStyle(.white, Color.mintCourt)
            }
            if let ms = check.ms {
                Button {
                    let phase = switch check.id {
                    case .lean, .shoulders: "load"
                    case .rhythm, .extensionTiming, .path: "lift"
                    case .spacing: "follow_through"
                    default: "release"
                    }
                    seek(ms, phase)
                } label: {
                    Label(String(format: appText("Check frame  %.2fs"), Double(ms)/1000), systemImage: "scope")
                        .font(.footnote.bold().monospacedDigit()).foregroundStyle(Color.mintCourt)
                        .frame(minHeight: 44)
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, 15).padding(.top, 15).padding(.bottom, check.ms == nil ? 15 : 3)
        .background(Color.slate, in: RoundedRectangle(cornerRadius: 18))
    }
}
