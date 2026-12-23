import AVFoundation
import SwiftUI

/// Keep the schematic reference and the recorded Vision frame on separate clocks.
/// The movie, hand detail and release gauge always use the recorded view.
struct SpatialReview: View {
    let source: URL
    let start: Double
    let track: PlayerTrack
    let anchor: Int
    let estimated: Bool
    let tempo: Int?
    @AppStorage("shootingSide") private var shootingSide = ShootingSide.right
    let playback: Playback
    var film: ReferenceFilm? = nil
    var court: CourtCalibration? = nil
    var attempt: Attempt? = nil
    @AppStorage("playerHeightCM") private var heightCM = 0
    @AppStorage("basketHeightCM") private var hoopCM = 305
    @State private var editingScale = false
    @State private var guide: FormGuide?
    @State private var display = 0

    @Environment(\.dismiss) private var dismiss
    @State private var shot: SpatialShot?
    @State private var index = 0
    @State private var failure: String?
    @State private var playing = false
    @State private var expandedHand = false
    @State private var retry = 0
    @State private var readings: ReleaseReadings?

    var body: some View {
        NavigationStack {
            VStack(spacing: 6) {
                if let guide {
                    Picker("Motion source", selection: $display) {
                        if guide.isPersonal { Text("My tuning").tag(0) }
                        Text("Curry v3").tag(1)
                        Text("Captured").tag(2)
                    }.pickerStyle(.segmented).padding(.horizontal)
                        .onChange(of: display) { playing = false }
                }
                if let guide, display != 2 {
                    GuidePlayer(guide:guide, tuned:display == 0)
                } else if let shot, shot.frames.indices.contains(index) {
                    ScrollView {
                        VStack(spacing: 12) {
                            let atRelease = index == shot.closest && abs(shot.frames[index].ms-anchor) <= 45
                            OrbitView(frame: shot.frames[index], readings: atRelease ? readings : nil)
                                .frame(minHeight: 300, idealHeight: 380, maxHeight: 430)
                            scrubber(shot)
                            if let readings {
                                ReleaseLegend(readings: readings)
                            } else if !estimated {
                                Text("No reliable release frame. Ball and jump measurements are unavailable.")
                                    .font(.footnote).foregroundStyle(.secondary)
                            }
                            let layout = expandedHand ? AnyLayout(VStackLayout(spacing: 8)) : AnyLayout(HStackLayout(spacing: 14))
                            layout {
                                Button {
                                    playing = false
                                    expandedHand.toggle()
                                } label: {
                                    HandDetail(source: source, start: start, frame: shot.frames[index])
                                        .frame(width: expandedHand ? nil : 133, height: expandedHand ? 240 : 112)
                                        .overlay(alignment: .bottomTrailing) {
                                            Image(systemName: expandedHand ? "arrow.down.right.and.arrow.up.left" : "arrow.up.left.and.arrow.down.right")
                                                .font(.caption.bold()).padding(7).background(.black.opacity(0.55), in: Circle()).padding(5)
                                        }
                                }.buttonStyle(.plain)
                                    .accessibilityLabel(expandedHand ? "Shrink hand detail" : "Enlarge hand detail")
                                VStack(alignment: .leading, spacing: 5) {
                                    Text("Hands · original view").font(.subheadline.bold())
                                    Text(shot.frames[index].palms.isEmpty ?
                                         "No reliable palm landmarks in this frame." :
                                         "Dots show detected landmarks. Arrows point from wrist to middle knuckle in the image.")
                                        .foregroundStyle(.secondary).font(.footnote)
                                    HStack {
                                        ForEach(ShootingSide.allCases, id: \.key) { side in
                                            if let v = shot.frames[index].palms[side.key] {
                                                Text(appText(side.rawValue)).font(.caption)
                                                Image(systemName: "arrow.right")
                                                    .rotationEffect(.radians(atan2(v.y,v.x)))
                                                    .foregroundStyle(Color.mintCourt)
                                            }
                                        }
                                    }
                                    let marked = shot.frames.indices.filter { !(shot.frames[$0].handPoints ?? [:]).isEmpty }
                                    if let next = marked.first(where: { $0 > index }) ?? marked.first {
                                        Button(marked.count == 1 ? "Show hand points" : "Next hand frame") {
                                            playing = false
                                            index = next
                                            expandedHand = true
                                        }.font(.footnote.bold()).frame(minHeight: 44)
                                    }
                                }.frame(maxWidth: .infinity, alignment: .leading)
                            }
                            Text("Depth and joint angles are estimates from one camera. Body contours are illustrative. Only detected frames are shown. Rotation never changes your score.")
                                .foregroundStyle(.secondary).font(.footnote)
                        }.padding().frame(maxWidth: 720)
                    }
                    .task(id: playing) {
                        guard playing else { return }
                        if index == shot.frames.count-1 { index = 0 }
                        while !Task.isCancelled && index < shot.frames.count-1 {
                            let delay = shot.frames[index+1].ms - shot.frames[index].ms
                            do { try await Task.sleep(for: .milliseconds(max(1,delay)*3)) }
                            catch { return }
                            guard !Task.isCancelled, playing else { return }
                            index += 1
                        }
                        playing = false
                    }
                } else if let failure {
                    ScrollView {
                        if let readings { ReleaseLegend(readings:readings).padding() }
                        ContentUnavailableView {
                            Label("3D unavailable", systemImage: "figure.stand")
                        } description: {
                            Text(appText(failure))
                        } actions: {
                            Button("Retry") { self.failure = nil; retry += 1 }
                        }
                    }
                } else {
                    ProgressView("Finding joints on this device…")
                }
            }
            .navigationTitle("3D form").navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement:.topBarLeading) {
                    Button(heightCM == 0 ? "Set height" : "Scale", systemImage:"ruler") {
                        playing = false
                        editingScale = true
                    }.labelStyle(.titleAndIcon).accessibilityIdentifier("calibrateRelease")
                }
                ToolbarItem(placement:.confirmationAction) { Button("Done") { dismiss() } }
            }
            .sheet(isPresented:$editingScale) {
                ScaleEditor(player:heightCM, hoop:hoopCM, hasCourt:court != nil && attempt?.basket != nil) { h,b in
                    heightCM = h
                    hoopCM = b
                    applyScale(readings, height:h, basket:b)
                }
            }
            .task(id: retry) {
                guard shot == nil else { return }
                do {
                    if estimated {
                        let measured = try await ReleaseReadings.measure(movie:source,start:start,track:track,
                            anchor:anchor,tempo:tempo,side:shootingSide)
                        try Task.checkCancellation()
                        applyScale(measured, height:heightCM, basket:hoopCM)
                    }
                    let result = try await SpatialShot.extract(source, start:start, track:track, anchor:anchor)
                    try Task.checkCancellation()
                    index = result.closest ?? 0
                    shot = result
                } catch {
                    if !Task.isCancelled { failure = error.localizedDescription }
                }
            }
            .onDisappear {
                playing = false
                if (guide == nil || display == 2), let shot, shot.frames.indices.contains(index) {
                    playback.seek(to: start + Double(shot.frames[index].ms)/1000)
                }
            }
        }.preferredColorScheme(.dark).tint(Color.mintCourt)
    }

    private func applyScale(_ raw: ReleaseReadings?, height: Int, basket: Int) {
        let time = attempt.map { $0.seconds-start-Double(anchor)/1000 }
        readings = raw?.calibrated(map:court, rim:attempt?.basket, heightCM:height, hoopCM:basket, contact:time)
        guard let reference = film?.releaseAngles != nil ? film : ReferenceFilm.local,
              let model = FormGuide(reference:reference, readings:readings, tempo:tempo, side:shootingSide) else { return }
        if guide == nil { display = model.isPersonal ? 0 : 1 }
        guide = model
    }

    private func scrubber(_ shot: SpatialShot) -> some View {
        VStack(spacing: 3) {
            HStack {
                Button {
                    playing.toggle()
                } label: {
                    Image(systemName: playing ? "pause.fill" : "play.fill").frame(width: 44, height: 44)
                }.disabled(shot.frames.count < 2).accessibilityLabel(playing ? "Pause" : "Play slowly")
                Slider(value: Binding(get: { Double(index) }, set: { playing = false; index = Int($0) }),
                       in: 0...Double(max(1, shot.frames.count-1)), step: 1)
                    .disabled(shot.frames.count < 2)
                    .accessibilityLabel("Pose frame")
                Text(String(format: "%+d ms", shot.frames[index].ms-shot.anchor))
                    .font(.footnote.monospacedDigit()).frame(minWidth: 68)
            }
            HStack {
                Button("Previous", systemImage: "backward.frame") {
                    playing = false; index = max(0, index-1)
                }.labelStyle(.iconOnly).frame(width: 44, height: 44).disabled(index == 0)
                Spacer()
                Button(estimated ? "Nearest release" : "Selected frame", systemImage: "scope") {
                    playing = false; index = shot.closest ?? 0
                }.font(.subheadline.weight(.semibold)).frame(minHeight: 44)
                Spacer()
                Button("Next", systemImage: "forward.frame") {
                    playing = false; index = min(shot.frames.count-1,index+1)
                }.labelStyle(.iconOnly).frame(width: 44, height: 44).disabled(index == shot.frames.count-1)
            }
        }
    }
}

