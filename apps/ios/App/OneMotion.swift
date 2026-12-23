import SwiftUI

@main
struct OneMotionApp: App {
    @State private var session = PracticeSession()

    init() {
        AccountSync.shared.registerBackgroundSync()
        try? PracticeFiles.clearAbandoned()
        try? WorkoutStore().cleanExports()
    }

    var body: some Scene {
        WindowGroup {
            appView.environment(\.locale, AppLanguage.shared.locale)
                .font(.body)
        }
    }

    @ViewBuilder private var appView: some View {
        #if DEBUG && targetEnvironment(simulator)
        if session.demoMode {
            DuoDemo(session: session)
        } else if ProcessInfo.processInfo.arguments.contains("-practiceDemo") {
            VStack(spacing: 15) {
                Text("OneMotion   /   Simulator demo   /   Local sample")
                    .font(.footnote.weight(.semibold)).foregroundStyle(.secondary)
                PracticeRoot(session: session)
                    .frame(width: session.previewWidth ?? 366, height: 758)
                    .clipShape(RoundedRectangle(cornerRadius: 36))
                    .overlay(RoundedRectangle(cornerRadius: 36).stroke(.white.opacity(0.15)))
                    .allowsHitTesting(false)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(.black)
            .preferredColorScheme(.dark)
            .tint(.orangeCourt)
        } else {
            content
        }
        #else
        content
        #endif
    }

    private var content: some View {
        PracticeRoot(session: session)
            .preferredColorScheme(.dark)
            .tint(.orangeCourt)
    }
}

struct PracticeRoot: View {
    @Bindable var session: PracticeSession
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.accessibilityReduceMotion) private var reduced
    @AppStorage("autoAnalyze") private var automatic = true

    private var motion: Animation {
        reduced ? .easeOut(duration: 0.15) : .spring(response: 0.42, dampingFraction: 0.95)
    }

    var body: some View {
        ZStack {
            Color.court.ignoresSafeArea()
            if let training = session.training {
                WorkoutScreen(session: training, practice: session, close: session.closeTraining)
                    .transition(reduced ? .opacity : .move(edge: .trailing).combined(with: .opacity))
            } else if let drill = session.drill {
                VStack(spacing: 10) {
                    header(drill)
                    if session.flow.stage == .review {
                        Review(session: session)
                            .transition(.opacity)
                    } else {
                        Monitor(session: session)
                            .transition(.opacity)
                    }
                }
                .padding(.horizontal, 14).padding(.top, 4)
                .transition(reduced ? .opacity : .move(edge: .trailing).combined(with: .opacity))
            } else {
                DrillPicker(session: session)
                    .transition(reduced ? .opacity : .scale(scale: 0.975).combined(with: .opacity))
            }
        }
        .buttonStyle(.plain)
        .animation(motion, value: session.flow.stage == .review)
        .animation(motion, value: session.flow.showingReport)
        .animation(motion, value: session.drill?.id)
        .animation(motion, value: session.training != nil)
        .onChange(of: scenePhase) { _, phase in
            if phase == .background { session.background(); AccountSync.shared.background() }
            if phase == .active { session.resume() }
        }
        .observeFold { old, new, degrees in
            #if DEBUG && targetEnvironment(simulator)
            if session.demoMode { return }
            #endif
            session.foldChanged(from: old, to: new, automatic: automatic, degrees: degrees)
        }
        .task(id: scenePhase) {
            if scenePhase == .active { await AccountSync.shared.run(session) }
        }
        .onChange(of: AppLanguage.shared.code) { AccountSync.shared.trigger() }
        .sheet(isPresented: $session.showSettings) { ConnectionSettings(session: session) }
        .sheet(isPresented: $session.showHistory) { WorkoutHistory(open: session.reopen) }
        .confirmationDialog("Discard this clip?", isPresented: $session.confirmDiscard, titleVisibility: .visible) {
            Button("Discard and retake", role: .destructive) { session.reset(leave: false) }
            Button("Choose another drill", role: .destructive) { session.reset(leave: true) }
            Button("Keep clip", role: .cancel) {}
        } message: {
            Text("This removes the temporary copy on your device. It won’t delete an existing server report.")
        }
        #if DEBUG && targetEnvironment(simulator)
        .task { await session.runSimulatorScenario() }
        #endif
    }

