import AVFoundation
import CoreImage
import SwiftUI

/// Decode bounded strips before playback. Only advance when BOTH corresponding
/// video frames are available, including when the reference is streamed.
private struct ReleaseStrip: Sendable {
    struct Sample: Sendable {
        let image: CGImage
        let pose: PoseFrame
        let error: Int
    }
    let frames: [Int: Sample]
    let crop: CGRect

    static func read(_ url: URL, start: Double, clip: ReleaseTimeline.Clip, offsets: [Int]) async throws -> Self {
        let poses = offsets.compactMap { clip.at($0) }
        guard let first = poses.first, let last = poses.last,
              let window = ShotWindow(from:max(0,start+Double(first.tMs)/1000-0.04),
                                      through:start+Double(last.tMs)/1000+0.06) else { throw PracticeError.clip }
        var images = [Int:(CGImage,Double)]()
        if url.isFileURL {
            let context = CIContext(options:[.cacheIntermediates:false])
            try await CourtReader.read(url,window:window) { sample,transform,seconds in
                let at = seconds + window.start - start
                guard let pose = clip.track.frame(at: at*1000),
                      case let .pixelBuffer(buffer) = sample.content else { return }
                let image = try buffer.withUnsafeBuffer { pixel in
                    try autoreleasepool { () -> CGImage? in
                        let input = CIImage(cvPixelBuffer:pixel).oriented(try LocalShot.imageOrientation(transform))
                        let scale = min(1,1080/input.extent.width,900/input.extent.height)
                        let frame = input.transformed(by:.init(scaleX:scale,y:scale))
                        return context.createCGImage(frame,from:frame.extent)
                    }
                }
                if let image { images[pose.tMs] = (image,at) }
            }
        } else {
        let generator = AVAssetImageGenerator(asset: AVURLAsset(url: url))
        generator.appliesPreferredTrackTransform = true
        generator.maximumSize = CGSize(width: 1080,height: 900)
        let slack = min(0.021,0.48/max(1,clip.track.fps))
        generator.requestedTimeToleranceBefore = CMTime(seconds: slack,preferredTimescale:60000)
        generator.requestedTimeToleranceAfter = generator.requestedTimeToleranceBefore
        let requested = Set(poses.map(\.tMs)).sorted().map {
            CMTime(seconds:start+Double($0)/1000,preferredTimescale:60000)
        }
        for await result in generator.images(for:requested) {
            try Task.checkCancellation()
            guard case let .success(requestedTime: target, image: image, actualTime: actual) = result,
                  actual.isNumeric, abs(actual.seconds-target.seconds) <= slack+0.001 else { continue }
            images[Int(((target.seconds-start)*1000).rounded())] = (image,actual.seconds-start)
        }
        }
        var samples = [Int:Sample]()
        var bounds = CGRect.null
        for offset in offsets {
            guard let pose = clip.at(offset), let (image,at) = images[pose.tMs] else { continue }
            samples[offset] = Sample(image:image,pose:pose,error:Int((at*1000).rounded())-clip.anchor-offset)
            for p in pose.visible.values where (0...1).contains(p.x) && (0...1).contains(p.y) {
                bounds = bounds.union(CGRect(x:p.x,y:p.y,width:0.001,height:0.001))
            }
        }
        guard samples[0] != nil else { throw PracticeError.clip }
        let full = CGRect(x:0,y:0,width:1,height:1)
        let crop = bounds.isNull || bounds.height < 0.08 ? full :
            bounds.insetBy(dx:-max(0.025,bounds.width*0.23),dy:-bounds.height*0.115).intersection(full)
        return Self(frames:samples,crop:crop)
    }
}

private struct ReleasePane: View {
    let name: String
    let sample: ReleaseStrip.Sample
    let crop: CGRect
    let tint: Color
    let bones: Bool
    let side: ShootingSide?
    let angle: Double?

