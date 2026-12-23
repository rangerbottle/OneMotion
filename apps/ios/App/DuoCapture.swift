import SwiftUI

extension View {
    @ViewBuilder
    func outerMonitor(session: TrainingSession) -> some View {
        if #available(iOS 27.1, *) {
            modifier(OuterMonitor(session: session))
        } else { self }
    }
}

/// This supplementary view faces the shooter while the inner display is in use.
/// The closed phone uses the regular camera UI with the live video preview.
@available(iOS 27.1, *)
private struct OuterMonitor: ViewModifier {
    let session: TrainingSession
    @State private var available = false
    @AppStorage("outerMonitor") private var enabled = true

    func body(content: Content) -> some View {
        content.sceneAccessory {
            CameraCaptureAccessory(isEnabled: $enabled) {
                ShooterDisplay(session: session)
            }
            .onAvailabilityChange { available = $0 }
        }
        .overlay(alignment: .topTrailing) {
            if available && session.handoff.hinge != .closed {
                Button { enabled.toggle() } label: {
                    Image(systemName: enabled ? "rectangle.on.rectangle.fill" : "rectangle.on.rectangle")
                        .foregroundStyle(enabled ? Color.mintCourt : .white)
                        .frame(width: 44, height: 44).background(.black.opacity(0.7), in: Circle())
                }.accessibilityLabel(enabled ? "Hide outer monitor" : "Show outer monitor")
                    .padding(.top, 60).padding(.trailing, 10)
            }
        }
    }
}

struct ShooterDisplay: View {
    let session: TrainingSession

    var body: some View {
        VStack(spacing: 18) {
            Text(appText(session.workout.title)).font(.headline).foregroundStyle(.secondary)
            if session.stage == .countdown {
                Text("\(session.remaining)").font(.system(size: 132, weight: .bold))
            } else if session.stage == .finishing {
                ProgressView("Saving workout…")
            } else {
                Label(session.recording ? appText("REC") + "  " + courtTime(session.time) : appText("Camera ready"),
                      systemImage: session.recording ? "record.circle.fill" : "viewfinder")
                    .foregroundStyle(.white, session.recording ? .red : Color.mintCourt)
                    .font(.title2.bold().monospacedDigit())
                if session.recording {
                    Text("\(session.totals.makes) / \(session.totals.count)")
                        .font(.system(size: 88, weight: .bold))
                        .lineLimit(1).minimumScaleFactor(0.35).monospacedDigit()
                    Text("Made / Attempts").foregroundStyle(.secondary)
                }
                Label(session.observation?.rim == nil ? "Check rim" : "Rim in view", systemImage: "scope")
                    .font(.title3.bold())
                    .foregroundStyle(session.observation?.rim == nil ? Color.orangeCourt : .mintCourt)
                if session.recording {
                    if session.time >= WorkoutMovie.durationLimit - 300 {
                        Text(appText("Ends in") + " " + courtTime(WorkoutMovie.durationLimit - session.time))
                            .font(.headline.monospacedDigit()).foregroundStyle(Color.orangeCourt)
                    }
                    Button("Finish drill", systemImage: "stop.circle.fill") { session.stop() }
                        .buttonStyle(.borderedProminent).tint(.red).controlSize(.large)
                }
            }
        }.padding(20).frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(.black).preferredColorScheme(.dark)
    }
}

struct DrillReceipt: View {
    let session: TrainingSession
    @Environment(\.accessibilityReduceMotion) private var reduced
    @AppStorage("autoAnalyze") private var automatic = true
    @State private var finishing = false
    private var landing: Bool { session.handoff.landing }
    private var waiting: Bool { automatic && session.handoff.hinge != .open }

    var body: some View {
        GeometryReader { proxy in
            ScrollView {
                VStack(spacing: 12) {
                    Spacer(minLength: 0)
                    Text("Drill complete").font(.largeTitle.bold()).tracking(AppLanguage.shared.chinese ? 0 : -1)
                    HStack(spacing: 12) {
                        Text(courtTime(session.workout.duration)).font(.subheadline.monospacedDigit())
                        SaveStatus(session: session)
                    }
                    if reduced {
                        Image(systemName: "checkmark.circle.fill")
                            .font(.system(size: 62)).foregroundStyle(Color.mintCourt).padding()
                    } else {
                        UnfoldFlight(progress: finishing && landing ? 1 : session.handoff.progress)
                            .frame(height: max(136, min(300, proxy.size.height - 242)))
                    }
                    Spacer(minLength: 0)
                    Label(waiting || landing ? "Unfold to review" : "Ready to review",
                          systemImage: "arrow.left.and.right")
                        .font(.title2.bold())
                    Text("\(session.totals.makes) made  ·  \(session.totals.count) \(appText(session.totals.count == 1 ? "attempt" : "attempts"))  ·  \(session.totals.longest) best streak")
                        .monospacedDigit()
                        .font(.subheadline).foregroundStyle(.secondary)
                    Button("Review here") { session.showSummary() }
                        .foregroundStyle(Color.mintCourt).frame(minHeight: 44)
                }
                .frame(maxWidth: .infinity, minHeight: proxy.size.height)
                .multilineTextAlignment(.center)
            }.scrollBounceBehavior(.basedOnSize)
        }
        .accessibilityIdentifier("drillReceipt")
        .task(id: landing) {
            guard landing else { finishing = false; return }
            if !reduced {
                let duration = max(0.09, (1 - session.handoff.progress) * 0.68)
                withAnimation(.linear(duration: duration)) { finishing = true }
                do { try await Task.sleep(for: .seconds(duration + 0.22)) }
                catch { return }
            }
            guard !Task.isCancelled, session.handoff.landing else { return }
            session.showSummary()
        }
    }
}

struct SaveStatus: View {
    let session: TrainingSession
    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            switch session.saveState {
            case .saving: ProgressView("Saving to Photos…")
            case .saved: Label("Saved to Photos", systemImage: "checkmark.circle.fill").foregroundStyle(Color.mintCourt)
            case .pending: Label("Kept on this phone", systemImage: "iphone")
            case .imported: Label("From Photos", systemImage: "photo.on.rectangle")
            case .none: Text("Saved shot log")
            }
            if let notice = session.recordingNotice {
                Label(appText(notice), systemImage: "exclamationmark.triangle").foregroundStyle(Color.orangeCourt)
            }
            if let error = session.error { Text(appText(error)).foregroundStyle(.secondary) }
            if session.saveState == .pending {
                HStack {
                    Button("Save to Photos") { Task { await session.saveToPhotos() } }
                    Spacer()
                    Link("Settings", destination: URL(string: UIApplication.openSettingsURLString)!)
                }.foregroundStyle(Color.orangeCourt).frame(minHeight: 44)
            }
        }.font(.footnote.weight(.medium))
    }
}