private struct GuidePlayer: View {
    let guide: FormGuide
    let tuned: Bool
    @State private var sampleIndex: Int

    init(guide:FormGuide, tuned:Bool) {
        self.guide = guide
        self.tuned = tuned
        _sampleIndex = State(initialValue:guide.base.firstIndex { $0.dt == 0 } ?? 0)
    }
    @State private var playing = false
    @Environment(\.scenePhase) private var phase
    private var frames: [FormGuide.Sample] { tuned ? guide.tuned : guide.base }
    private var zero: Int { frames.firstIndex { $0.dt == 0 } ?? 0 }

    var body: some View {
        let sample = frames[sampleIndex]
        ScrollView {
            VStack(spacing: 12) {
                OrbitView(frame:sample.pose, readings:tuned && sample.dt == 0 ? guide.readings : nil, sample:sample)
                    .frame(height:380)
                HStack {
                    Button {
                        if !playing && (sampleIndex == zero || sampleIndex == frames.count-1) { sampleIndex = 0 }
                        playing.toggle()
                    } label: {
                        Image(systemName:playing ? "pause.fill" : "play.fill").frame(width:44,height:44)
                    }.accessibilityLabel(playing ? "Pause" : "Slow replay").accessibilityIdentifier("guidePlay")
                    Slider(value: Binding(get:{Double(sampleIndex)}, set:{playing = false; sampleIndex = Int($0)}),
                           in:0...Double(frames.count-1),step:1)
                        .accessibilityLabel("Motion phase")
                    Button("Release",systemImage:"scope") { playing = false; sampleIndex = zero }
                        .labelStyle(.iconOnly).frame(width:44,height:44)
                }
                HStack {
                    Text(tuned ? "My shot · captured values" : "Reference · one shot").font(.subheadline.bold())
                    Spacer()
                    Text(sample.dt == 0 ? "Release" : String(format:"%+d ms",sample.dt))
                        .font(.footnote.monospacedDigit()).foregroundStyle(Color.mintCourt)
                }
                if tuned {
                    let r = guide.readings
                    LazyVGrid(columns:[GridItem(.flexible()),GridItem(.flexible())],spacing:8) {
                        cell("Vertical · peak",r?.verticalLabel)
                        cell("Release time",guide.tempo.map { "\($0) ms" })
                        cell(r?.angleTitle ?? "Release angle",r?.angleLabel)
                        cell("Release speed",r?.speedLabel)
                    }
                    Text(appText(r?.scaleNote ?? "No release measurements.")).font(.caption).foregroundStyle(.secondary)
                }
                Text("Curry v3 supplies the pose. Only timing, whole-body rise and the ball change. The guide uses a 400 ms practice clock when timing is missing. Reference speed is unverified. Open Captured to check your own joints.")
                    .font(.footnote).foregroundStyle(.secondary)
            }.padding(.horizontal,16).padding(.vertical,8).frame(maxWidth:720)
        }
        .onChange(of:tuned) { playing = false }
        .onChange(of:phase) { if phase != .active { playing = false } }
        .task(id:playing) {
            guard playing else { return }
            let clock = ContinuousClock()
            let start = clock.now, first = sampleIndex
            for i in (first+1)..<frames.count {
                let delay = (frames[i].dt-frames[first].dt)*4
                do { try await clock.sleep(until:start.advanced(by:.milliseconds(delay))) }
                catch { return }
                guard !Task.isCancelled, playing else { return }
                sampleIndex = i
            }
            playing = false
        }
    }

