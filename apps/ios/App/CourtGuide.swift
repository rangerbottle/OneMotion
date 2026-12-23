import SwiftUI

/// The same perspective template for live capture and a recorded frame.
/// Coordinates occupy the fitted image only. Each drag is relative to its
/// original grab point, so the control never jumps to a fingertip.
struct CourtGuide: View {
    @Binding var points: [CourtPoint]
    let aspect: Double
    var editable = true
    @State private var origin: [CourtPoint]?

    var body: some View {
        GeometryReader { proxy in
            let width = min(proxy.size.width, proxy.size.height * aspect)
            let size = CGSize(width: width, height: width/aspect)
            let map = CourtCalibration(corners: points, rim: nil)
            ZStack {
                Canvas { ctx, _ in
                    func point(_ p: CourtPoint) -> CGPoint {
                        .init(x: p.x*size.width, y: p.y*size.height)
                    }
                    func draw(_ coords: [CourtPoint?], _ color: Color, _ thickness: Double) {
                        var path = Path()
                        var drawing = false
                        for p in coords {
                            guard let p else { drawing = false; continue }
                            if drawing { path.addLine(to: point(p)) } else { path.move(to: point(p)) }
                            drawing = true
                        }
                        ctx.stroke(path, with: .color(.black.opacity(0.42)), lineWidth: thickness+2.4)
                        ctx.stroke(path, with: .color(color), lineWidth: thickness)
                    }
                    if let map {
                        draw(CourtCalibration.arc.map { map.image($0.0,$0.1) }, .orangeCourt, 2.8)
                        draw([(0.0,14.0),(0,0),(15,0),(15,14)].map { map.image($0.0,$0.1) }, .white.opacity(0.85), 1)
                        draw((0...64).map { i in
                            let t = Double(i) * .pi/32
                            return map.image(7.5+1.8*cos(t),5.8+1.8*sin(t))
                        }, .mintCourt, 1.5)
                    }
                    draw((points + points.prefix(1)).map { $0 }, map == nil ? .red : .mintCourt, 2)
                }.contentShape(.rect).gesture(move(nil,size))
                if editable {
                    ForEach(points.indices, id: \.self) { i in
                        let p = points[i]
                        Text("\(i+1)").font(.caption2.bold()).foregroundStyle(.black)
                            .frame(width: 22,height: 22).background(i < 2 ? Color.white : Color.mintCourt,in: Circle())
                            .shadow(radius: 3).frame(width: 44,height: 44).contentShape(.circle)
                            .position(x: p.x*size.width, y: p.y*size.height)
                            .gesture(move(i,size))
                            .accessibilityLabel(i < 2 ? "Baseline corner \(i+1)" : "Free throw corner \(i+1)")
                            .accessibilityAction(named: "Move up") { nudge(i,0,-0.005) }
                            .accessibilityAction(named: "Move down") { nudge(i,0,0.005) }
                            .accessibilityAction(named: "Move left") { nudge(i,-0.005,0) }
                            .accessibilityAction(named: "Move right") { nudge(i,0.005,0) }
                    }
                }
            }
            .frame(width:size.width,height:size.height)
            .position(x: proxy.size.width/2,y: proxy.size.height/2)
        }.allowsHitTesting(editable)
    }

    private func nudge(_ i: Int, _ x: Double, _ y: Double) {
        points[i].x = max(0,min(1,points[i].x+x))
        points[i].y = max(0,min(1,points[i].y+y))
    }

    private func move(_ i: Int?, _ size: CGSize) -> some Gesture {
        DragGesture(minimumDistance: 0)
            .onChanged { value in
                guard size.width > 0, size.height > 0 else { return }
                if origin == nil { origin = points }
                guard let original = origin, original.count == 4 else { return }
                let dx = value.translation.width/size.width, dy = value.translation.height/size.height
                if let i {
                    points[i] = .init(x: max(0,min(1,original[i].x+dx)),y: max(0,min(1,original[i].y+dy)))
                } else {
                    let x = max(-original.map(\.x).min()!, min(1-original.map(\.x).max()!,dx))
                    let y = max(-original.map(\.y).min()!, min(1-original.map(\.y).max()!,dy))
                    points = original.map { .init(x: $0.x+x,y:$0.y+y) }
                }
            }.onEnded { _ in origin = nil }
    }
}

struct RangeSummary: View {
    let workout: Workout
    let select: (Int) -> Void

    var body: some View {
        let groups = Dictionary(grouping:workout.attempts) { $0.range(on: workout.calibration) ?? 0 }
        VStack(alignment: .leading,spacing: 8) {
            HStack {
                Text("Shot range").font(.headline)
                Spacer()
                Text("Field goals").font(.caption).foregroundStyle(.secondary)
            }
            HStack(spacing: 8) {
                ForEach([2,3,0],id: \.self) { value in
                    let totals = ShotTotals(groups[value] ?? [])
                    Button { select(value) } label: {
                        VStack(alignment:.leading,spacing: 4) {
                            Text(value == 0 ? "Unplaced" : "\(value)PT").font(.caption.bold())
                                .foregroundStyle(value == 3 ? Color.orangeCourt : value == 2 ? .mintCourt : .secondary)
                            Text(value == 0 ? "\(totals.count)" : totals.percentage.map { "\($0)%" } ?? "—")
                                .font(.title3.bold()).monospacedDigit()
                            Text(value == 0 ? "Check range" : "\(totals.makes)/\(totals.makes+totals.misses) made")
                                .font(.caption2).foregroundStyle(.secondary)
                                .lineLimit(1).minimumScaleFactor(0.7)
                        }.frame(maxWidth:.infinity,alignment:.leading).padding(10)
                            .background(Color.slate,in:RoundedRectangle(cornerRadius:14))
                    }.buttonStyle(.plain).disabled(totals.count == 0)
                }
            }
            let points = 2*ShotTotals(groups[2] ?? []).makes + 3*ShotTotals(groups[3] ?? []).makes
            Text("\(points) pts from placed makes · Unresolved shots excluded from FG%.")
                .font(.caption).foregroundStyle(.secondary)
        }
    }
}
