import SwiftUI

/// The path is a function of angle, including the spin and the net displacement.
/// There is no independent clock to keep running when the hinge stops moving.
struct UnfoldFlight: View, Animatable {
    var progress: Double
    nonisolated var animatableData: Double {
        get { progress }
        set { progress = newValue }
    }

    var body: some View {
        Canvas { context, size in
            let scale = min(size.width / 410, size.height / 252)
            context.translateBy(x: (size.width - 400 * scale) / 2, y: (size.height - 224 * scale) / 2)
            context.scaleBy(x: scale, y: scale)
            let center = UnfoldShot.center(at: progress)
            let hit = max(0, min(1, (progress - UnfoldShot.entry) / (1 - UnfoldShot.entry)))
            let swish = sin(.pi * hit)
            let hoop = UnfoldShot.hoop
            glow(&context, at: hoop, radius: 100, color: .mintCourt.opacity(0.06 + swish * 0.19))
            trail(&context)
            var board = context
            board.translateBy(x: hoop.x, y: hoop.y)
            basket(&board, front: false, swish: swish)
            ball(&context, at: center)
            basket(&board, front: true, swish: swish)
        }
        .accessibilityHidden(true)
    }

    private func glow(_ context: inout GraphicsContext, at point: CGPoint, radius: Double, color: Color) {
        let disk = Path(ellipseIn: CGRect(x: point.x-radius, y: point.y-radius, width: 2*radius, height: 2*radius))
        context.fill(disk, with: .radialGradient(Gradient(colors: [color, .clear]), center: point,
                                                startRadius: 0, endRadius: radius))
    }

    private func trail(_ context: inout GraphicsContext) {
        for i in 0...23 {
            let t = Double(i) / 24 * UnfoldShot.entry
            let p = UnfoldShot.center(at: t)
            let r = t > progress ? 1.6 : 1.2
            let color = t > progress ? Color.white.opacity(0.27) : .orangeCourt.opacity(0.38)
            context.fill(Path(ellipseIn: CGRect(x: p.x-r, y: p.y-r, width: r*2, height: r*2)), with: .color(color))
        }
        for i in 0..<34 {
            let t = progress - Double(i) * 0.006
            if t <= 0 { break }
            let a = 1 - Double(i) / 34
            var piece = Path()
            piece.move(to: UnfoldShot.center(at: t))
            piece.addLine(to: UnfoldShot.center(at: t - 0.006))
            context.stroke(piece, with: .color(.orangeCourt.opacity(a*a*0.28)),
                           style: StrokeStyle(lineWidth: 23 * a, lineCap: .round))
            context.stroke(piece, with: .color(.orangeCourt.opacity(a)),
                           style: StrokeStyle(lineWidth: 5 * a, lineCap: .round))
        }
    }

    private func ball(_ context: inout GraphicsContext, at point: CGPoint) {
        glow(&context, at: point, radius: 54, color: .orangeCourt.opacity(0.50))
        var g = context
        g.translateBy(x: point.x, y: point.y)
        let disk = Path(ellipseIn: CGRect(x: -20, y: -20, width: 40, height: 40))
        let colors = [Color(red: 1, green: 0.83, blue: 0.44), .orangeCourt, Color(red: 0.71, green: 0.19, blue: 0.035)]
        g.fill(disk, with: .radialGradient(Gradient(colors: colors), center: CGPoint(x: -7, y: -10),
                                         startRadius: 0, endRadius: 30))
        g.stroke(disk, with: .color(.orange.opacity(0.9)), lineWidth: 1)
        g.clip(to: disk)
        g.rotate(by: .degrees(-26 - 405 * progress))
        var seams = Path()
        seams.move(to: CGPoint(x: -21, y: 0))
        seams.addQuadCurve(to: CGPoint(x: 21, y: 0), control: CGPoint(x: 0, y: 5))
        seams.move(to: CGPoint(x: 0, y: -21))
        seams.addQuadCurve(to: CGPoint(x: 0, y: 21), control: CGPoint(x: 5, y: 0))
        for side in [-1.0, 1.0] {
            seams.move(to: CGPoint(x: side * 17, y: -15))
            seams.addQuadCurve(to: CGPoint(x: side * 17, y: 15), control: CGPoint(x: side * 3, y: 0))
        }
        g.stroke(seams, with: .color(.black.opacity(0.76)), lineWidth: 1.65)
    }

    private func basket(_ context: inout GraphicsContext, front: Bool, swish: Double) {
        if !front {
            let board = Path(roundedRect: CGRect(x: 54, y: -78, width: 9, height: 96), cornerRadius: 4)
            context.fill(board, with: .linearGradient(Gradient(colors: [.white.opacity(0.9), .gray]),
                                                      startPoint: CGPoint(x: 54, y: 0), endPoint: CGPoint(x: 63, y: 0)))
            context.fill(Path(CGRect(x: 39, y: -3, width: 16, height: 8)), with: .color(.orangeCourt))
        }
        let sign = front ? 1.0 : -1.0
        let width = 40.0
        let length = 54 + 11 * swish
        // The front and rear strands are painted on opposite sides of the ball.
        var mesh = Path()
        for strand in 0...8 {
            for direction in [-1.0, 1.0] {
                for row in 0...4 {
                    let y = Double(row) / 4
                    let theta = Double(strand) * Double.pi / 8 + direction * y * Double.pi / 4
                    let radius = width - 18 * y + (swish * 6 - 4) * sin(y * .pi)
                    let x = radius * cos(theta) + 9 * swish * y
                    let p = CGPoint(x: x, y: y * length + sign * (7 - 4 * y) * abs(sin(theta)))
                    if row == 0 { mesh.move(to: p) } else { mesh.addLine(to: p) }
                }
            }
        }
        context.stroke(mesh, with: .color(.white.opacity(front ? 0.72 : 0.18)), lineWidth: 1.6)
        var rim = Path()
        rim.move(to: CGPoint(x: -width, y: 0))
        rim.addCurve(to: CGPoint(x: width, y: 0), control1: CGPoint(x: -width, y: 10 * sign),
                     control2: CGPoint(x: width, y: 10 * sign))
        let style = StrokeStyle(lineWidth: 5.5, lineCap: .round)
        context.stroke(rim, with: .color(front ? .orangeCourt : .orangeCourt.opacity(0.6)), style: style)
        if front {
            context.stroke(rim, with: .color(.yellow.opacity(0.45)), lineWidth: 1.15)
        }
    }
}