    private func cell(_ title: String, _ value: String?) -> some View {
        VStack(alignment:.leading,spacing:4) {
            Text(appText(title)).foregroundStyle(.secondary).font(.caption)
            Text(value ?? "—").font(.system(.title3).weight(.semibold)).monospacedDigit()
                .foregroundStyle(value == nil ? Color.secondary : Color.mintCourt)
        }.frame(maxWidth:.infinity,alignment:.leading)
            .padding(.horizontal,13).padding(.vertical,10)
            .background(Color.slate,in:RoundedRectangle(cornerRadius:14))
    }
}

private struct HandDetail: View {
    let source: URL
    let start: Double
    let frame: SpatialShot.Frame
    @State private var detail: CGImage?

    var body: some View {
        ZStack {
            Color.slate
            if let detail {
                Image(decorative: detail, scale: 1).resizable().scaledToFit()
                    .overlay {
                        Canvas { context, size in
                            for (key, points) in frame.handPoints ?? [:] {
                                let color: Color = key == "right" ? .orangeCourt : .mintCourt
                                let xy = points.mapValues { CGPoint(x: $0.x*size.width,y: $0.y*size.height) }
                                if let wrist = xy["wrist"], let knuckle = xy["knuckle"] {
                                    var axis = Path()
                                    axis.addLines([wrist,knuckle])
                                    context.stroke(axis, with:.color(color), lineWidth:1.5)
                                }
                                for p in xy.values {
                                    let spot = Path(ellipseIn:CGRect(x:p.x-2,y:p.y-2,width:4,height:4))
                                    context.fill(spot, with:.color(color))
                                    context.stroke(spot, with:.color(.black), lineWidth:0.7)
                                }
                            }
                        }
                    }
            } else {
                Image(systemName: "hand.raised.slash").foregroundStyle(.secondary)
            }
        }
        .clipShape(RoundedRectangle(cornerRadius: 12))
        .task(id: frame.ms) {
            detail = nil
            guard let area = frame.handCrop else { return }
            let generator = AVAssetImageGenerator(asset: AVURLAsset(url: source))
            generator.appliesPreferredTrackTransform = true
            generator.requestedTimeToleranceBefore = .zero
            generator.requestedTimeToleranceAfter = .zero
            let t = CMTime(seconds: start+(Double(frame.ms)+1)/1000, preferredTimescale: 60000)
            guard let still = try? await generator.image(at: t), !Task.isCancelled,
                  abs((still.actualTime.seconds-start)*1000 - Double(frame.ms)) <= 1.5 else { return }
            let pixel = area.applying(.init(scaleX: Double(still.image.width), y: Double(still.image.height)))
            detail = still.image.cropping(to: pixel.integral)
        }
    }
}

