import SwiftUI

extension Color {
    static let court = MotionStyle.background
    static let slate = MotionStyle.surface
    static let orangeCourt = MotionStyle.signal
    static let mintCourt = MotionStyle.success
}

struct RoundControl: View {
    let symbol: String
    let title: String
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(.system(size: 17, weight: .semibold))
                .frame(width: 44, height: 44)
                .background(.white.opacity(0.09), in: Circle())
        }
        .accessibilityLabel(appText(title))
    }
}

struct ActionLabel: View {
    let title: String
    let symbol: String

    var body: some View {
        Label(appText(title), systemImage: symbol)
            .font(.headline)
            .frame(maxWidth: .infinity, minHeight: 54)
            .foregroundStyle(.black)
            .background(Color.orangeCourt, in: Capsule())
    }
}

struct Wordmark: View {
    var body: some View {
        HStack(spacing: 7) {
            Image("OneMotionMark").renderingMode(.original).resizable().scaledToFit()
                .accessibilityHidden(true)
                .frame(width: 31, height: 28)
            Text("OneMotion").font(.title3.bold()).tracking(-0.8).lineLimit(1).minimumScaleFactor(0.75)
        }
    }
}

struct DrillPicker: View {
    let session: PracticeSession
    @AppStorage("latestDrill") private var latest = ""
    @State private var showCoach = false
    @State private var category = "all"
    @Environment(\.dynamicTypeSize) private var type
    private let groups = [("all", "All"), ("foundation", "Fundamentals"), ("footwork", "Footwork"),
                          ("range", "Range"), ("game", "Game")]

    var body: some View {
        GeometryReader { proxy in
            let wide = proxy.size.width >= 660 && !type.isAccessibilitySize
            let margin: CGFloat = wide ? 28 : 20
            VStack(spacing: 0) {
                HStack(spacing: 5) {
                    Wordmark()
                    Spacer(minLength: 0)
                    LanguageSwitch()
                    RoundControl(symbol: "clock.arrow.circlepath", title: "Workout history") { session.showHistory = true }
                    RoundControl(symbol: "gearshape", title: "Settings") { session.showSettings = true }
                }
                .padding(.horizontal, margin).padding(.vertical, 8)
                if let top = Drill.catalog.first(where: { $0.id == latest }) ??
                    Drill.catalog.first(where: { $0.id == "five-spots" }) ?? Drill.catalog.first {
                    ScrollView {
                        let layout = wide ? AnyLayout(HStackLayout(alignment: .top, spacing: 28))
                                          : AnyLayout(VStackLayout(alignment: .leading, spacing: 26))
                        layout {
                            VStack(alignment: .leading, spacing: 18) {
                                Text("Record a drill").font(.largeTitle.bold()).tracking(AppLanguage.shared.chinese ? 0 : -1.1)
                                featured(top, wide: wide)
                                Button { showCoach = true } label: {
                                    HStack {
                                        Image(systemName: "bubble.left.and.text.bubble.right.fill")
                                            .foregroundStyle(Color.mintCourt)
                                        VStack(alignment: .leading, spacing: 4) {
                                            Text("Ask OneMotion").font(.headline)
                                            Text("What was my best drill this week?")
                                                .font(.footnote).foregroundStyle(.secondary)
                                        }
                                        Spacer()
                                        Image(systemName: "chevron.right").font(.caption)
                                    }.padding(16).background(Color.slate, in: RoundedRectangle(cornerRadius: 18))
                                }
                                .sheet(isPresented: $showCoach) { DrillCoach(workout: nil) }
                                Button("Review a single clip", systemImage: "video.badge.waveform") {
                                    session.select(top, continuous: false)
                                }.font(.subheadline.weight(.medium)).foregroundStyle(.secondary).frame(minHeight: 44)
                            }.frame(maxWidth: wide ? proxy.size.width * 0.4 : .infinity, alignment: .leading)
                            VStack(alignment: .leading, spacing: 8) {
                                filters
                                LazyVStack(spacing: 0) {
                                    ForEach(Drill.catalog.filter { category == "all" || category == $0.category }) { drill in
                                        drillRow(drill)
                                    }
                                }
                            }
                        }
                        .padding(.horizontal, margin).padding(.top, 12).padding(.bottom, 20)
                    }
                    .scrollIndicators(.hidden)
                } else {
                    ContentUnavailableView("Drills unavailable", systemImage: "basketball",
                                           description: Text("Reinstall OneMotion to restore the training catalog."))
                }
            }
        }
    }

