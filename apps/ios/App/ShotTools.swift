import SwiftUI

/// Available for both a standalone shot and an excerpt in a longer drill.
struct ShotTools: View {
    let coach: ShotCoach
    let track: PlayerTrack
    let source: URL
    let start: Double
    let playback: Playback
    var workout: Workout? = nil
    var film: ReferenceFilm? = nil
    var attempt: Attempt? = nil

    @State private var historyTarget: ReleaseGauge.Target?
    @State private var settings = false
    private struct Selection: Identifiable {
        let id = UUID()
        let anchor: Int
    }
    @State private var spatial: Selection?
    @AppStorage("releasePersonalTarget") private var automatic = true
    @AppStorage("releasePracticeMS") private var practice = 400

    private var target: Int { automatic ? historyTarget?.milliseconds ?? practice : practice }
    private var sourceLabel: String {
        if automatic, let baseline = historyTarget {
            return appText("\(baseline.count) prior makes")
        }
        return appText("Practice target")
    }

    var body: some View {
        let reading = ReleaseGauge(coach.liftToReleaseMS, target: target)
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 10) {
                Text("Shooting Gauge").font(.subheadline.weight(.semibold))
                Spacer()
                Button { settings = true } label: {
                    Label("\(target) ms", systemImage: "slider.horizontal.3")
                        .font(.subheadline.monospacedDigit()).frame(minHeight: 44)
                }.foregroundStyle(.secondary).accessibilityLabel("Edit release target, \(target) milliseconds")
            }
            if let reading {
                GaugeScale(reading: reading)
            } else {
                Text("Timing unavailable. Keep your wrists, shoulders and hips in view through release.")
                    .font(.footnote).foregroundStyle(.secondary)
            }
            Divider().padding(.top, 4)
            Button {
                playback.pause()
                spatial = Selection(anchor: coach.release ?? Int(max(0, playback.position-start)*1000))
            } label: {
                HStack {
                    Label("3D form · 360°", systemImage: "rotate.3d")
                    Spacer()
                    Image(systemName: "chevron.right").font(.caption.bold())
                }.font(.subheadline.bold()).foregroundStyle(Color.mintCourt).frame(minHeight: 44)
                    .contentShape(.rect)
            }.accessibilityIdentifier("inspectSpatialShot")
        }.padding(.horizontal, 15).padding(.vertical, 4)
            .background(Color.slate, in: RoundedRectangle(cornerRadius: 18))
            .task(id: workout?.id) {
                let before = workout?.date ?? .now
                let drill = workout?.drillID
                historyTarget = nil
                guard let saved = try? await WorkoutStore().history(), !Task.isCancelled else { return }
                historyTarget = ReleaseGauge.baseline(history: saved, before: before, drillID: drill)
            }
            .sheet(isPresented: $settings) { targetSettings }
            .sheet(item: $spatial) { selection in
                SpatialReview(source: source, start: start, track: track, anchor: selection.anchor,
                              estimated: coach.release != nil, tempo: coach.liftToReleaseMS, playback: playback, film: film ?? .local,
                              court:workout?.calibration, attempt:attempt)
            }
    }

    private var targetSettings: some View {
        NavigationStack {
            Form {
                Section {
                    Toggle("Personal target", isOn: $automatic)
                    if !automatic || historyTarget == nil {
                        Stepper("Practice · \(practice) ms", value: $practice, in: 150...600, step: 10)
                    }
                    Text("\(sourceLabel) · \(target) ms").font(.subheadline.bold())
                } footer: {
                    Text("Personal uses the median of 5–30 timed makes from earlier workouts\(workout == nil ? "" : appText(" in this drill")). Until then the adjustable practice target applies.")
                }
                Section("Wrist lift to estimated release") {
                    ForEach(ReleaseGauge.Band.allCases, id: \.rawValue) { band in
                        HStack {
                            Circle().fill(band.color).frame(width: 10)
                            Text(appText(band.rawValue))
                            Spacer()
                            Text(band.rangeLabel).foregroundStyle(.secondary)
                        }.font(.subheadline)
                    }
                    Text("Green means close to your tempo. This does not predict a make. Curry’s playback speed is unverified.")
                        .font(.footnote).foregroundStyle(.secondary)
                }
            }
            .navigationTitle("Release target").navigationBarTitleDisplayMode(.inline)
            .toolbar { Button("Done") { settings = false } }
        }.preferredColorScheme(.dark)
    }
}

extension ReleaseGauge.Band {
    var color: Color {
        switch self {
        case .perfect: MotionStyle.gaugePerfect
        case .littleFast, .littleSlow: MotionStyle.gaugeNear
        case .tooFast, .tooSlow: MotionStyle.gaugeFast
        }
    }
    var rangeLabel: String {
        switch self {
        case .perfect: "±50 ms"
        case .littleFast, .littleSlow: "51–100 ms"
        case .tooFast, .tooSlow: ">100 ms"
        }
    }
}

private struct GaugeScale: View {
    let reading: ReleaseGauge
    private var position: Double { min(1, max(0, 0.5 + Double(reading.delta)/400)) }

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            ViewThatFits(in: .horizontal) {
                HStack { label; Spacer(); value }
                VStack(alignment: .leading) { label; value }
            }
            GeometryReader { box in
                let w = box.size.width
                HStack(spacing: 2) {
                    ForEach(ReleaseGauge.Band.allCases, id: \.rawValue) { band in
                        Capsule().fill(band.color.opacity(band == reading.band ? 1 : 0.6))
                            .frame(width: (w-8) * (band == .littleFast || band == .littleSlow ? 0.125 : 0.25), height: 9)
                    }
                }
                .frame(height: 22)
                Capsule().fill(.white).frame(width: 4, height: 21)
                    .shadow(color: .black.opacity(0.8), radius: 2)
                    .position(x: min(w-2, max(2, position*w)), y: 11)
            }.frame(height: 22)
            HStack {
                Text("Fast")
                Spacer()
                Text(String(format: "%+d ms", reading.delta))
                Spacer()
                Text("Slow")
            }.font(.caption.monospacedDigit()).foregroundStyle(.secondary)
        }.accessibilityElement(children: .ignore)
            .accessibilityLabel("\(appText(reading.band.rawValue)). \(reading.elapsed) milliseconds. Target \(reading.target) milliseconds.")
    }

    private var label: some View { Text(appText(reading.band.rawValue)).font(.headline).foregroundStyle(reading.band.color) }
    private var value: some View { Text("\(reading.elapsed) ms").font(.headline.monospacedDigit()) }
}
