import SwiftUI

struct ShotRangePicker: View {
    @Binding var points: Int?
    var unplaced = false
    var body: some View {
        Picker("Shot range", selection: $points) {
            Text("All").tag(Int?.none)
            Text("2PT").tag(Int?.some(2))
            Text("3PT").tag(Int?.some(3))
            if unplaced || points == 0 { Text("Unplaced").tag(Int?.some(0)) }
        }.pickerStyle(.segmented).frame(minHeight: MotionStyle.touch)
            .sensoryFeedback(.selection, trigger: points)
    }
}

extension View {
    func studioCard() -> some View {
        frame(maxWidth: .infinity, alignment: .leading).padding(MotionStyle.spacing)
            .background(MotionStyle.surface, in: RoundedRectangle(cornerRadius: MotionStyle.radius))
    }
}

struct FocusCard: View {
    let focus: ReviewFocus
    var select: (([UUID]) -> Void)?
    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Label("Next set", systemImage: "scope")
                .font(.subheadline.bold()).foregroundStyle(MotionStyle.accent)
            Text(appText(focus.finding)).font(.headline).monospacedDigit()
            Text(appText(focus.drill)).font(.subheadline).foregroundStyle(MotionStyle.mutedStrong)
                .fixedSize(horizontal: false, vertical: true)
            if let select, !focus.shots.isEmpty {
                Button { select(focus.shots) } label: {
                    Label("Review \(focus.shots.count) shots", systemImage: "film.stack")
                        .font(.subheadline.bold()).frame(maxWidth: .infinity, minHeight: MotionStyle.touch)
                        .foregroundStyle(MotionStyle.background)
                        .background(MotionStyle.signal, in: Capsule())
                }.padding(.top, 4)
            }
        }.studioCard()
    }
}

struct GaugeCard: View {
    let gauge: ReleaseDistribution
    let attempts: Int
    var select: (([UUID]) -> Void)?
    @State private var expanded = false

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text("Shooting Gauge").font(.headline)
                Spacer()
                Text("\(gauge.target) ms").font(.subheadline.monospacedDigit()).foregroundStyle(MotionStyle.muted)
            }
            if gauge.measured > 0 {
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    Text("\(gauge.perfect)/\(gauge.measured)").font(.title2.bold().monospacedDigit())
                    Text("Perfect release").font(.subheadline.weight(.medium))
                    Spacer(minLength: 0)
                    Text(Double(gauge.perfect)/Double(gauge.measured), format: .percent.precision(.fractionLength(1)))
                        .font(.subheadline.bold().monospacedDigit())
                }.foregroundStyle(MotionStyle.gaugePerfect)
                GeometryReader { proxy in
                    HStack(spacing: 0) {
                        ForEach(Array(ReleaseGauge.Band.allCases.enumerated()), id: \.offset) { i, band in
                            Rectangle().fill(band.color)
                                .frame(width: proxy.size.width * CGFloat(gauge.counts[i]) / CGFloat(gauge.measured))
                        }
                    }.clipShape(Capsule())
                }.frame(height: 10).accessibilityHidden(true)
                HStack {
                    Text("\(gauge.fast) fast")
                    Spacer()
                    Text("\(gauge.slow) slow")
                }.font(.subheadline.monospacedDigit())
                Text("\(gauge.measured)/\(attempts) timed · \(gauge.median ?? 0) ms median")
                    .font(.footnote.monospacedDigit()).foregroundStyle(MotionStyle.muted)
                if let select {
                    DisclosureGroup("Review by timing", isExpanded: $expanded) {
                        ForEach(Array(ReleaseGauge.Band.allCases.enumerated()), id: \.offset) { i, band in
                            Button { select(gauge.ids[i]) } label: {
                                HStack {
                                    Circle().fill(band.color).frame(width: 9, height: 9)
                                    Text(appText(band.rawValue))
                                    Spacer()
                                    Text("\(gauge.counts[i])").monospacedDigit()
                                    Image(systemName: "chevron.right")
                                }.frame(minHeight: MotionStyle.touch)
                            }.disabled(gauge.counts[i] == 0).foregroundStyle(.primary)
                        }
                    }.font(.subheadline.weight(.semibold)).tint(MotionStyle.accent)
                }
            } else {
                Text("No timed releases. Check form with both wrists visible.")
                    .font(.subheadline).foregroundStyle(MotionStyle.muted)
            }
        }.studioCard()
    }
}

struct PaceCard: View {
    let fifty: Double?
    let hundred: Double?
    let split: Bool
    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Estimated pace").font(.headline)
            HStack(spacing: 12) {
                value("50 shots", fifty)
                Divider().frame(height: 36)
                value("100 shots", hundred)
            }
            Text(split ? "Based on consecutive shots in this range, including rests. Range changes are excluded." :
                "Based on total time and attempts, including rests.")
                .font(.caption).foregroundStyle(MotionStyle.muted).fixedSize(horizontal: false, vertical: true)
        }.studioCard()
    }
    private func value(_ label: String, _ seconds: Double?) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(appText(label)).font(.caption).foregroundStyle(MotionStyle.muted)
            Text(seconds.map { courtTime($0.rounded()) } ?? "—").font(.title2.bold().monospacedDigit())
        }.frame(maxWidth: .infinity, alignment: .leading)
    }
}