    var body: some View {
        Canvas { ctx, size in
            let image = sample.image
            let w = Double(image.width), h = Double(image.height)
            let factor = min(size.width/(w*crop.width),size.height/(h*crop.height))
            let box = CGRect(x:size.width/2-w*factor*crop.midX,y:size.height/2-h*factor*crop.midY,
                             width:w*factor,height:h*factor)
            ctx.draw(Image(decorative:image,scale:1),in:box)
            guard bones else { return }
            let pts = sample.pose.visible.mapValues {
                CGPoint(x:box.minX + $0.x*box.width, y:box.minY + $0.y*box.height)
            }
            func bone(_ from: String, _ to: String) {
                guard let a = pts[from], let b = pts[to] else { return }
                var path = Path()
                path.move(to:a)
                path.addLine(to:b)
                ctx.stroke(path,with:.color(.black.opacity(0.6)),style:StrokeStyle(lineWidth:4,lineCap:.round))
                ctx.stroke(path,with:.color(tint),style:StrokeStyle(lineWidth:2.3,lineCap:.round))
                for p in [a,b] {
                    ctx.fill(Path(ellipseIn:CGRect(x:p.x-2.2,y:p.y-2.2,width:4.4,height:4.4)),with:.color(.white))
                }
            }
            for s in ["left_","right_"] {
                for (a,b) in [("wrist","elbow"),("elbow","shoulder"),("shoulder","hip"),("hip","knee"),("knee","ankle")] {
                    bone(s+a,s+b)
                }
            }
            bone("left_hip","right_hip")
            bone("left_shoulder","right_shoulder")
            guard let key = side?.key, let angle, let p = pts[key+"_elbow"],
                  let a = pts[key+"_shoulder"], let b = pts[key+"_wrist"] else { return }
            let first = atan2(a.y-p.y,a.x-p.x), last = atan2(b.y-p.y,b.x-p.x)
            let delta = atan2(sin(last-first),cos(last-first))
            var arc = Path()
            arc.addArc(center:p,radius:15,startAngle:.radians(first),endAngle:.radians(first+delta),clockwise:delta < 0)
            ctx.stroke(arc,with:.color(.black.opacity(0.7)),lineWidth:5)
            ctx.stroke(arc,with:.color(tint),lineWidth:2.5)
            let x = min(size.width-26,max(26,p.x+(p.x < size.width/2 ? -36 : 36)))
            let y = min(size.height-24,max(48,p.y+22))
            ctx.fill(Path(roundedRect:CGRect(x:x-23,y:y-11,width:46,height:22),cornerRadius:7),with:.color(.black.opacity(0.86)))
            ctx.draw(Text("\(Int(angle.rounded()))°").font(.caption.bold()).foregroundStyle(tint),at: .init(x:x,y:y))
        }
        .background(Color.black)
        .overlay(alignment:.topLeading) {
            Text(appText(name)).font(.caption.bold()).foregroundStyle(tint).padding(.horizontal,9).padding(.vertical,5)
                .background(.black.opacity(0.79),in:Capsule()).padding(7)
        }.clipShape(RoundedRectangle(cornerRadius:15))
            .accessibilityElement().accessibilityLabel(name + " · release comparison")
    }
}

struct ReleaseReplay: View {
    let url: URL
    let start: Double
    let track: PlayerTrack
    let coach: ShotCoach
    let film: ReferenceFilm
    let side: ShootingSide
    let source: ShotCoach.Source
    var report: Report?
    @Environment(\.dismiss) private var dismiss
    @Environment(\.accessibilityReduceMotion) private var reduce
    @State private var a: ReleaseStrip?
    @State private var b: ReleaseStrip?
    @State private var steps = [Int]()
    @State private var offset = 0
    @State private var task: Task<Void,Never>?
    @State private var failed = false
    @State private var bones = true
    @State private var rate = 0.33
    @State private var retry = 0
    @State private var waitingToPlay = true
    @Environment(\.scenePhase) private var phase

