import SwiftUI

/// Use aspect-fit video coordinates for the preview, touches and replay.
struct CourtOverlay: View {
    let aspect: Double
    let rim: Basket?
    let lines: [Stripe]
    let ball: CourtPoint?
    let path: [BallSample]
    let tint: Color
    var onPick: ((CourtPoint) -> Void)?

    var body: some View {
        GeometryReader { proxy in
            let width = min(proxy.size.width, proxy.size.height * aspect)
            let height = width / aspect
            Canvas { context, size in
                func point(_ p: CourtPoint) -> CGPoint { CGPoint(x: p.x * size.width, y: p.y * size.height) }
                for line in lines {
                    var mark = Path()
                    mark.move(to: point(line.start))
                    mark.addLine(to: point(line.end))
                    context.stroke(mark, with: .color(.mintCourt.opacity(0.74 * line.opacity)),
                                   style: StrokeStyle(lineWidth: 1.65, lineCap: .round))
                }
                if let rim {
                    let center = point(rim.center)
                    let d = rim.width * size.width
                    let ring = Path(ellipseIn: CGRect(x: center.x - 0.58 * d, y: center.y - d * 0.16,
                                                       width: d * 1.16, height: d * 0.32))
                    context.stroke(ring, with: .color(.black.opacity(0.45)), lineWidth: 4.5)
                    context.stroke(ring, with: .color(.mintCourt), lineWidth: 2)
                }
                let cutoff = (path.last?.seconds ?? 0) - 0.88
                let visible = path.suffix(48).filter { $0.seconds >= cutoff }
                for (i, pair) in zip(visible, visible.dropFirst()).enumerated() {
                    let (a, b) = pair
                    guard b.seconds - a.seconds <= 0.15,
                          hypot(a.center.x - b.center.x, a.center.y - b.center.y) < 0.18 else { continue }
                    let fade = (Double(i) + 1) / Double(visible.count)
                    var stroke = Path()
                    stroke.move(to: point(a.center))
                    stroke.addLine(to: point(b.center))
                    context.stroke(stroke, with: .color(.black.opacity(0.36 * fade)), lineWidth: 5)
                    context.stroke(stroke, with: .color(tint.opacity(0.28 + 0.72 * fade)),
                                   style: StrokeStyle(lineWidth: 1.4 + 2 * fade, lineCap: .round))
                }
                if let ball {
                    let center = point(ball)
                    let radius = max(8, min(20, (rim?.width ?? 0.085) * width * 0.30))
                    let marker = Path(ellipseIn: CGRect(x: center.x - radius, y: center.y - radius,
                                                         width: 2 * radius, height: 2 * radius))
                    context.stroke(marker, with: .color(.black.opacity(0.3)), lineWidth: 4)
                    context.stroke(marker, with: .color(.white), lineWidth: 2)
                }
            }
            .frame(width: width, height: height)
            .contentShape(.rect)
            .onTapGesture { location in
                guard width > 0, height > 0 else { return }
                onPick?(.init(x: location.x / width, y: location.y / height))
            }
            .position(x: proxy.size.width / 2, y: proxy.size.height / 2)
        }
        .allowsHitTesting(onPick != nil)
    }
}

struct WorkoutScore: View {
    let totals: ShotTotals
    var body: some View {
        HStack(spacing: 0) {
            number("\(totals.makes)/\(totals.count)", "Made / Att.", .mintCourt)
            number(totals.percentage.map { "\($0)%" } ?? "—", "FG%", .white)
            number("\(totals.streak)", "Streak", .orangeCourt)
            number("\(totals.review)", "Unconfirmed", .white)
        }
        .padding(.vertical, 12)
        .background(Color.slate, in: RoundedRectangle(cornerRadius: 18))
    }

    private func number(_ text: String, _ label: String, _ color: Color) -> some View {
        VStack(spacing: 3) {
            Text(appText(text)).font(.system(.title2, weight: .bold)).monospacedDigit()
                .foregroundStyle(color).contentTransition(.numericText())
            Text(appText(label)).font(.caption2.weight(.medium)).foregroundStyle(.secondary)
        }
        .lineLimit(1).minimumScaleFactor(0.62)
        .frame(maxWidth: .infinity)
        .accessibilityElement(children: .combine)
    }
}

extension Outcome {
    var color: Color {
        switch self {
        case .made: .mintCourt
        case .missed: .orangeCourt
        case .review: .yellow
        }
    }

    var symbol: String {
        switch self {
        case .made: "checkmark.circle.fill"
        case .missed: "xmark.circle.fill"
        case .review: "questionmark.circle.fill"
        }
    }
}

func courtTime(_ seconds: Double) -> String {
    let value = Int(max(0, seconds))
    if value >= 3600 { return String(format: "%d:%02d:%02d", value / 3600, value / 60 % 60, value % 60) }
    return String(format: "%02d:%02d", value / 60, value % 60)
}
