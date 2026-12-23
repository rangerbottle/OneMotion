import AVFoundation
import PhotosUI
import SwiftUI

struct WorkoutScreen: View {
    let session: TrainingSession
    let practice: PracticeSession
    let close: () -> Void
    @Environment(\.accessibilityReduceMotion) private var reduced
    @Environment(\.dynamicTypeSize) private var type
    @State private var item: PhotosPickerItem?
    @AppStorage("countdown") private var delay = 3
    @AppStorage("autoAnalyze") private var automatic = true
    @AppStorage("finishDrillOnOpen") private var finishOnOpen = false
    private var camera: Camera { session.camera }
    private var stage: TrainingSession.Stage { session.stage }
    private var idle: Bool { stage == .setup }
    private var recording: Bool { session.recording }
    private var sample: Bool { session.previewingSample }
    private var observation: CourtObservation? { session.observation }
    private var receipt: Bool { stage == .review && session.handoff.showsReceipt }

    private var mainContent: some View {
        VStack(spacing: 10) {
            header
            if receipt {
                DrillReceipt(session: session)
                    .transition(.opacity)
            } else if stage == .review {
                WorkoutReview(session: session, practice: practice)
                    .transition(reduced ? .opacity : .move(edge: .trailing).combined(with: .opacity))
            } else {
                monitor.outerMonitor(session: session)
                    .transition(.opacity)
            }
        }
        .padding(.horizontal, 14).padding(.top, 4)
        .animation(reduced ? .easeOut(duration: 0.16) : .spring(response: 0.41, dampingFraction: 0.94), value: stage == .review)
        .animation(reduced ? .easeOut(duration: 0.15) : .spring(response: 0.38, dampingFraction: 1), value: receipt)
        .sensoryFeedback(.success, trigger: receipt) { before, after in
            before && !after && stage == .review && !reduced
        }
    }

    private var editing: Binding<Bool> {
        Binding(get: { session.editing != nil }, set: { if !$0 { session.editing = nil } })
    }

    private func pick(_ old: PhotosPickerItem?, _ next: PhotosPickerItem?) {
        guard let next else { return }
        item = nil
        session.read(next)
    }

    private var monitored: some View {
        let withPicker = mainContent.onChange(of: item, pick)
        let monitored = withPicker.onChange(of: stage, initial: true, updateIdleTimer)
        return monitored.onDisappear { UIApplication.shared.isIdleTimerDisabled = false }
            .cameraEvents(camera, interrupted: session.interrupted, resume: resumeCamera)
    }

    private func updateIdleTimer(_ old: TrainingSession.Stage, _ new: TrainingSession.Stage) {
        UIApplication.shared.isIdleTimerDisabled = [.countdown, .recording, .reading].contains(new)
    }

    private func resumeCamera() {
        guard session.inForeground, idle else { return }
        session.prepare()
    }

    var body: some View {
        monitored.confirmationDialog("Correct attempt", isPresented: editing, presenting: session.editing) { attempt in
            Button("Make") { session.correct(attempt.id, to: .made) }
            Button("Miss") { session.correct(attempt.id, to: .missed) }
            Button("Remove attempt", role: .destructive) { session.correct(attempt.id, to: nil) }
            Button("Cancel", role: .cancel) {}
        } message: { attempt in Text("\(courtTime(attempt.seconds)) · \(appText(attempt.outcome.label))") }
    }