    private var anchor: Int? {
        if let report { return report.release.flatMap { $0.censored ? nil : $0.anchorMs } }
        return coach.release
    }
    private var reference: Int? { film.anchor("release").map { Int(($0*1000).rounded()) } }
    private var mine: ReleaseAngles? {
        if let report { return .from(report,reference:false) }
        guard source == .coreML, let anchor else { return nil }
        return ReleaseAngles(track: track,time: anchor,side:side)
    }
    private var sample: ReleaseAngles? {
        if let report { return .from(report,reference:true) }
        return film.releaseAngles
    }
    private var frozen: Bool { offset == 0 && task == nil }

    private func stop() { task?.cancel(); task = nil }
    private func startWhenReady() {
        guard waitingToPlay, !reduce, phase == .active, !steps.isEmpty else { return }
        waitingToPlay = false
        play()
    }
    private func play() {
        if task != nil { stop(); return }
        let begin = offset < 0 ? offset : (steps.first ?? 0)
        guard begin < 0 else { return }
        offset = begin
        task = Task { @MainActor in
            let clock = ContinuousClock()
            let now = clock.now
            for step in steps where step > begin && step <= 0 {
                do { try await clock.sleep(until:now.advanced(by:.seconds(Double(step-begin)/1000/rate))) }
                catch { return }
                guard !Task.isCancelled else { return }
                offset = step
            }
            task = nil
        }
    }
    private func load() async {
        guard let anchor, let reference,
              let timeline = ReleaseTimeline(.init(track:track,anchor:anchor),.init(track:film.track,anchor:reference))
        else { failed = true; return }
        do {
            async let user = ReleaseStrip.read(url,start:start,clip:timeline.a,offsets:timeline.offsets)
            async let other = ReleaseStrip.read(film.url,start:0,clip:timeline.b,offsets:timeline.offsets)
            let (left,right) = try await (user,other)
            try Task.checkCancellation()
            steps = timeline.offsets.filter { left.frames[$0] != nil && right.frames[$0] != nil }
            a = left
            b = right
            startWhenReady()
        } catch { if !Task.isCancelled { failed = true } }
    }

