import AVFoundation
import PhotosUI
import SwiftUI

struct Monitor: View {
    let session: PracticeSession
    @State private var selection: PhotosPickerItem?
    @AppStorage("countdown") private var delay = 3
    @Environment(\.openURL) private var openURL
    @Environment(\.accessibilityReduceMotion) private var reducedMotion
    private var camera: Camera { session.camera }
    private var stage: PracticeFlow.Stage { session.flow.stage }
    private var recording: Bool { stage == .recording }
    private var idle: Bool { stage == .monitor }
    @AppStorage("autoAnalyze") private var automatic = true
    private var sample: Bool {
        #if DEBUG && targetEnvironment(simulator)
        session.sampleMonitor
        #else
        false
        #endif
    }
    private var ready: Bool { camera.status == .live || sample }

    var body: some View {
        GeometryReader { proxy in
            let horizontal = proxy.size.width > proxy.size.height * 1.25
            let layout = horizontal ? AnyLayout(HStackLayout(spacing: 12)) : AnyLayout(VStackLayout(spacing: 12))
            let controls = horizontal ? AnyLayout(VStackLayout()) : AnyLayout(HStackLayout())
            layout {
                viewfinder
                controls {
                    PhotosPicker(selection: $selection, matching: .videos, preferredItemEncoding: .current) {
                        Image(systemName: "photo.on.rectangle").font(.title2)
                            .frame(width: 52, height: 52).background(Color.slate, in: Circle())
                    }
                    .accessibilityLabel("Choose a shot from Photos")
                    .disabled(!idle).opacity(idle ? 1 : 0.3)
                    Spacer()
                    shutter
                    Spacer()
                    RoundControl(symbol: "arrow.triangle.2.circlepath.camera", title: "Switch camera") {
                        camera.resume(flip: true)
                    }
                    .frame(width: 52, height: 52)
                    .disabled(!idle || camera.status != .live)
                    .opacity(idle && camera.status == .live ? 1 : 0.3)
                }
                .padding(horizontal ? .vertical : .horizontal, 22)
                .padding(horizontal ? .trailing : .bottom, 8)
            }
        }
        .onChange(of: selection) { _, item in
            guard let item else { return }
            selection = nil
            Task { await session.pick(item) }
        }
        .cameraEvents(camera) {
            if stage == .countdown { session.cancelCountdown() }
            if recording { session.dispatch(.stop) }
        } resume: {
            if idle && session.active { camera.resume() }
        }
        .onChange(of: stage, initial: true) { _, value in
            UIApplication.shared.isIdleTimerDisabled = value == .countdown || value == .recording
        }
        .onDisappear { UIApplication.shared.isIdleTimerDisabled = false }
    }

    private var viewfinder: some View {
        ZStack {
            Color.black
            if ready {
                if sample {
                    Film(player: session.playback.player, frame: nil)
                } else if let device = camera.device {
                    CameraPreview(camera: camera, device: device).id(device.uniqueID)
                }
                FrameGuide().stroke(.white.opacity(0.65), style: StrokeStyle(lineWidth: 2, lineCap: .round))
                    .padding(.horizontal, 23).padding(.vertical, 48)
                    .allowsHitTesting(false)
            } else {
                unavailable
            }
            VStack(spacing: 0) {
                HStack {
                    if recording {
                        recordingClock
                    } else {
                        Label(sample ? "SAMPLE" : ready ? "LIVE" : "CAMERA", systemImage: "viewfinder")
                            .foregroundStyle(ready ? Color.mintCourt : .white)
                            .font(.caption.bold()).tracking(AppLanguage.shared.chinese ? 0 : 1)
                            .padding(.horizontal, 10).frame(height: 32)
                            .background(.black.opacity(0.72), in: Capsule())
                    }
                    Spacer()
                    if idle {
                        Menu {
                            Picker("Countdown", selection: $delay) {
                                Text("Off").tag(0)
                                Text("3 seconds").tag(3)
                                Text("5 seconds").tag(5)
                                Text("10 seconds").tag(10)
                            }
                        } label: {
                            Label(delay == 0 ? "Off" : "\(delay)s", systemImage: "timer")
                                .font(.subheadline.bold())
                                .padding(.horizontal, 12).frame(minHeight: 44)
                                .background(.black.opacity(0.72), in: Capsule())
                        }.accessibilityLabel("Countdown, \(delay) seconds")
                    }
                }
                Spacer()
                if let message = session.message {
                    Text(appText(message)).font(.subheadline).multilineTextAlignment(.center)
                        .padding(10).background(.black.opacity(0.85), in: RoundedRectangle(cornerRadius: 14))
                } else if ready {
                    Text(recording ? (automatic ? "Unfold to stop and analyze" : "Tap stop after your follow-through") :
                            "Side view · Full body · One shot")
                        .font(.footnote.weight(.medium))
                        .padding(.horizontal, 14).padding(.vertical, 8).background(.black.opacity(0.7), in: Capsule())
                }
            }.padding(12)
            if stage == .countdown {
                Text("\(session.countdown)")
                    .font(.system(size: 120, weight: .bold))
                    .contentTransition(reducedMotion ? .identity : .numericText(countsDown: true))
                    .shadow(radius: 10)
                    .animation(reducedMotion ? nil : .smooth(duration: 0.23), value: session.countdown)
            }
            if stage == .finishing || stage == .importing {
                ProgressView(stage == .importing ? "Loading clip…" : "Saving shot…")
                    .padding(24).background(.black.opacity(0.88), in: RoundedRectangle(cornerRadius: 20))
            }
        }
        .clipShape(RoundedRectangle(cornerRadius: 24))
    }

