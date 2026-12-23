import SwiftUI
import VisionKit
import AVFoundation

struct AccountSettings: View {
    @Bindable private var account = AccountSync.shared
    @State private var input = ""
    @State private var scan = false
    @State private var include = true
    @State private var disconnect = false
    @State private var failed = false

    var body: some View {
        Section {
            if let link = account.link {
                Label {
                    Text(verbatim: link.name).font(.headline)
                    Text(verbatim: link.url.host ?? "").font(.caption).foregroundStyle(.secondary)
                } icon: {
                    Image(systemName: "desktopcomputer").foregroundStyle(Color.orangeCourt)
                }
                if let progress = account.progress {
                    ProgressView(value: progress) { Text("Syncing replay") }
                }
                HStack {
                    Text(appText(account.message))
                    Spacer()
                    if account.working { ProgressView() }
                    else if let time = account.lastUpdate { Text(time, style: .time).foregroundStyle(.secondary) }
                }.font(.footnote)
                if let issue = account.conflict {
                    Text(verbatim: "\(issue.date) · #\(issue.shot)").monospacedDigit()
                    Text("Both devices edited the same shot. Choose which conflicting values to keep for this workout.")
                    Button("Keep iPhone edits") { account.resolve(.phone) }
                    Button("Keep Mac edits") { account.resolve(.mac) }
                }
                Toggle("Sync new recordings", isOn: $account.videos)
                Button("Sync now") { account.sync(retryFailed: true) }.disabled(account.working)
                Button("Disconnect", role: .destructive) { disconnect = true }
                    .confirmationDialog("Disconnect this iPhone?", isPresented: $disconnect) {
                        Button("Disconnect", role: .destructive) { Task { await account.disconnect() } }
                    } message: { Text("Saved workouts stay on both devices. Pending transfers stop.") }
            } else {
                if DataScannerViewController.isSupported {
                    Button("Scan Mac code", systemImage: "qrcode.viewfinder") {
                        Task {
                            if await AVCaptureDevice.requestAccess(for: .video), DataScannerViewController.isAvailable {
                                scan = true
                            } else { failed = true }
                        }
                    }.sheet(isPresented: $scan) {
                        NavigationStack {
                            AccountScanner { value in input = value; scan = false } failure: { failed = true; scan = false }
                                .navigationTitle("Scan Mac code").navigationBarTitleDisplayMode(.inline)
                                .toolbar { Button("Cancel") { scan = false } }
                        }
                    }
                }
                if failed { Text("Camera unavailable. Paste the pairing code instead.").font(.footnote) }
                if let ticket = try? JSONDecoder().decode(SyncLink.Ticket.self,from: Data(input.utf8)),
                   let url = try? ticket.validate() {
                    LabeledContent("Server", value: url.host ?? "")
                    Button("Clear code") { input = "" }
                } else {
                    SecureField("Paste pairing code", text: $input).keyboardType(.asciiCapable)
                }
                Toggle("Sync new recordings", isOn: $include)
                Button("Pair and sync workouts") {
                    let code = input
                    input = ""
                    Task { await account.pair(code, includeVideos: include) }
                }.disabled(account.working || input.isEmpty)
                if account.working { ProgressView() }
                else if account.message != "Waiting to sync" { Text(appText(account.message)).font(.footnote) }
            }
        } header: { Text("Personal account") }
        footer: {
            if account.link == nil {
                Text("On the same Wi-Fi, open Personal account on your Mac. Scan its code or paste it here. Pair only with your own Mac.")
            }
            Text("Pairing syncs saved and new workout logs, edits and language both ways. New recordings can also be sent to the Mac. Photos identifiers and health data stay here.")
        }
    }
}

private struct AccountScanner: UIViewControllerRepresentable {
    let found: (String) -> Void
    let failure: () -> Void
    func makeCoordinator() -> Coordinator { Coordinator(found) }
    func makeUIViewController(context: Context) -> DataScannerViewController {
        let view = DataScannerViewController(recognizedDataTypes: [.barcode(symbologies: [.qr])], isHighlightingEnabled: true)
        view.delegate = context.coordinator
        Task { @MainActor in
            do { try view.startScanning() } catch { failure() }
        }
        return view
    }
    func updateUIViewController(_ view: DataScannerViewController, context: Context) {}
    static func dismantleUIViewController(_ view: DataScannerViewController, coordinator: Coordinator) { view.stopScanning() }
    @MainActor final class Coordinator: NSObject, DataScannerViewControllerDelegate {
        let found: (String) -> Void
        init(_ found: @escaping (String) -> Void) { self.found = found }
        func dataScanner(_ scanner: DataScannerViewController, didAdd addedItems: [RecognizedItem], allItems: [RecognizedItem]) {
            for case .barcode(let barcode) in addedItems {
                if let text = barcode.payloadStringValue, text.utf8.count < 2048,
                   let invite = try? JSONDecoder().decode(SyncLink.Ticket.self, from: Data(text.utf8)),
                   (try? invite.validate()) != nil {
                    scanner.stopScanning()
                    found(text)
                    return
                }
            }
        }
    }
}
