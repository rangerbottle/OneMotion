#if DEBUG && targetEnvironment(simulator)
import SwiftUI

/// A screen-recording harness. Only the window size and hinge samples are
/// scripted. The recorder, shot events, receipt and replay are the app views.
struct DuoDemo: View {
    let session: PracticeSession

    var body: some View {
        GeometryReader { proxy in
            // A headless simulator may boot with only the cover active.
            // Fit the same logical test viewport to either recording surface.
            let canvas = CGSize(width: 951, height: 704)
            let scale = min(proxy.size.width/canvas.width, proxy.size.height/canvas.height)
            let width = min(826, canvas.width - 58)
            let height = min(768, canvas.height - 98)
            let cover = min(width, 392, height * 0.687)
            let turn = session.demoAngle / 180
            let outline = RoundedRectangle(cornerRadius: 36, style: .continuous)
            VStack(spacing: 12) {
                HStack {
                    Text("iPhone Duo").font(.headline)
                    Text("Simulator").foregroundStyle(.secondary)
                    Spacer()
                    Label("Simulated hinge  \(Int(session.demoAngle.rounded()))°", systemImage: "angle")
                        .monospacedDigit().foregroundStyle(Color.mintCourt)
                }
                .font(.subheadline.weight(.semibold)).frame(width: width, height: 24)
                PracticeRoot(session: session)
                    .padding(.vertical, 10)
                    .background(Color.court)
                    .frame(width: cover + (width - cover) * turn, height: height)
                    .overlay {
                        if turn > 0 && turn < 1 {
                            LinearGradient(colors: [.clear, .black.opacity(0.22), .white.opacity(0.05), .clear],
                                           startPoint: .leading, endPoint: .trailing)
                                .frame(width: 24).opacity(sin(.pi * turn))
                        }
                    }
                    .clipShape(outline)
                    .overlay(outline.stroke(.black, lineWidth: 7))
                    .overlay(outline.inset(by: -4).stroke(
                        LinearGradient(colors: [.gray, .white.opacity(0.24), .gray.opacity(0.3), .white.opacity(0.5)],
                                       startPoint: .topLeading, endPoint: .bottomTrailing), lineWidth: 2))
                    .shadow(color: .black.opacity(0.66), radius: 20, y: 6)
                    .allowsHitTesting(session.demoComplete)
                Text(appText(session.demoCaption)).font(.subheadline.weight(.medium))
                    .foregroundStyle(.secondary).frame(height: 22)
            }
            .frame(width: canvas.width, height: canvas.height)
            .background(RadialGradient(colors: [Color(white: 0.17), Color(white: 0.037)],
                                       center: .center, startRadius: 55, endRadius: 560))
            .scaleEffect(scale)
            .position(x: proxy.size.width/2, y: proxy.size.height/2)
        }
        .ignoresSafeArea()
        .statusBarHidden(true)
        .preferredColorScheme(.dark)
        .tint(.orangeCourt)
    }
}