private extension ReleaseReadings {
    var verticalLabel: String? { metric?.verticalCM.map { String(format:"%.1f cm",$0) } }
    var speedLabel: String? { metric?.speedMPS.map { String(format:"%.1f m/s",$0) } }
    var angleLabel: String? { (metric?.angle ?? flight?.angle).map { String(format:"%.0f°",$0) } }
    var angleTitle: String { metric?.angle == nil ? "Image angle" : "Release angle" }
    var scaleNote: String {
        switch metric?.issue {
        case "height": "Tap the ruler to set your height and check the rim height."
        case "court": "Calibrate the court in a fixed-camera drill to measure height and speed."
        case "stance": "Keep both feet and shoulders visible before and during takeoff."
        case "geometry": "Check the court lines, camera position and heights. The scales disagree."
        case "ankles": "Both ankles must show a clear rise and fall to measure vertical."
        case "ball": "No continuous ball track leaving the wrist."
        case "plane": "Speed unavailable. The camera angle or ball path is inconclusive."
        case "tempo": "The start of the wrist lift is unclear."
        default: "Single-camera estimates. Vertical is peak ankle rise. Speed and angle use the initial flight toward the hoop."
        }
    }
}

private struct ScaleEditor: View {
    @Environment(\.dismiss) private var dismiss
    @State private var height: String
    @State private var basket: String
    let hasCourt: Bool
    let save: (Int,Int) -> Void