    private var header: some View {
        HStack(spacing: 12) {
            if session.showingFilm {
                RoundControl(symbol: "chevron.left", title: "Drill summary", action: session.showSummary)
            } else {
                RoundControl(symbol: stage == .review ? "checkmark" : "chevron.left", title: "Done", action: close)
                    .disabled(!session.canLeave).opacity(session.canLeave ? 1 : 0.32)
            }
            VStack(alignment: .leading, spacing: 2) {
                Text(appText(stage == .review && !receipt && !session.showingFilm ? "Workout Studio" : session.workout.title)).font(.headline).lineLimit(1).minimumScaleFactor(0.7)
                Text(receipt ? appText("Drill complete") : session.showingFilm ? appText("Shot review") : stage == .review ? session.workout.date.formatted(.dateTime.month(.abbreviated).day().locale(AppLanguage.shared.locale)) + " · " + appText(session.workout.title) + " · " + courtTime(session.workout.duration) : appText("Live workout"))
                    .font(.caption.weight(.medium)).foregroundStyle(.secondary)
            }
            Spacer(minLength: 0)
            if stage == .review, !session.showingFilm { LanguageSwitch() }
            if stage == .review, !receipt, !session.showingFilm, let url = session.fileURL {
                ShareLink(item: url) {
                    Image(systemName: "square.and.arrow.up").frame(width: 44, height: 44)
                        .background(Color.slate, in: Circle())
                }.accessibilityLabel("Share recording")
            } else if idle || recording || sample {
                if idle {
                    Menu {
                        Picker("Video quality", selection: Binding(get: { session.quality }, set: { session.quality = $0 })) {
                            ForEach(RecordingQuality.allCases, id: \.self) { quality in
                                Text("\(appText(quality.rawValue)) · ~\(quality.estimatedMB(hevc: true)) MB").tag(quality)
                            }
                        }
                        Text("HEVC estimates for 2 hours. H.264 uses more space.")
                    } label: {
                        Label(appText(session.quality.rawValue), systemImage: "video").font(.caption.bold())
                            .frame(minHeight: 44)
                    }.accessibilityIdentifier("videoQuality")
                }
                Button { session.showLines.toggle() } label: {
                    Image(systemName: "sportscourt")
                        .foregroundStyle(session.showLines ? Color.mintCourt : .secondary)
                        .frame(width: 44, height: 44).background(Color.slate, in: Circle())
                }.accessibilityLabel("Toggle court lines")
            }
        }
    }

    private var monitor: some View {
        GeometryReader { proxy in
            let horizontal = proxy.size.width > proxy.size.height * 1.12 && !type.isAccessibilitySize
            let layout = horizontal ? AnyLayout(HStackLayout(spacing: 12)) : AnyLayout(VStackLayout(spacing: 10))
            layout {
                viewfinder
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                VStack(spacing: 8) {
                    if idle && camera.status == .live && !session.pinning {
                        alignment
                    } else if session.handoff.hinge == .closed && recording {
                        Label(finishOnOpen && automatic ? "Unfold to finish and review" : "Stop, then unfold to review", systemImage: "stop.circle")
                            .font(.subheadline.weight(.medium)).foregroundStyle(.secondary)
                    } else if session.handoff.hinge != .closed && !idle {
                        WorkoutScore(totals: session.totals)
                    }
                    if stage == .reading && !sample {
                        ProgressView(value: min(1, session.time / max(0.01, session.workout.duration)))
                        Button("Cancel import", role: .cancel) { session.cancelImport() }.frame(height: 44)
                    } else if session.pinning {
                        HStack {
                            Text("Rim width").font(.footnote)
                            Slider(value: Binding(get: { session.pinWidth }, set: { session.pinWidth = $0 }), in: 0.035...0.32)
                            Button("Auto") { session.pin(nil) }.frame(minWidth: 44, minHeight: 44)
                        }
                    } else if !session.fitting {
                        controls
                    }
                }
                .frame(width: horizontal ? min(298, proxy.size.width * 0.42) : nil)
                .padding(.bottom, 6)
            }
        }
    }