    var body: some View {
        NavigationStack {
            GeometryReader { space in
                let wide = space.size.width > 670
                let layout = wide ? AnyLayout(HStackLayout(spacing:18)) : AnyLayout(VStackLayout(spacing:12))
                ScrollView {
                    if let a, let b, let left = a.frames[offset], let right = b.frames[offset] {
                        let aligned = frozen && abs(left.error) <= 22 && abs(right.error) <= 22
                        let me = aligned ? mine : nil, ref = aligned ? sample : nil
                        let x = anchor.flatMap { me?.matchingSide(track,time:$0) }
                        let y = reference.flatMap { ref?.matchingSide(film.track,time:$0) }
                        let valid = x != nil && y != nil
                        layout {
                            VStack(spacing:7) {
                                HStack(spacing:5) {
                                    ReleasePane(name:"You",sample:left,crop:a.crop,tint:.mintCourt,bones:bones,
                                                side:x,angle:valid ? me?.elbow : nil)
                                    ReleasePane(name:"Curry v3",sample:right,crop:b.crop,tint:.orangeCourt,bones:bones,
                                                side:y,angle:valid ? ref?.elbow : nil)
                                }.frame(height: wide ? max(184,space.size.height-160) : min(390,space.size.height*0.44))
                                controls
                                Text(String(format:appText("Frame offsets · You %+d ms   Curry %+d ms"),left.error,right.error))
                                    .font(.caption2.monospacedDigit()).foregroundStyle(.secondary)
                            }.frame(maxWidth:.infinity)
                            VStack(alignment:.leading,spacing:10) {
                                if frozen {
                                    Label("Release · frozen", systemImage:"scope").font(.headline)
                                    if valid, let me, let ref {
                                        AngleComparison(yours:me,sample:ref,name:"Curry v3")
                                    } else {
                                        Text("Visual check only. Need matching detectors and two clear side views.").font(.footnote)
                                    }
                                    if let item = report?.feedback.first {
                                        Text(appText(item.message)).font(.footnote)
                                        Text(appText(item.cue)).foregroundStyle(Color.mintCourt)
                                    } else if let cue = coach.checks.first(where: { $0.level == .review }) {
                                        Text(appText(cue.message)).font(.footnote)
                                        Text(appText(cue.drill)).foregroundStyle(Color.mintCourt)
                                    } else {
                                        Text("Repeat five shots from this camera position and check your follow-through.")
                                    }
                                } else {
                                    Text("Both shots stop at release.").font(.headline)
                                }
                                Text("Single reference · Source speed unverified. Angles are 2D estimates.")
                                    .font(.caption).foregroundStyle(.secondary)
                            }.font(.subheadline).padding(14).frame(maxWidth:.infinity,alignment:.leading)
                                .background(Color.slate,in: RoundedRectangle(cornerRadius:16))
                                .frame(width:wide ? min(340,space.size.width*0.4) : nil)
                        }
                    } else if failed {
                        ContentUnavailableView("Release unavailable",systemImage:"film",
                            description: Text("Check the recording, reference clip and release landmarks."))
                        Button("Try again") { failed = false; retry += 1 }.frame(minHeight:44)
                    } else {
                        ProgressView("Aligning release frames…").frame(maxWidth:.infinity,minHeight:230)
                    }
                }.padding(.horizontal,12)
            }
            .navigationTitle("Release replay").navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement:.cancellationAction) { Button("Done") { stop(); dismiss() } }
                ToolbarItem(placement:.primaryAction) {
                    Button { bones.toggle() } label: { Image(systemName:"figure.basketball") }
                        .accessibilityLabel(bones ? "Hide skeletons" : "Show skeletons")
                        .foregroundStyle(bones ? Color.mintCourt : .secondary)
                }
            }
        }
        .preferredColorScheme(.dark).tint(Color.mintCourt)
        .task(id:retry) { await load() }
        .onChange(of:phase) { _,new in if new == .active { startWhenReady() } else { stop() } }
        .onDisappear { stop() }
    }

    private var controls: some View {
        VStack(spacing:0) {
            if steps.count > 1 {
                Slider(value:Binding(get:{ Double(offset) },set:{ ms in
                    stop()
                    offset = steps.min { abs(Double($0)-ms) < abs(Double($1)-ms) } ?? 0
                }),in:Double(steps.first!)...Double(steps.last!)).accessibilityLabel("Offset from release")
            }
            HStack(spacing:6) {
                Button(action:play) { Image(systemName:task == nil ? "play.fill" : "pause.fill")
                        .frame(width:44,height:44) }.accessibilityLabel(task == nil ? "Sync replay" : "Pause")
                    .disabled((steps.first ?? 0) >= 0)
                Button(rate < 0.4 ? "⅓×" : rate < 1 ? "½×" : "1×") {
                    stop();rate = rate < 0.4 ? 0.5 : rate < 1 ? 1 : 0.33
                }.frame(minWidth:44,minHeight:44)
                Spacer()
                Text(String(format:"%+d ms",offset)).font(.caption.monospacedDigit())
                Button("Freeze",systemImage:"scope") { stop(); offset = 0 }
                    .frame(minHeight:44).font(.subheadline.bold()).accessibilityIdentifier("freezeRelease")
            }
        }
    }
}

struct ReleaseButton: View {
    let url: URL
    let start: Double
    let track: PlayerTrack
    let coach: ShotCoach
    let film: ReferenceFilm
    let side: ShootingSide
    let source: ShotCoach.Source
    var report: Report?
    let pause: () -> Void
    @State private var presented = false
    var body: some View {
        Button {
            pause()
            presented = true
        } label: {
            Label("Sync replay · Freeze at release",systemImage:"play.circle.fill")
                .font(.subheadline.bold()).frame(maxWidth:.infinity,minHeight:46)
                .background(Color.mintCourt,in:RoundedRectangle(cornerRadius:14)).foregroundStyle(.black)
        }.accessibilityIdentifier("syncCurryReplay")
            .sheet(isPresented:$presented) {
                ReleaseReplay(url:url,start:start,track:track,coach:coach,film:film,side:side,source:source,report:report)
            }
    }
}