    init(player: Int, hoop: Int, hasCourt: Bool, save: @escaping (Int,Int) -> Void) {
        _height = State(initialValue:player == 0 ? "" : String(player))
        _basket = State(initialValue:String(hoop))
        self.hasCourt = hasCourt
        self.save = save
    }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    LabeledContent("Your height") {
                        TextField("90–250", text:$height).accessibilityLabel("Your height in centimeters")
                        Text("cm")
                    }
                    LabeledContent("Rim height") {
                        TextField("150–350", text:$basket).accessibilityLabel("Rim height in centimeters")
                        Text("cm")
                    }
                } footer: {
                    Text("Saved on this device for future reviews. The default rim height is 305 cm. Update it when changing courts.")
                }
                Section {
                    Label(hasCourt ? "Court and rim recorded" : "Court calibration required",
                          systemImage:hasCourt ? "checkmark.circle" : "viewfinder")
                    Text("Use a fixed camera and align all four lane corners. Vertical estimates the peak rise of both ankles. The ball is assumed to travel in a vertical plane toward the rim.")
                        .font(.footnote).foregroundStyle(.secondary)
                }
            }
            .keyboardType(.numberPad).multilineTextAlignment(.trailing)
            .navigationTitle("Measurement scale").navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement:.cancellationAction) { Button("Cancel") { dismiss() } }
                ToolbarItem(placement:.confirmationAction) {
                    Button("Save") {
                        if let h = Int(height), let b = Int(basket) { save(h,b); dismiss() }
                    }.disabled(!(90...250).contains(Int(height) ?? 0) || !(150...350).contains(Int(basket) ?? 0))
                }
            }
        }
    }
}

private struct ReleaseLegend: View {
    let readings: ReleaseReadings

    var body: some View {
        VStack(alignment: .leading, spacing: 9) {
            HStack {
                Label("At release", systemImage: "scope").font(.subheadline.bold())
                Spacer()
                if let tempo = readings.tempo {
                    Text("Lift \(tempo) ms").font(.caption.monospacedDigit())
                }
            }
            LabeledContent(appText(readings.angleTitle), value:readings.angleLabel ?? "—")
            LabeledContent("Release speed", value:readings.speedLabel ?? "—")
            LabeledContent("Vertical · peak", value:readings.verticalLabel ?? "—")
            Text(appText(readings.scaleNote)).font(.caption).foregroundStyle(.secondary)
        }.font(.subheadline.monospacedDigit()).padding(14)
            .background(Color.slate, in: RoundedRectangle(cornerRadius: 16))
    }
}

struct OrbitView: View {
    let frame: SpatialShot.Frame
    var readings: ReleaseReadings? = nil
    var sample: FormGuide.Sample? = nil
    @State private var labels = true
    @AppStorage("shootingSide") private var side = ShootingSide.right
    @State private var yaw = 0.0
    @State private var pitch = 0.08
    @State private var zoom = 1.0
    @State private var focusHand = false
    @State private var otherSide = false
    @GestureState private var drag = CGSize.zero
    @GestureState private var magnify = 1.0
    private var heading: Double { yaw + drag.width*0.014 + (sample != nil && !focusHand ? (side == .right ? 0.61 : -0.61) : 0) }
    private var elevation: Double { max(-0.75, min(0.75,pitch-drag.height*0.009)) }
    private var scale: Double { min(2.2,max(0.8,zoom*magnify)) }
    private var degrees: Int { (Int((heading*180 / .pi).rounded()) % 360 + 360) % 360 }
    private var inspected: ShootingSide {
        otherSide ? (side == .right ? .left : .right) : side
    }

    private func readout(_ a: String, _ b: String, _ c: String) -> String {
        let key = inspected.key
        return frame.angle(key+a,key+b,key+c).map { "\($0)°" } ?? "–"
    }