    @ViewBuilder private var alignment: some View {
        if session.fitting {
            Text("Drag the lane. 1–2 on the baseline, 3–4 on the free throw line. Check the orange 3PT arc.")
                .font(.footnote).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            HStack {
                Button("Clear") { session.resetCourt() }.frame(minHeight:44)
                Spacer()
                Button("Reset") { session.fitCourt() }.frame(minHeight:44)
                Button("Use lines") { session.saveCourt() }
                    .buttonStyle(.borderedProminent).tint(Color.mintCourt).foregroundStyle(.black)
                    .disabled(!session.acceptsDraft)
                    .frame(minHeight:44)
            }
        } else {
            Button {
                if session.canFit { session.fitCourt() } else { session.pinning = true }
            } label: {
                HStack {
                    Image(systemName: session.canFit ? "sportscourt" : "scope")
                    VStack(alignment: .leading, spacing: 2) {
                        Text(!session.canFit ? "1  ·  Find or tap the rim" : session.captureMap != nil ?
                             "2PT / 3PT set  ·  Adjust" : session.proposedMap == nil ?
                             "2  ·  Fit the court template" : "2  ·  Check detected lines").font(.subheadline.bold())
                        Text(session.canFit ? "Fixed camera · Keep both feet in view" : "Set your phone on a tripod")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                    Spacer()
                    Image(systemName: "chevron.right").font(.caption.bold())
                }.padding(.horizontal,12).frame(minHeight:54)
                    .background(Color.slate,in:RoundedRectangle(cornerRadius:16))
            }.foregroundStyle(Color.mintCourt).accessibilityIdentifier("setupCourt")
        }
    }

    private var viewfinder: some View {
        ZStack {
            Color.black
            if sample, let image = session.sampleImage {
                Image(decorative: image, scale: 1).resizable().scaledToFit()
            } else if let device = camera.device, camera.status == .live {
                CameraPreview(camera: camera, device: device).id(device.uniqueID)
            } else if idle {
                if camera.status == .starting { ProgressView() }
                else {
                    VStack(spacing: 12) {
                        Image(systemName: "video.slash").font(.largeTitle).foregroundStyle(Color.orangeCourt)
                        Text("Camera unavailable").font(.headline)
                        Text("Choose a workout from Photos to track shots on this device.")
                            .font(.subheadline).foregroundStyle(.secondary)
                        if camera.status == .denied {
                            Link("Open Settings", destination: URL(string: UIApplication.openSettingsURLString)!)
                                .foregroundStyle(Color.orangeCourt).frame(minHeight: 44)
                        }
                    }.padding(18).multilineTextAlignment(.center)
                }
            }
            if let frame = observation, (camera.status == .live && camera.device != nil) || sample {
                CourtOverlay(aspect: frame.aspect, rim: frame.rim,
                             lines: session.showLines ? frame.lines : [], ball: frame.ball, path: frame.path,
                             tint: .orangeCourt, onPick: session.pinning ? { session.pin($0) } : nil)
                if session.fitting {
                    CourtGuide(points: Binding(get: { session.draftCorners }, set: { session.draftCorners = $0 }),
                               aspect: frame.aspect)
                } else if session.showLines, let map = session.captureMap ?? (idle ? session.proposedMap : nil),
                          map.matches(frame.rim, aspect: frame.aspect) {
                    CourtGuide(points: .constant(map.corners), aspect: frame.aspect, editable: false)
                }
                if session.pinning {
                    GeometryReader { proxy in
                        let videoWidth = min(proxy.size.width, proxy.size.height * frame.aspect)
                        let width = videoWidth * session.pinWidth
                        Ellipse().stroke(Color.mintCourt, lineWidth: 2)
                            .frame(width: width, height: width * 0.28)
                            .position(x: proxy.size.width / 2, y: proxy.size.height / 2)
                    }.allowsHitTesting(false)
                }
            }
            VStack(spacing: 0) {
                HStack {
                    if sample || recording {
                        Label(appText(sample ? "SAMPLE" : "REC") + "  " + courtTime(session.time), systemImage: "record.circle.fill")
                            .foregroundStyle(.white, .red).monospacedDigit().courtBadge()
                    } else if idle {
                        Menu {
                            Picker("Countdown", selection: $delay) {
                                ForEach([0, 3, 5, 10], id: \.self) { Text($0 == 0 ? "Off" : "\($0)s").tag($0) }
                            }
                        } label: { Label("\(delay)s", systemImage: "timer").courtBadge().frame(minHeight: 44) }
                    }
                    Spacer()
                    if camera.status == .live || sample {
                        Button {
                            if let width = observation?.rim?.width { session.pinWidth = width }
                            session.pinning.toggle()
                        } label: {
                            Label(observation?.pinned == true ? "Pinned" : observation?.rim == nil ? "Set rim" : "Rim found",
                                  systemImage: "scope").courtBadge().foregroundStyle(observation?.rim == nil ? .white : Color.mintCourt)
                                .frame(minHeight: 44)
                        }.allowsHitTesting(idle).accessibilityRespondsToUserInteraction(idle)
                    }
                }
                Spacer()
                if let error = session.error { Text(appText(error)).courtBadge() }
                else if session.pinning { Text("Tap the center of the rim").courtBadge() }
                else if recording || sample {
                    if session.time >= WorkoutMovie.durationLimit - 300 {
                        Text(appText("Ends in") + " " + courtTime(WorkoutMovie.durationLimit - session.time)).courtBadge()
                    }
                    if let last = session.workout.attempts.last {
                        Button { session.editing = last } label: {
                            Label("\(appText(last.outcome.label))  ·  \(courtTime(last.seconds))", systemImage: last.outcome.symbol)
                                .courtBadge().foregroundStyle(last.outcome.color)
                        }
                    } else if observation?.rim == nil { Text("Finding rim · Use + to log a shot").courtBadge() }
                    else if automatic && finishOnOpen && session.handoff.hinge == .partial { Text("Unfold to finish").courtBadge() }
                } else if idle, camera.status == .live {
                    Text(appText(session.storageWarning ?? "Keep the rim in view · 2 hr max")).courtBadge()
                }
            }.padding(10).opacity(session.fitting ? 0 : 1).allowsHitTesting(!session.fitting)
            if stage == .countdown {
                Text("\(session.remaining)").font(.system(size: 112, weight: .bold)).shadow(radius: 10)
            } else if stage == .finishing || stage == .requesting || (stage == .reading && !sample) {
                ProgressView(stage == .reading ? "Tracking shots…" : stage == .requesting ? "Preparing…" : "Saving workout…")
                    .padding(20).background(.black.opacity(0.8), in: RoundedRectangle(cornerRadius: 16))
            }
        }
        .clipShape(RoundedRectangle(cornerRadius: 23))
    }

    private var controls: some View {
        HStack {
            if recording || sample {
                ManualShotMenu(session: session)
            } else {
                PhotosPicker(selection: $item, matching: .videos, preferredItemEncoding: .current, photoLibrary: .shared()) {
                    Image(systemName: "photo.on.rectangle").font(.title3)
                        .frame(width: 48, height: 48).background(Color.slate, in: Circle())
                }.accessibilityLabel("Track an existing workout").disabled(!idle)
            }
            Spacer()
            Button { session.shutter(delay: delay) } label: {
                let stop = recording || stage == .countdown || sample
                ZStack {
                    Circle().stroke(.white, lineWidth: 3.5).frame(width: 68, height: 68)
                    RoundedRectangle(cornerRadius: stop ? 6 : 29)
                        .fill(.red).frame(width: stop ? 28 : 56, height: stop ? 28 : 56)
                }.frame(width: 78, height: 78)
            }
            .disabled(!(recording || stage == .countdown || (idle && camera.status == .live)))
            .opacity(camera.status == .live || sample ? 1 : 0.3)
            .accessibilityLabel(recording ? "Finish drill" : stage == .countdown ? "Cancel countdown" : "Record workout")
            .accessibilityIdentifier("workoutShutter")
            Spacer()
            if recording || sample {
                RoundControl(symbol: "pencil", title: "Edit last shot") { session.editing = session.workout.attempts.last }
                    .disabled(session.workout.attempts.isEmpty)
                    .opacity(session.workout.attempts.isEmpty ? 0.35 : 1)
            } else {
                RoundControl(symbol: "arrow.triangle.2.circlepath.camera", title: "Flip camera") { session.prepare(flip: true) }
                    .disabled(!idle || camera.status != .live)
                    .opacity(idle && camera.status == .live ? 1 : 0.3)
            }
        }.padding(.horizontal, 20)
    }
}

private extension View {
    func courtBadge() -> some View {
        self.font(.caption.weight(.semibold)).padding(.horizontal, 12).padding(.vertical, 9)
            .background(.black.opacity(0.75), in: Capsule())
    }
}

struct ManualShotMenu: View {
    let session: TrainingSession
    var body: some View {
        Menu {
            Button("Make", systemImage: Outcome.made.symbol) { session.add(.made) }
            Button("Miss", systemImage: Outcome.missed.symbol) { session.add(.missed) }
        } label: {
            Image(systemName: "plus").font(.title3.bold())
                .frame(width: 48, height: 48).background(Color.slate, in: Circle())
        }.accessibilityLabel("Add missed detection")
    }
}