    private func header(_ drill: Drill) -> some View {
        let report = session.flow.showingReport
        return HStack(spacing: 12) {
            RoundControl(symbol: "chevron.left", title: report ? "Back to clip" : "Choose drill") {
                if report { session.dispatch(.hideReport) }
                else if session.shot != nil { session.confirmDiscard = true }
                else { session.reset(leave: true) }
            }
            .disabled(session.flow.busy).opacity(session.flow.busy ? 0.25 : 1)
            VStack(alignment: .leading, spacing: 3) {
                Text(appText(report ? "Shot analysis" : drill.title))
                    .font(.headline).lineLimit(1).minimumScaleFactor(0.75)
                Group {
                    if report { Text(appText(drill.title)) }
                    else { Text("\(drill.sets) sets × \(drill.reps) shots") }
                }
                    .font(.caption).foregroundStyle(.secondary).lineLimit(1)
            }
            Spacer(minLength: 0)
            if let shot = session.shot {
                ShareLink(item: shot.url) {
                    Image(systemName: "square.and.arrow.up")
                        .font(.headline)
                        .frame(width: 44, height: 44)
                        .background(.white.opacity(0.09), in: Circle())
                }
                .accessibilityLabel("Save or share original clip")
                RoundControl(symbol: "arrow.counterclockwise", title: "Retake shot") { session.confirmDiscard = true }
            } else {
                RoundControl(symbol: "gearshape", title: "Settings") { session.showSettings = true }
                    .disabled(session.flow.busy).opacity(session.flow.busy ? 0.25 : 1)
            }
        }
    }
}

extension View {
    @ViewBuilder
    func observeFold(_ action: @escaping (PracticeFlow.Hinge?, PracticeFlow.Hinge, Double) -> Void) -> some View {
        if #available(iOS 27.1, *) {
            onHingeChange { previous, current in
                guard let hinge = current.hinge else { return }
                func state(_ status: DeviceHinge.Status) -> PracticeFlow.Hinge {
                    if status == .closed { return .closed }
                    if status == .fullyOpen { return .open }
                    return .partial
                }
                action(previous.hinge.map { state($0.status) }, state(hinge.status), hinge.angle.degrees)
            }
        } else {
            self
        }
    }
}

private struct ConnectionSettings: View {
    let session: PracticeSession
    @Environment(\.dismiss) private var dismiss
    @State private var address: String
    @State private var web: String
    @State private var checking = false
    @State private var result: String?
    @State private var automatic = UserDefaults.standard.object(forKey: "autoAnalyze") as? Bool ?? true
    @State private var finishOnOpen = UserDefaults.standard.bool(forKey: "finishDrillOnOpen")

    init(session: PracticeSession) {
        self.session = session
        _address = State(initialValue: session.endpoint)
        _web = State(initialValue: session.webEndpoint)
    }

    var body: some View {
        NavigationStack {
            Form {
                Section { LanguagePicker() }
                AccountSettings()
                Section {
                    LabeledContent("Body tracking", value: DevicePose.bundled == nil ? "Apple Vision" : "YOLO · Core ML")
                    LabeledContent("Curry v3", value: appText(ReferenceFilm.local == nil ? "No local video" : "On device"))
                } header: {
                    Text("Offline review")
                } footer: {
                    Text("No startup downloads. If the local model cannot run, OneMotion tries Apple Vision. Hands need a clear close-up.")
                }
                Section {
                    TextField("http://192.168.1.10:8000", text: $address)
                        .accessibilityLabel("OneMotion server")
                        .onChange(of: address) { result = nil }
                    Button {
                        checking = true
                        let target = address
                        Task {
                            defer { checking = false }
                            do {
                                try await AnalysisService(server: Server(target)).check()
                                if target == address { result = "Ready to analyze" }
                            } catch {
                                if target == address { result = error.localizedDescription }
                            }
                        }
                    } label: {
                        HStack {
                            Text("Test connection")
                            Spacer()
                            if checking { ProgressView() }
                        }
                    }.disabled(checking || address.isEmpty)
                    if let result { Text(appText(result)).font(.footnote) }
                } header: {
                    Text("Optional analysis server")
                } footer: {
                    Text("Recording and form review work offline. For a scored comparison, enter a trusted local server on the same Wi-Fi or an HTTPS address. Sending a clip requires confirmation.")
                }
                Section {
                    Toggle("Analyze when unfolded", isOn: $automatic)
                    Toggle("Finish live drill on open", isOn: $finishOnOpen).disabled(!automatic)
                } footer: {
                    Text("Leave Finish live drill off to switch screens while recording. Stop on either screen, then unfold to review. Single shots are analyzed on this iPhone.")
                }
                Section {
                    TextField("Optional web address", text: $web)
                } header: {
                    Text("Athlete view")
                } footer: {
                    Text("Leave blank to use the same gateway. The development API on port 8000 opens the web app on port 3000.")
                }
            }
            .keyboardType(.URL).textInputAutocapitalization(.never).autocorrectionDisabled()
            .navigationTitle(appText("Settings"))
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Save") {
                        session.endpoint = address.trimmingCharacters(in: .whitespacesAndNewlines)
                        session.webEndpoint = web.trimmingCharacters(in: .whitespacesAndNewlines)
                        UserDefaults.standard.set(automatic, forKey: "autoAnalyze")
                        UserDefaults.standard.set(finishOnOpen, forKey: "finishDrillOnOpen")
                        dismiss()
                    }
                    .disabled((!address.isEmpty && (try? Server(address)) == nil) ||
                              (!web.isEmpty && (try? Server(web)) == nil))
                }
            }
        }
    }
}