    var body: some View {
        VStack(spacing: 2) {
            HStack(spacing: 0) {
                VStack(alignment: .leading, spacing: 3) {
                    Text("\(degrees)°  ·  \(appText(inspected.rawValue)) side")
                        .font(.subheadline.bold()).foregroundStyle(Color.orangeCourt)
                    Text(sample == nil ? appText("3D elbow") + " " + readout("Shoulder","Elbow","Wrist") + "   " + appText("Knee") + " " + readout("Hip","Knee","Ankle") : appText("Curry v3 · Illustration"))
                        .font(.caption)
                }.monospacedDigit().lineLimit(2).minimumScaleFactor(0.85)
                Spacer(minLength: 0)
                Button("Reset", systemImage: "arrow.counterclockwise") {
                    yaw = 0; pitch = 0.08; zoom = 1; otherSide = false; focusHand = false
                }.frame(width: 44, height: 44)
                Button("Inspect opposite side", systemImage: "arrow.left.arrow.right") {
                    otherSide.toggle()
                }.frame(width: 44, height: 44)
                Button(focusHand ? "Full body" : "Hand close-up",
                       systemImage: focusHand ? "figure.stand" : "hand.raised") {
                    focusHand.toggle()
                    if sample != nil {
                        yaw = focusHand ? 1.22 : 0
                        pitch = focusHand ? 0.35 : 0.08
                    } else if focusHand { yaw = 0; pitch = 0.08 }
                    zoom = 1
                }.frame(width: 44, height: 44)
            }
            .labelStyle(.iconOnly)
            .padding(.horizontal, 12).padding(.top, 6)
            stage.clipped()
                .overlay(alignment: .bottomTrailing) {
                    if readings != nil && !focusHand {
                        Button {
                            labels.toggle()
                        } label: {
                            Image(systemName: labels ? "tag.fill" : "tag")
                                .frame(width: 44, height: 44).background(.ultraThinMaterial, in: Circle())
                        }.accessibilityLabel(labels ? "Hide release labels" : "Show release labels")
                            .padding(.trailing, 6)
                    }
                }
            Text(focusHand && (frame.joints[inspected.key+"Wrist"] == nil || frame.joints[inspected.key+"Elbow"] == nil)
                 ? "Hand unavailable in this frame" : "Illustrative hands · Check the film for finger position")
                .font(.caption).foregroundStyle(.secondary).multilineTextAlignment(.center)
                .padding(.horizontal, 12).padding(.vertical, 8)
        }
        .background(RadialGradient(colors: [Color(white: 0.16), Color(white: 0.065)],
                                   center: .center, startRadius: 1, endRadius: 230))
        .clipShape(RoundedRectangle(cornerRadius: 18))
    }

    private var stage: some View {
        Canvas { context, size in
            draw(&context, size: size)
        }
        .contentShape(.rect)
        .gesture(DragGesture(minimumDistance: 2)
            .updating($drag) { value, state, _ in state = value.translation }
            .onEnded { value in
                yaw += value.translation.width*0.014
                pitch = min(0.75, max(-0.75, pitch-value.translation.height*0.009))
            })
        .simultaneousGesture(MagnifyGesture()
            .updating($magnify) { value, state, _ in state = value.magnification }
            .onEnded { value in zoom = min(2.2, max(0.8,zoom*value.magnification)) })
        .accessibilityElement()
        .accessibilityLabel("3D pose. Rotate the view.")
        .accessibilityValue("\(degrees) degrees")
        .accessibilityAdjustableAction { direction in yaw += direction == .increment ? .pi/8 : -.pi/8 }
    }