extension PracticeSession {
    func runDuoDemo() async throws {
        guard let drill = Drill.catalog.first(where: { $0.id == "five-spots" }) else { return }
        let fixture = FileManager.default.temporaryDirectory.appending(path: "fixture.mp4")
        guard FileManager.default.fileExists(atPath: fixture.path) else {
            demoCaption = "Add fixture.mp4 to the simulator app’s tmp directory."
            return
        }

        foldChanged(from: nil, to: .closed, automatic: true, degrees: 0)
        try await Task.sleep(for: .seconds(3.2))
        demoCaption = "Cover display   ·   Recording from a local video sample"
        select(drill, continuous: true)
        guard let training else { return }
        await training.simulate(fixture, record: true)
        for _ in 0..<80 where training.stage != .review {
            try await Task.sleep(for: .milliseconds(50))
        }
        guard training.stage == .review else { return }
        demoCaption = "Cover display   ·   Recording stopped"
        try await Task.sleep(for: .seconds(1.6))
        demoCaption = "Unfold to review   ·   The ball follows the hinge"
        try await moveHinge(to: 90, seconds: 1.65)
        try await Task.sleep(for: .milliseconds(600))
        try await moveHinge(to: 180, seconds: 2.05)
        for _ in 0..<40 where training.handoff.showsReceipt {
            try await Task.sleep(for: .milliseconds(50))
        }
        demoCaption = "Inner display   ·   Drill summary"
        try await Task.sleep(for: .seconds(1.75))
        if ProcessInfo.processInfo.arguments.contains("-reviewLog") {
            let folder = FileManager.default.temporaryDirectory
            let data = try Data(contentsOf: folder.appending(path: "workout.json"))
            let logged = try JSONDecoder().decode(Workout.self, from: data)
            let original = folder.appending(path: "original.mov")
            guard training.canLeave, !logged.attempts.isEmpty else { return }
            closeTraining()
            reopen(logged)
            guard let full = self.training else { return }
            try await full.attachDemoVideo(original)
            demoCaption = "Full workout   ·   Local shot log and rolling FG%"
            try await Task.sleep(for: .seconds(4.0))
            if let n = ProcessInfo.processInfo.environment["DEMO_REPLAY"].flatMap(Int.init),
               (1...logged.attempts.count).contains(n) {
                let replay = logged.attempts[n-1]
                demoCaption = "Shot \(n)   ·   \(replay.outcome.label)   ·   Check the exit at the rim"
                full.review(replay)
                try await Task.sleep(for: .seconds((full.currentWindow?.duration ?? 4) + 0.6))
                full.showSummary()
            }
            full.panel = .reels
            demoCaption = "Highlight reels   ·   Cut from the original"
            try await Task.sleep(for: .seconds(3.0))
            let pick = ProcessInfo.processInfo.environment["DEMO_SHOT"].flatMap(Int.init) ?? 1
            let index = min(logged.attempts.count - 1, max(0, pick-1))
            let shot = logged.attempts[index]
            demoCaption = "Shot \(index+1)   ·   Original recording"
            full.review(shot)
            try await Task.sleep(for: .seconds((full.currentWindow?.duration ?? 4) + 0.2))
            demoCaption = "On-device analysis   ·   Align at release"
            full.comparison.analyzeOnDevice(full)
            for _ in 0..<120 where full.comparison.busy { try await Task.sleep(for: .milliseconds(100)) }
            try await Task.sleep(for: .seconds(4.2))
            full.showSummary()
            full.panel = .trends
            if ProcessInfo.processInfo.arguments.contains("-summaryDemo") {
                demoCaption = "OneMotion   ·   Drill summary"
                demoComplete = true
                return
            }
            demoCaption = "Ask OneMotion   ·   One full drill in this sample"
            full.coachQuestion = "What is my best drill this week?"
            full.showingCoach = true
            try await Task.sleep(for: .seconds(4.8))
            full.showingCoach = false
            demoCaption = "OneMotion   ·   On-device drill review"
            demoComplete = true
            return
        }
        guard let shot = training.workout.attempts.first else { return }
        demoCaption = "Inner display   ·   Example manual pin"
        training.locate(shot.id, at: .init(x: 0.72, y: 0.68))
        try await Task.sleep(for: .seconds(2.1))
        demoCaption = "Inner display   ·   Replay from before rim contact"
        training.review(shot)
        try await Task.sleep(for: .seconds((training.currentWindow?.duration ?? 4) + 0.35))
        demoCaption = "Inner display   ·   Jump to rim contact"
        training.jumpToContact()
        try await Task.sleep(for: .seconds(1.5))
        training.showSummary()
        demoCaption = "OneMotion   ·   Local sample with a manual pin"
        demoComplete = true
    }

    private func moveHinge(to end: Double, seconds: Double) async throws {
        let start = demoAngle
        let clock = ContinuousClock()
        let zero = clock.now
        while demoAngle < end {
            let elapsed = (clock.now - zero) / Duration.seconds(seconds)
            let t = min(1, elapsed)
            let progress = (1 - cos(.pi * t)) / 2
            let angle = t == 1 ? end : start + (end - start) * progress
            demoAngle = angle
            foldChanged(from: hinge, to: angle == 180 ? .open : .partial, automatic: true, degrees: angle)
            try await Task.sleep(for: .milliseconds(16))
        }
    }
}
#endif
