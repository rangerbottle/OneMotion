import SwiftUI

struct HalfCourt: View {
    var shots: [Attempt] = []
    var calibration: CourtCalibration?
    var focus: CourtPoint?
    var onPlay: ((Attempt) -> Void)?
    var onPlace: ((CourtPoint) -> Void)?

    var body: some View {
        GeometryReader { proxy in
            let size = proxy.size
            ZStack {
                Canvas { context, size in
                    let w = size.width, h = size.height
                    let unit = w / 15
                    let ring = CGPoint(x: w / 2, y: 1.575 * unit)
                    func rect(_ x: Double, _ y: Double, _ width: Double, _ height: Double) -> CGRect {
                        CGRect(x: x * w, y: y * h, width: width * w, height: height * h)
                    }
                    func circle(_ point: CGPoint, _ radius: Double) -> CGRect {
                        CGRect(x: point.x-radius, y: point.y-radius, width: 2*radius, height: 2*radius)
                    }
                    let paint = rect(CourtCalibration.key[0].x, 0, 4.9/15, 5.8/14)
                    context.fill(Path(paint), with: .color(.white.opacity(0.055)))
                    var floor = Path(CGRect(origin: .zero, size: size).insetBy(dx: 0.7, dy: 0.7))
                    floor.addRect(paint)
                    floor.addEllipse(in: circle(CGPoint(x: w/2, y: paint.maxY), 1.8 * unit))
                    let angle = acos(6.6 / 6.75)
                    floor.move(to: CGPoint(x: 0.9 * unit, y: 0))
                    floor.addArc(center: ring, radius: 6.75 * unit, startAngle: .radians(.pi - angle),
                                 endAngle: .radians(angle), clockwise: true)
                    floor.addLine(to: .init(x: w - 0.9 * unit, y: 0))
                    floor.move(to: CGPoint(x: w/2 - 1.8 * unit, y: h))
                    floor.addArc(center: CGPoint(x: w/2, y: h), radius: 1.8 * unit,
                                 startAngle: .degrees(180), endAngle: .degrees(360), clockwise: false)
                    floor.move(to: .init(x: w/2 - 1.3*unit, y: ring.y))
                    floor.addArc(center: ring, radius: 1.3 * unit, startAngle: .degrees(180),
                                 endAngle: .degrees(0), clockwise: true)
                    context.stroke(floor, with: .color(.white.opacity(0.32)), lineWidth: 1.25)
                    var hoop = Path(ellipseIn: circle(ring, 0.26 * unit))
                    hoop.move(to: .init(x: w/2 - unit, y: ring.y - 0.39*unit))
                    hoop.addLine(to: .init(x: w/2 + unit, y: ring.y - 0.39*unit))
                    context.stroke(hoop, with: .color(.orangeCourt), lineWidth: 2.6)
                }
                if shots.count > 60 {
                    denseMarks(size)
                } else {
                    buttons(size)
                }
                if let focus {
                    Image(systemName: "scope").font(.title.bold()).foregroundStyle(Color.orangeCourt)
                        .position(x: focus.x * size.width, y: focus.y * size.height)
                }
            }
            .background(Color.slate)
            .overlay {
                if let onPlace {
                    Color.clear.contentShape(.rect).onTapGesture { point in
                        guard size.width > 0, size.height > 0 else { return }
                        onPlace(CourtPoint(x: min(1, max(0, point.x / size.width)),
                                           y: min(1, max(0, point.y / size.height))))
                    }
                }
            }
        }
        .aspectRatio(15.0 / 14, contentMode: .fit)
    }

    private func buttons(_ size: CGSize) -> some View {
        ForEach(shots) { shot in
            if let spot = shot.spot(on: calibration) {
                Button { onPlay?(shot) } label: {
                    Image(systemName: shot.outcome.symbol).font(.system(size: 18, weight: .bold))
                        .foregroundStyle(shot.outcome.color).background(Color.court, in: Circle())
                        .frame(width: 44, height: 44).contentShape(.circle)
                }
                .buttonStyle(.plain)
                .position(x: spot.x * size.width, y: spot.y * size.height)
                .accessibilityLabel("\(appText(shot.outcome.label)) at \(courtTime(shot.seconds))")
            }
        }
    }

    /// Avoid hundreds of overlapping controls. The log still exposes every
    /// attempt individually to VoiceOver and through the time filters.
    private func denseMarks(_ size: CGSize) -> some View {
        let marks = shots.compactMap { shot -> (Attempt, CGPoint)? in
            guard let spot = shot.spot(on: calibration) else { return nil }
            return (shot, CGPoint(x: spot.x * size.width, y: spot.y * size.height))
        }
        return Canvas { context, _ in
            for outcome in Outcome.allCases {
                var symbol = context.resolve(Image(systemName: outcome.symbol))
                symbol.shading = .color(outcome.color)
                for (shot, point) in marks where shot.outcome == outcome {
                    context.draw(symbol, in: CGRect(x: point.x-6, y: point.y-6, width: 12, height: 12))
                }
            }
        }
        .contentShape(.rect)
        .onTapGesture { point in
            var nearest: Attempt?
            var distance = 22.0
            for (shot, p) in marks {
                let d = hypot(p.x - point.x, p.y - point.y)
                if d <= distance { nearest = shot; distance = d }
            }
            if let nearest { onPlay?(nearest) }
        }
    }
}

