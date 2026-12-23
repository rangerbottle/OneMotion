import SwiftUI

struct AttemptReview: View {
    let session: TrainingSession
    let practice: PracticeSession
    let queue: [Attempt]
    @State private var showCourt = false
    private var playback: Playback { session.playback }
    private var comparison: ShotComparison { session.comparison }
    private var window: ShotWindow? { session.currentWindow }
    private var start: Double { comparison.current?.origin ?? window?.start ?? 0 }
    private var end: Double { window?.end ?? playback.duration }
    private var shot: Attempt? { session.workout.attempts.first { $0.id == session.focusedShot } }
    private var localTime: Double { max(0, playback.position - start) }
    private var index: Int? { session.workout.attempts.firstIndex { $0.id == session.focusedShot } }

    var body: some View {
        ReviewColumns {
            VStack(spacing: 8) {
                HStack(spacing: 6) {
                    player
                    if let film = comparison.current?.film {
                        ReferencePlayer(film: film, playback: comparison.reference)
                    }
                }.frame(height: comparison.current == nil ? 365 : 290)
                timeline
                HStack(spacing: 8) {
                    Button {
                        if playback.position >= end - 0.06 { playback.seek(to: start) }
                        playback.toggle()
                    } label: {
                        Image(systemName: playback.playing ? "pause.fill" : "play.fill").frame(width: 44, height: 44)
                    }.accessibilityLabel(playback.playing ? "Pause" : "Play")
                    Text(String(format: "%.1f / %.1fs", localTime, end - start)).font(.footnote.monospacedDigit())
                    Spacer()
                    if let track = comparison.current?.player {
                        ForEach([false, true], id: \.self) { forward in
                            Button {
                                let ms = track.step(from: localTime * 1000, forward: forward)
                                playback.seek(to: min(end, start + Double(ms)/1000))
                            } label: {
                                Image(systemName: forward ? "forward.frame" : "backward.frame")
                                    .frame(width: 44, height: 44)
                            }.accessibilityLabel(forward ? "Next frame" : "Previous frame")
                        }
                    }
                    Button("\(playback.rate.formatted())×") { playback.slowDown() }.frame(minWidth: 44, minHeight: 44)
                }
                if comparison.current?.film != nil, comparison.current?.report != nil {
                    Text("Tap a phase to align both clips. Curry’s playback speed is unverified.")
                        .font(.footnote).foregroundStyle(.secondary)
                }
            }
        } detail: {
            if let shot, let index {
                VStack(alignment: .leading, spacing: 14) {
                    HStack {
                        Label("Shot \(index+1) · \(appText(shot.outcome.label))", systemImage: shot.outcome.symbol)
                            .font(.title3.bold()).foregroundStyle(shot.outcome.color)
                        Spacer()
                        Button { session.editing = shot } label: {
                            Image(systemName: "pencil").frame(width: 44, height: 44)
                        }.accessibilityLabel("Correct result")
                    }
                    if queue.count > 1, let position = queue.firstIndex(where: { $0.id == shot.id }) {
                        HStack {
                            Button("Previous") { session.review(queue[position-1]) }.disabled(position == 0)
                            Spacer()
                            Button("Next") { session.review(queue[position+1]) }
                                .disabled(position+1 >= queue.count)
                        }.font(.subheadline.bold()).frame(minHeight: 44)
                    }
                    if comparison.current != nil {
                        ComparePanel(session: session, practice: practice)
                    }
                    Button(action: session.jumpToContact) {
                        HStack {
                            Label(shot.path.isEmpty ? "Logged time" : "Rim contact", systemImage: "scope")
                            Spacer()
                            Text(String(format: "%.2fs", shot.seconds - start)).monospacedDigit()
                            Image(systemName: "forward.end.fill").font(.caption)
                        }
                        .font(.subheadline.bold()).padding(.horizontal, 15).frame(minHeight: 48)
                        .background(Color.slate, in: RoundedRectangle(cornerRadius: 14))
                    }
                    Picker("Shot range",selection: Binding(
                        get: { shot.rangeOverride ?? -1 },
                        set: { session.range(shot.id, $0 < 0 ? nil : $0) })) {
                        Text("Auto").tag(-1)
                        Text("2PT").tag(2)
                        Text("3PT").tag(3)
                        Text("Unplaced").tag(0)
                    }.pickerStyle(.segmented)
                    Text(appText(shot.range(on: session.workout.calibration).map { "\($0)PT" } ??
                         (shot.stance == nil ? "No stable stance · Check the feet before takeoff." :
                          "Line, boundary or camera uncertain · Check both feet.")))
                        .font(.caption).foregroundStyle(.secondary)
                    Button("Shot location", systemImage: "mappin.and.ellipse") { session.locating = shot }
                        .foregroundStyle(Color.mintCourt).frame(minHeight: 44)
                    if comparison.current == nil {
                        Divider()
                        ComparePanel(session: session, practice: practice)
                    }
                }
            } else {
                VStack(alignment: .leading, spacing: 12) {
                    Text("Full recording").font(.title2.bold())
                    Text("Pause at the hoop and tap + to add an attempt.").foregroundStyle(.secondary)
                    HStack { WorkoutScore(totals: session.totals); ManualShotMenu(session: session) }
                }
            }
        }
    }

