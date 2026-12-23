import SwiftUI

struct WorkoutHistory: View {
    let open: (Workout) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var workouts = [Workout]()
    @State private var message: String?
    @State private var busy: UUID?
    @State private var compareDays = false
    private let store = WorkoutStore()

    var body: some View {
        NavigationStack {
            List {
                if AccountSync.shared.link != nil {
                    Label(appText(AccountSync.shared.message), systemImage: "arrow.triangle.2.circlepath")
                        .font(.footnote).foregroundStyle(.secondary)
                }
                if !workouts.isEmpty {
                    Button("Compare days", systemImage: "chart.bar.xaxis") { compareDays = true }
                        .foregroundStyle(Color.mintCourt).frame(minHeight: 44)
                }
                if let message { Text(appText(message)).font(.footnote) }
                ForEach(workouts) { workout in
                    VStack(alignment: .leading, spacing: 12) {
                        HStack {
                            Text(appText(workout.title)).font(.headline)
                            Spacer()
                            Text(courtTime(workout.duration)).monospacedDigit()
                        }
                        Text(workout.date.formatted(.dateTime.year().month(.abbreviated).day().hour().minute().locale(AppLanguage.shared.locale)))
                            .font(.footnote).foregroundStyle(.secondary)
                        WorkoutScore(totals: workout.totals)
                        Button("Review drill", systemImage: "sportscourt") { open(workout) }
                            .buttonStyle(.borderless).foregroundStyle(Color.mintCourt)
                            .disabled(busy != nil).frame(minHeight: 44)
                        if AccountSync.shared.replayIDs.contains(workout.id), workout.syncOwner == AccountSync.shared.link?.account {
                            Button("Watch Mac replay", systemImage: "play.rectangle") {
                                AccountSync.shared.replay(workout, open: open)
                            }.buttonStyle(.borderless).disabled(AccountSync.shared.downloading != nil)
                            if AccountSync.shared.downloading == workout.id { ProgressView() }
                        }
                        let url = store.video(workout.id)
                        if workout.savedToPhotos != true && FileManager.default.fileExists(atPath: url.path) {
                            HStack {
                                Button("Save to Photos") {
                                    busy = workout.id
                                    Task {
                                        defer { busy = nil }
                                        do {
                                            let identifier = try await PhotoExporter.save(url)
                                            var record = workout
                                            record.photosIdentifier = identifier
                                            record.savedToPhotos = true
                                            let snapshot = record
                                            try await Task.detached { [store] in try store.save(snapshot) }.value
                                            workouts = try await store.history()
                                            try FileManager.default.removeItem(at: url)
                                            message = "Saved to Photos"
                                        } catch { message = error.localizedDescription }
                                    }
                                }.disabled(busy != nil)
                                Spacer()
                                ShareLink(item: url)
                            }.buttonStyle(.borderless).foregroundStyle(Color.orangeCourt)
                        }
                    }.padding(.vertical, 6)
                }
            }
            .overlay {
                if workouts.isEmpty, message == nil {
                    ContentUnavailableView("No workouts yet", systemImage: "basketball",
                                           description: Text("Your local shooting stats will appear here."))
                }
            }
            .navigationTitle("Workouts")
            .sheet(isPresented: $compareDays) { DayComparison() }
            .toolbar { Button("Done") { dismiss() } }
            .task(id: AccountSync.shared.updateCount) {
                do { workouts = try await store.history() }
                catch { message = error.localizedDescription }
            }
        }
    }
}