struct LocateAttempt: View {
    let session: TrainingSession
    let shot: Attempt
    @Environment(\.dismiss) private var dismiss
    @State private var point: CourtPoint?
    @State private var image: CGImage?

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(spacing: 16) {
                    Text("Tap the spot where you took this shot.").foregroundStyle(.secondary)
                    if let image {
                        Image(decorative: image, scale: 1).resizable().scaledToFit().frame(height: 168)
                    }
                    HalfCourt(focus: point, onPlace: { point = $0 }).frame(maxWidth: 440)
                    if shot.location != nil {
                        Button("Clear manual position") { session.locate(shot.id, at: nil); dismiss() }
                            .frame(minHeight: 44)
                    }
                }.padding()
            }
            .navigationTitle("Shot location").navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Save") { session.locate(shot.id, at: point); dismiss() }.disabled(point == nil)
                }
            }
            .task {
                point = shot.spot(on: session.workout.calibration)
                if let source = session.fileURL {
                    image = try? await StanceFinder.still(source, at: shot.stanceTime ?? max(0, shot.seconds - 1.6))
                }
            }
        }.preferredColorScheme(.dark)
    }
}

struct CourtSetup: View {
    let session: TrainingSession
    @Environment(\.dismiss) private var dismiss
    @State private var points: [CourtPoint] = []
    @State private var still: CGImage?
    @State private var failed = false
    private let corners = ["Left baseline", "Right baseline", "Right elbow", "Left elbow"]
    private var anchor: Attempt? { session.workout.attempts.first { $0.basket != nil } }
    private var calibration: CourtCalibration? { CourtCalibration(corners: points, rim: anchor?.basket) }

    var body: some View {
        NavigationStack {
            GeometryReader { proxy in
                let horizontal = proxy.size.width >= 520
                let layout = horizontal ? AnyLayout(HStackLayout(spacing: 20)) : AnyLayout(VStackLayout(spacing: 12))
                layout {
                    if let still {
                        frame(still).frame(maxWidth: .infinity, maxHeight: .infinity)
                    } else if failed { Text("Frame unavailable. Place shots manually.") }
                    else { ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity) }
                    ScrollView {
                        VStack(alignment: .leading, spacing: 12) {
                            if points.count < 4 {
                                Text("\(points.count + 1) of 4  ·  \(corners[points.count])").font(.headline)
                                Text("Tap the matching corner of the painted lane in the video. Start on the left as you face the basket.")
                                    .font(.subheadline).foregroundStyle(.secondary)
                                HalfCourt(focus: CourtCalibration.key[points.count]).frame(maxHeight: 138)
                            } else {
                                Text(calibration == nil ? "Check the order of the corners." : "Drag the dots to align the orange 3PT arc.").font(.headline)
                            }
                            Text("Keep the phone fixed. If the four corners aren’t visible, mark shots individually.")
                                .font(.footnote).foregroundStyle(.secondary)
                            HStack {
                                Button("Undo") { if !points.isEmpty { points.removeLast() } }.disabled(points.isEmpty)
                                Spacer()
                                if session.workout.calibration != nil {
                                    Button("Clear map") { session.calibrate(nil); dismiss() }
                                }
                            }.frame(minHeight: 44)
                        }
                    }.frame(width: horizontal ? min(242, proxy.size.width * 0.4) : nil,
                            height: horizontal ? nil : min(274, proxy.size.height * 0.44))
                }
            }.padding()
            .navigationTitle("Map the court").navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Map shots") { session.calibrate(calibration); dismiss() }
                        .disabled(calibration == nil || anchor?.basket.map { CourtCalibration.guide($0) == points } == true)
                }
            }
            .task {
                guard let source = session.fileURL else { failed = true; return }
                still = try? await StanceFinder.still(source, at: anchor?.stanceTime ?? 0)
                if let saved = session.workout.calibration { points = saved.corners }
                else if let rim = anchor?.basket { points = CourtCalibration.guide(rim) }
                failed = still == nil
            }
        }.preferredColorScheme(.dark)
    }

    private func frame(_ image: CGImage) -> some View {
        Image(decorative: image, scale: 1).resizable().scaledToFit()
            .overlay {
                if points.count == 4 {
                    CourtGuide(points:$points, aspect: Double(image.width)/Double(image.height))
                } else {
                GeometryReader { proxy in
                    ForEach(points.indices, id: \.self) { i in
                        Text("\(i + 1)").font(.caption.bold()).frame(width: 22, height: 22)
                            .foregroundStyle(.black).background(Color.mintCourt, in: Circle())
                            .position(x: points[i].x * proxy.size.width, y: points[i].y * proxy.size.height)
                    }
                    Color.clear.contentShape(.rect).onTapGesture { location in
                        guard points.count < 4, proxy.size.width > 0, proxy.size.height > 0 else { return }
                        points.append(.init(x: location.x / proxy.size.width, y: location.y / proxy.size.height))
                    }
                }
                }
            }
    }
}