    @ViewBuilder private var unavailable: some View {
        if camera.status == .starting {
            ProgressView()
        } else {
            ScrollView {
                VStack(spacing: 15) {
                    Image(systemName: "video.slash").font(.largeTitle).foregroundStyle(Color.orangeCourt)
                    Text(camera.status == .denied ? "Camera access is off" :
                         camera.status == .interrupted ? "Camera paused" : "Camera unavailable")
                        .font(.headline)
                    Text("Choose one shot from Photos.\nMOV or MP4 · Up to 12s and 50 MB")
                        .font(.subheadline).foregroundStyle(.secondary)
                    if camera.status == .denied {
                        Button("Open Settings") { openURL(URL(string: UIApplication.openSettingsURLString)!) }
                            .foregroundStyle(Color.orangeCourt).frame(minHeight: 44)
                    } else {
                        #if !targetEnvironment(simulator)
                        Button("Try camera again") { camera.resume() }
                            .foregroundStyle(Color.orangeCourt).frame(minHeight: 44)
                        #endif
                    }
                }.frame(maxWidth: .infinity).padding(.vertical, 12)
            }
            .scrollBounceBehavior(.basedOnSize)
            .defaultScrollAnchor(.center)
            .multilineTextAlignment(.center)
            .padding(.vertical, 42)
        }
    }

    private var recordingClock: some View {
        TimelineView(.periodic(from: session.startedAt, by: 0.1)) { context in
            let elapsed = max(0, context.date.timeIntervalSince(session.startedAt))
            let total = Double(ClipLimits.seconds)
            HStack(spacing: 7) {
                Circle().fill(.red).frame(width: 9, height: 9)
                Text("REC")
                Text(String(format: "%04.1f / 12s", min(elapsed, total))).monospacedDigit()
            }
            .font(.caption.bold())
            .padding(.horizontal, 12).frame(height: 34)
            .background(.black.opacity(0.74), in: Capsule())
        }
    }

    private var shutter: some View {
        Button { session.shutter(delay: delay) } label: {
            ZStack {
                Circle().stroke(.white, lineWidth: 4).frame(width: 74, height: 74)
                if recording {
                    TimelineView(.periodic(from: session.startedAt, by: 0.05)) { context in
                        let progress = min(1, max(0, context.date.timeIntervalSince(session.startedAt) / 12))
                        Circle().trim(from: 0, to: progress).stroke(Color.orangeCourt, style: .init(lineWidth: 4, lineCap: .round))
                            .frame(width: 74, height: 74).rotationEffect(.degrees(-90))
                    }
                }
                let stop = recording || stage == .countdown
                RoundedRectangle(cornerRadius: stop ? 7 : 32)
                    .fill(.red).frame(width: stop ? 30 : 62, height: stop ? 30 : 62)
                    .animation(reducedMotion ? nil : .smooth(duration: 0.22), value: stop)
            }
            .frame(width: 84, height: 84)
        }
        .disabled(!ready || stage == .finishing || stage == .importing)
        .opacity(ready ? 1 : 0.25)
        .accessibilityLabel(recording ? "Stop recording" : stage == .countdown ? "Cancel countdown" : "Record shot")
        .accessibilityIdentifier("shutter")
    }
}

private struct FrameGuide: Shape {
    func path(in rect: CGRect) -> Path {
        var path = Path()
        for x in [rect.minX, rect.maxX] {
            for y in [rect.minY, rect.maxY] {
                path.move(to: CGPoint(x: x, y: y + (y == rect.minY ? 22 : -22)))
                path.addLine(to: CGPoint(x: x, y: y))
                path.addLine(to: CGPoint(x: x + (x == rect.minX ? 22 : -22), y: y))
            }
        }
        return path
    }
}