    private func draw(_ context: inout GraphicsContext, size: CGSize) {
        let theta = heading, phi = elevation
        let points = frame.joints.mapValues { $0.rotated(yaw: theta, pitch: phi) }
        let side = inspected.key
        let anchor = focusHand && points[side+"Elbow"] != nil ? points[side+"Wrist"] : nil
        let fit = points.reduce(min(size.height*0.355, size.width*0.48)) { limit, item in
            let p = item.value, pad = item.key.hasSuffix("Wrist") ? 0.21 : 0.085
            return min(limit, min(size.width*0.47/(abs(p.x)+pad),size.height*0.44/(abs(p.y)+pad))*max(2,5-p.z)/5)
        }
        let body = sample == nil ? fit : min(size.width*0.36, size.height*0.335)
        let factor = (anchor.map { min(size.width, size.height)*1.65*max(2,5-$0.z)/5 } ?? body)*scale
        let delta = anchor.map { factor*5/max(2,5-$0.z) } ?? 0
        let center = CGPoint(x: size.width/2-delta*(anchor?.x ?? 0), y: size.height*(sample == nil ? 0.526 : 0.59)+delta*(anchor?.y ?? 0))
        typealias V = PoseSurface.V
        func project(_ point: V) -> CGPoint {
            let f = factor * 5 / max(2, 5-point.z)
            return .init(x: center.x+f*point.x, y: center.y-f*point.y)
        }
        let focus = inspected.key
        func pigment(_ key: String, _ light: Double) -> Color {
            let rgb: V
            if key.hasPrefix(focus) { rgb = V(1,0.46,0.16) }
            else if key.hasPrefix("left") || key.hasPrefix("right") { rgb = V(0.22,0.83,0.75) }
            else { rgb = V(0.76,0.83,0.94) }
            let c = rgb*min(1,light) + V(repeating: max(0, light-1)*0.88)
            return Color(red: min(1,c.x), green: min(1,c.y), blue: min(1,c.z))
        }
        let joints = points.mapValues { V($0.x,$0.y,$0.z) }
        func rotateGuide(_ v: V) -> V {
            let q = SpatialShot.Point(x:v.x,y:v.y,z:v.z).rotated(yaw:theta,pitch:phi)
            return V(q.x,q.y,q.z)
        }
        let base = sample == nil ? [joints["leftAnkle"],joints["rightAnkle"]].compactMap({ $0.map(project)?.y }).max() :
            project(rotateGuide(V(0,FormGuide.ground-0.065,0))).y
        if anchor == nil, let floor = base {
            for width in [0.42,0.64] {
                let r = width*factor
                let ellipse = CGRect(x: center.x-r, y: floor-r*0.14, width: r*2, height: r*0.34)
                context.stroke(Path(ellipseIn: ellipse), with: .color(.white.opacity(0.13)), lineWidth: 1)
            }
        }
        // Sort surfaces and joint markers together so the nearer limbs
        // cover the chest and the farther limbs disappear behind it.
        enum Layer { case face(PoseSurface.Face), joint(String,V) }
        var layers: [(Double,Layer)] = PoseSurface.faces(points, hand:sample.map { rotateGuide($0.hand) }, shooting:self.side.key).map { ($0.depth, .face($0)) }
        for (key,v) in joints where key.hasPrefix("left") || key.hasPrefix("right") {
            layers.append((v.z+0.055,.joint(key,v)))
        }
        if anchor != nil {
            layers.removeAll { entry in
                let key: String
                switch entry.1 {
                case .face(let face): key = face.key
                case .joint(let name, _): key = name
                }
                return !key.hasPrefix(side) || ["Shoulder","Hip","Knee","Ankle"].contains { key.hasSuffix($0) }
            }
        }
        for (z,layer) in layers.sorted(by: { $0.0 < $1.0 }) {
            let depth = min(1.04,max(0.68,0.92+z*0.30))
            switch layer {
            case .face(let face):
                let shade = GraphicsContext.Shading.color(pigment(face.key, face.light*depth))
                var patch = Path()
                patch.addLines([project(face.a),project(face.b),project(face.c),project(face.d)])
                patch.closeSubpath()
                context.fill(patch, with: shade)
                context.stroke(patch, with: shade, lineWidth: 0.55)
            case .joint(let key,let point):
                let p = project(point)
                let large = key.hasSuffix("Hip") || key.hasSuffix("Shoulder") || key.hasSuffix("Knee")
                let r = max(3.6, factor*(large ? 0.045 : 0.034)*5/max(2,5-point.z))
                let shell = Path(ellipseIn: CGRect(x:p.x-r,y:p.y-r,width:2*r,height:2*r))
                let shine = CGPoint(x:p.x-r*0.32,y:p.y-r*0.38)
                let shades = Gradient(colors:[pigment(key,1.30*depth),pigment(key,0.90*depth),pigment(key,0.34*depth)])
                context.fill(shell, with:.radialGradient(shades,center:shine,startRadius:0,endRadius:r*1.35))
                context.stroke(shell, with:.color(.black.opacity(0.46)),lineWidth:1)
                let dot = Path(ellipseIn: CGRect(x:p.x-r*0.39,y:p.y-r*0.39,width:r*0.78,height:r*0.78))
                context.stroke(dot, with:.color(.white.opacity(0.84)),lineWidth:1.1)
                if key.hasSuffix("Wrist") || key.hasSuffix("Ankle") {
                    context.stroke(Path(ellipseIn:shell.boundingRect.insetBy(dx:-2,dy:-2)),
                                   with:.color(pigment(key,1.12*depth)),lineWidth:1)
                }
            }
        }
        if let sample, let ball = sample.ball, anchor == nil {
            let v = rotateGuide(ball)
            let p = project(v)
            if let direction = sample.direction {
                var ray = Path()
                ray.move(to:p)
                ray.addLine(to:project(v+rotateGuide(direction)*0.44))
                context.stroke(ray,with:.color(Color.orangeCourt),style:StrokeStyle(lineWidth:2,dash:[4,3]))
            }
            let r = factor*0.109*5/max(2,5-v.z)
            let body = Path(ellipseIn:CGRect(x:p.x-r,y:p.y-r,width:2*r,height:2*r))
            let light = CGPoint(x:p.x-0.35*r,y:p.y-0.45*r)
            context.fill(body,with:.radialGradient(Gradient(colors:[.yellow,.orangeCourt,.brown]),center:light,
                                                    startRadius:0,endRadius:1.5*r))
            context.stroke(body,with:.color(.black.opacity(0.7)),lineWidth:0.9)
            for ratio in [0.34,0.70] {
                let seam = CGRect(x:p.x-r*ratio,y:p.y-r,width:2*r*ratio,height:2*r)
                context.stroke(Path(ellipseIn:seam),with:.color(.black.opacity(0.65)),lineWidth:0.8)
            }
        }
        guard let readings, labels, !focusHand, size.width >= 260, size.height >= 165 else { return }
        // Attach source-view measurements to their projected joints. Camera yaw
        // moves only the leader lines, never the measured values.
        let projected = joints.values.map(project)
        var occupied = [CGRect(x: size.width-57, y: size.height-48, width: 57, height: 48)]
        func note(_ joint: V, _ title: String, _ value: String, _ desiredY: Double, _ color: Color) {
            let pt = project(joint)
            let bounds = CGRect(origin: .zero, size: size)
            guard bounds.contains(pt) else { return }
            let preferred = pt.x > size.width/2 ? size.width-57 : 57.0
            // If the wrist enters a label's slot during rotation, relocate
            // the label instead of dropping the measurement.
            var candidate: (rect: CGRect, cost: CGFloat)?
            for x in [preferred, size.width-preferred] {
                for row in [desiredY, 29, 80, size.height-74, size.height-27] {
                    let box = CGRect(x: x-51, y: row-21, width: 102, height: 42)
                    let margin = box.insetBy(dx: -5, dy: -5)
                    guard bounds.contains(box), !margin.contains(pt),
                          !occupied.contains(where: { $0.intersects(margin) }) else { continue }
                    let occluded = projected.filter { margin.contains($0) }.count
                    let cost = 500*CGFloat(occluded) + abs(row-desiredY) + abs(x-preferred)*0.2
                    if cost < (candidate?.cost ?? .infinity) { candidate = (box, cost) }
                }
            }
            guard let box = candidate?.rect else { return }
            occupied.append(box)
            let x = box.midX, y = box.midY
            let edge = CGPoint(x: min(box.maxX, max(box.minX,pt.x)), y: min(box.maxY,max(box.minY,pt.y)))
            var line = Path()
            line.move(to: pt)
            line.addLine(to: edge)
            context.stroke(line, with: .color(color.opacity(0.82)), lineWidth: 1)
            context.fill(Path(roundedRect: box, cornerRadius: 10), with: .color(.black.opacity(0.79)))
            context.draw(Text(appText(title)).font(.system(size: 11, weight: .medium)).foregroundColor(.white),
                         at: CGPoint(x: x, y: y-8))
            context.draw(Text(value).font(.system(size: 14, weight: .bold)).foregroundColor(color),
                         at: CGPoint(x: x, y: y+8))
        }
        if let hand = joints[self.side.key+"Wrist"], let angle = readings.angleLabel {
            note(hand, readings.angleTitle, angle, 30, .orangeCourt)
            if let speed = readings.speedLabel { note(hand, "Release speed", speed, 80, .orangeCourt) }
        }
        if let left = joints["leftAnkle"], let right = joints["rightAnkle"], let rise = readings.verticalLabel {
            note((left+right)/2, "Vertical · peak", rise, size.height-71, .mintCourt)
        }
        if let elbow = joints[self.side.key+"Elbow"], let tempo = readings.tempo {
            note(elbow, "Lift to release", "\(tempo) ms", 136, .mintCourt)
        }
    }
}