    private func featured(_ drill: Drill, wide: Bool) -> some View {
        Button { session.select(drill, continuous: true) } label: {
            VStack(alignment: .leading, spacing: 0) {
                HStack(spacing: 5) {
                    Image(systemName: latest.isEmpty ? "bolt.fill" : "arrow.counterclockwise")
                    Text(latest.isEmpty ? "QUICK START" : "LAST DRILL").tracking(AppLanguage.shared.chinese ? 0 : 1.1)
                }
                .font(.caption2.bold())
                if wide {
                    CourtDiagram(drill: drill, hero: true)
                        .aspectRatio(1.18, contentMode: .fit)
                        .padding(.vertical, 18)
                } else {
                    Spacer(minLength: 16)
                }
                Text(appText(drill.title))
                    .font(.system(.title, weight: .bold)).tracking(AppLanguage.shared.chinese ? 0 : -0.9)
                    .fixedSize(horizontal: false, vertical: true)
                Text("\(drill.sets) sets × \(drill.reps) shots · \(drill.minutes) min")
                    .font(.subheadline.weight(.medium)).padding(.top, 5)
                if wide {
                    Text(appText(drill.cue)).font(.callout).padding(.top, 15)
                }
                Spacer(minLength: 24)
                Label("Record or import", systemImage: "video.fill")
                    .font(.subheadline.bold()).foregroundStyle(.white)
                    .padding(.horizontal, 16).frame(minHeight: 44)
                    .background(Color.court, in: Capsule())
            }
            .multilineTextAlignment(.leading)
            .frame(maxWidth: .infinity, minHeight: wide ? 260 : 175, alignment: .leading)
            .padding(20)
            .foregroundStyle(Color.court)
            .background {
                if !wide {
                    GeometryReader { geometry in
                        let size = min(geometry.size.height * 0.94, geometry.size.width * 0.62)
                        CourtDiagram(drill: drill, hero: true)
                            .frame(width: size, height: size * 0.89)
                            .rotationEffect(.degrees(-24))
                            .position(x: geometry.size.width * 0.91, y: geometry.size.height * 0.42)
                            .mask(LinearGradient(stops: [
                                .init(color: .clear, location: 0.69),
                                .init(color: .black, location: 0.89)
                            ], startPoint: .leading, endPoint: .trailing))
                    }
                }
            }
            .background(LinearGradient(colors: [Color(red: 1, green: 0.49, blue: 0.21), .orangeCourt],
                                       startPoint: .topLeading, endPoint: .bottomTrailing))
            .clipShape(RoundedRectangle(cornerRadius: 25))
            .contentShape(.rect)
        }
        .fixedSize(horizontal: false, vertical: true)
        .accessibilityIdentifier("quickStart")
    }

    private var filters: some View {
        ScrollView(.horizontal) {
            HStack(spacing: 6) {
                ForEach(groups, id: \.0) { id, name in
                    let selected = id == category
                    Button {
                        category = id
                    } label: {
                        Text(appText(name))
                            .font(.subheadline.weight(.semibold))
                            .padding(.horizontal, 10).frame(minHeight: 36)
                            .background(selected ? Color.white : .slate, in: Capsule())
                            .foregroundStyle(selected ? Color.court : .white.opacity(0.78))
                            .frame(minHeight: 44)
                            .contentShape(.rect)
                    }
                    .accessibilityAddTraits(selected ? .isSelected : [])
                }
            }
        }.scrollIndicators(.hidden)
    }

