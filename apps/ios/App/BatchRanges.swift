import SwiftUI

struct BatchRanges: View {
    let session: TrainingSession
    let shots: [Attempt]
    @Environment(\.dismiss) private var dismiss
    @State private var points = 2
    @State private var overwrite = false
    @State private var selected = Set<UUID>()
    @State private var confirm = false

    var body: some View {
        let numbers = Dictionary(session.workout.attempts.enumerated().map { ($1.id, $0 + 1) }, uniquingKeysWith: min)
        let allowed = Set(shots.filter {
            RangeEdit.allowed($0, overwrite: overwrite) && $0.range(on: session.workout.calibration) != points
        }.map(\.id))
        let chosen = selected.intersection(allowed)
        NavigationStack {
            VStack(spacing: 12) {
                Picker("Mark as", selection: $points) {
                    Text("2PT").tag(2)
                    Text("3PT").tag(3)
                }.pickerStyle(.segmented)
                Toggle("Include manually marked shots", isOn: $overwrite).font(.subheadline)
                HStack {
                    Button("Select all") { selected = allowed }
                    Spacer()
                    Text("\(chosen.count) selected").font(.footnote.monospacedDigit())
                    Spacer()
                    Button("Clear") { selected.removeAll() }
                }.frame(minHeight: MotionStyle.touch)
                ScrollView {
                    LazyVGrid(columns: [GridItem(.adaptive(minimum: 66), spacing: 8)]) {
                        ForEach(shots) { shot in
                            let included = chosen.contains(shot.id)
                            Button {
                                if !selected.insert(shot.id).inserted { selected.remove(shot.id) }
                            } label: {
                                VStack(spacing: 3) {
                                    Text("#\(numbers[shot.id] ?? 0)").font(.headline.monospacedDigit())
                                    Text(appText(shot.range(on: session.workout.calibration).map { "\($0)PT" } ?? "Unplaced"))
                                        .font(.caption2)
                                }.frame(maxWidth: .infinity, minHeight: 56)
                                    .foregroundStyle(included ? MotionStyle.background : MotionStyle.foreground)
                                    .background(included ? MotionStyle.signal : MotionStyle.surfaceMuted,
                                                in: RoundedRectangle(cornerRadius: 12))
                            }.disabled(!allowed.contains(shot.id)).opacity(allowed.contains(shot.id) ? 1 : 0.4)
                                .accessibilityAddTraits(included ? .isSelected : [])
                        }
                    }
                }
                Button("Mark \(chosen.count) as \(points)PT") { confirm = true }
                    .buttonStyle(.borderedProminent).controlSize(.large).disabled(chosen.isEmpty)
                    .confirmationDialog("Mark \(chosen.count) selected shots as \(points)PT?", isPresented: $confirm,
                                        titleVisibility: .visible) {
                        Button("Apply to \(chosen.count) shots") {
                            session.markRanges(chosen, points: points, overwrite: overwrite)
                            dismiss()
                        }
                    }
            }.padding().navigationTitle("Batch tagging").navigationBarTitleDisplayMode(.inline)
                .toolbar { Button("Cancel") { dismiss() } }
        }
    }
}