    private var timeline: some View {
        Slider(value: Binding(get: { max(start, min(end, playback.position)) },
                              set: { playback.seek(to: $0) }), in: start...max(start + 0.01, end))
            .accessibilityLabel("Clip timeline")
            .overlay(alignment: .topLeading) {
                if let shot, end > start {
                    GeometryReader { proxy in
                        if let ms = comparison.current?.coach?.release {
                            let mark = min(1, max(0, Double(ms) / 1000 / (end-start)))
                            Capsule().fill(Color.mintCourt).frame(width: 3, height: 10)
                                .offset(x: 13 + max(0, proxy.size.width - 28) * mark, y: -4)
                        }
                        let fraction = min(1, max(0, (shot.seconds - start) / (end - start)))
                        Capsule().fill(shot.outcome.color).frame(width: 3, height: 8)
                            .offset(x: 13 + max(0, proxy.size.width - 28) * fraction, y: -2)
                    }.allowsHitTesting(false)
                }
            }
    }

    private func title(_ text: String) -> some View {
        Text(appText(text)).font(.caption.bold()).padding(9).background(.black.opacity(0.72), in: Capsule()).padding(10)
    }

    /// Keep a fixed crop through playback. The player and both overlays share
    /// the same coordinate space, and a tap restores the complete court.
    private var releaseCrop: (aspect: CGFloat, box: CGRect)? {
        guard let entry = comparison.current, let track = entry.player,
              let w = track.width, let h = track.height, w > h, h > 0,
              let ms = entry.coach?.release, let frame = track.frame(at: Double(ms)) else { return nil }
        let points = frame.visible.values.filter {
            $0.confidence >= 0.60 && (0...1).contains($0.x) && (0...1).contains($0.y)
        }
        guard points.count >= 6, points.contains(where: { $0.name.hasSuffix("_ankle") }),
              points.contains(where: { $0.name.hasSuffix("_wrist") }),
              let left = points.map(\.x).min(), let right = points.map(\.x).max(),
              let top = points.map(\.y).min(), let bottom = points.map(\.y).max(),
              bottom-top >= 0.14, right > left else { return nil }
        return (CGFloat(w)/CGFloat(h), CGRect(x: left, y: top, width: right-left, height: bottom-top))
    }

    private func framing(_ size: CGSize, _ crop: (aspect: CGFloat, box: CGRect)?) -> CGRect {
        guard let crop, !showCourt else { return CGRect(origin: .zero, size: size) }
        let box = crop.box
        let height = min(size.height / (box.height * 1.32), size.width / (box.width * crop.aspect * 1.55))
        let width = height * crop.aspect
        func offset(_ center: CGFloat, _ span: CGFloat, _ bound: CGFloat) -> CGFloat {
            span < bound ? (bound-span)/2 : max(bound-span, min(0, bound/2 - center*span))
        }
        return CGRect(x: offset(box.midX, width, size.width), y: offset(box.midY, height, size.height),
                      width: width, height: height)
    }

    private var player: some View {
        let time = playback.position
        let event = shot ?? session.workout.attempts.first { time >= ($0.path.first?.seconds ?? .infinity) && time < $0.seconds + 0.9 }
        let pose = comparison.current?.player?.frame(at: localTime * 1000)
        let crop = releaseCrop
        return ZStack(alignment: .topLeading) {
            Color.black
            GeometryReader { proxy in
                let rect = framing(proxy.size, crop)
                ZStack {
                    Film(player: playback.player, frame: pose)
                    if let event, let aspect = event.aspect,
                       let first = event.path.first, let last = event.path.last, time >= first.seconds, time <= last.seconds + 0.55 {
                        let visible = event.path.filter { $0.seconds <= time + 0.015 }
                        CourtOverlay(aspect: aspect, rim: event.basket, lines: [],
                                     ball: visible.last.flatMap { time - $0.seconds < 0.08 ? $0.center : nil },
                                     path: visible, tint: event.outcome.color)
                    }
                }.frame(width: rect.width, height: rect.height).position(x: rect.midX, y: rect.midY)
            }
            title("You")
        }.overlay(alignment: .bottomTrailing) {
            if crop != nil {
                Button { showCourt.toggle() } label: {
                    Image(systemName: showCourt ? "plus.magnifyingglass" : "minus.magnifyingglass")
                        .frame(width: 44, height: 44).background(.black.opacity(0.75), in: Circle())
                }.padding(8).accessibilityLabel(showCourt ? "Focus on shooter" : "Show entire court")
            }
        }.clipShape(RoundedRectangle(cornerRadius: 18))
    }
}