    @ViewBuilder private func drillRow(_ drill: Drill) -> some View {
        Button {
            session.select(drill, continuous: true)
        } label: {
            HStack(spacing: 14) {
                CourtDiagram(drill: drill)
                    .frame(width: 54, height: 48).padding(6)
                    .background(.white.opacity(0.06), in: RoundedRectangle(cornerRadius: 14))
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 5) {
                    Text(appText(drill.title)).font(.headline).tracking(AppLanguage.shared.chinese ? 0 : -0.3)
                    Text("\(drill.sets) × \(drill.reps) shots  ·  \(drill.minutes) min")
                        .font(.subheadline).foregroundStyle(.secondary)
                }
                .multilineTextAlignment(.leading)
                Spacer(minLength: 0)
                Image(systemName: "chevron.right").font(.caption.bold()).foregroundStyle(.secondary)
            }
            .padding(.vertical, 13)
            .contentShape(.rect)
        }
        .accessibilityHint("Open the camera for this drill.")
        .accessibilityIdentifier(drill.id)
        Divider().padding(.leading, 80)
    }
}

/// Normalized court coordinates come from the same spots and route as the web drill.
struct CourtDiagram: View {
    let drill: Drill
    var hero = false

    var body: some View {
        Canvas { context, size in
            let w = size.width, h = size.height
            let ink = hero ? Color.black.opacity(0.36) : Color.white.opacity(0.36)
            let marker = hero ? Color.court : .orangeCourt
            let lineWidth = hero ? 1.65 : 0.85
            func point(_ x: Double, _ y: Double) -> CGPoint { CGPoint(x: x * w, y: y * h) }
            func spot(_ spot: Drill.Spot) -> CGPoint { point(spot.x, spot.y) }
            func circle(_ center: CGPoint, _ radius: CGFloat) -> Path {
                Path(ellipseIn: CGRect(x: center.x - radius, y: center.y - radius, width: 2 * radius, height: 2 * radius))
            }
            var court = Path(CGRect(x: w * 0.025, y: h * 0.025, width: w * 0.95, height: h * 0.93))
            court.addRect(CGRect(x: w * 0.35, y: h * 0.025, width: w * 0.30, height: h * 0.41))
            court.addPath(circle(point(0.5, 0.435), w * 0.115))
            court.move(to: point(0.09, 0.025))
            court.addLine(to: point(0.09, 0.27))
            court.addCurve(to: point(0.91, 0.27), control1: point(0.14, 0.80), control2: point(0.86, 0.80))
            court.addLine(to: point(0.91, 0.025))
            court.move(to: point(0.425, 0.106))
            court.addLine(to: point(0.575, 0.106))
            court.addPath(circle(point(0.5, 0.145), w * 0.029))
            court.move(to: point(0.39, 0.955))
            court.addCurve(to: point(0.61, 0.955), control1: point(0.40, 0.80), control2: point(0.60, 0.80))
            context.stroke(court, with: .color(ink), lineWidth: lineWidth)
            if let route = drill.route {
                var path = Path()
                path.addLines(route.compactMap { drill.spots.indices.contains($0) ? spot(drill.spots[$0]) : nil })
                context.stroke(path, with: .color(marker.opacity(0.8)),
                               style: StrokeStyle(lineWidth: lineWidth, dash: [lineWidth * 2, lineWidth * 2]))
            }
            for s in drill.spots {
                context.fill(circle(spot(s), w * 0.057), with: .color(hero ? .orangeCourt : .slate))
                context.fill(circle(spot(s), w * 0.042), with: .color(marker))
                if hero { context.fill(circle(spot(s), w * 0.016), with: .color(.orangeCourt)) }
            }
        }
    }
}
