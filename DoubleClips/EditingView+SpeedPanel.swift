import SwiftUI

// MARK: - Speed panel (toolbar "Speed"): CapCut's Speed > Curve
//
// The presets, the curve with points to drag and, for video, the velocity effects that come and go with the curve.
// The curve is the clip's Speed keyframes (see SpeedCurve.swift). Every change is ONE undo step.

extension EditingView {
    
    struct SpeedPanel: View, PeerPanel {
        @ObservedObject var clip: Clip
        var peers: [Clip] = []
        let commandManager: CommandManager
        let playhead: Float
        let frameRate: Int
        let onChanged: () -> Void
        @State private var picked: Int?
        /// The curve while a point is dragged.
        @State private var live: SpeedCurve?
        @State private var dragging: Int?
        @State private var lastTap = Date.distantPast
        
        private struct Snap: Equatable {
            var properties: VideoProperties, keys: AnimatedProperty, duration: Float, flow: ClipOpticalFlow?, velocity: String?
            init(_ c: Clip) { properties = c.videoProperties; keys = c.keyframes; duration = c.duration; flow = c.opticalFlow; velocity = c.velocityEffect }
            func restore(_ c: Clip) { c.videoProperties = properties; c.keyframes = keys; c.duration = duration; c.opticalFlow = flow; c.velocityEffect = velocity }
        }
        
        private static let accent = Color(hex: "#8B5CF6"), dark = Color(hex: "#17171C")
        
        var body: some View {
            let curve = clip.speedCurve
            let curvesDiffer = mixed { $0.clip.speedCurve?.preset.title ?? "" }
            let videos = everyone.map(\.clip).filter { $0.type == .video }
            let looksDiffer = mixed { $0.clip.type == .video ? $0.clip.velocityEffect ?? "" : nil }
            VStack(alignment: .leading, spacing: 14) {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 4) {
                        tile(L("None"), on: !curvesDiffer && curve == nil) { each("Speed curve") { p in p.change("Remove Speed Curve", when: p.clip.speedCurve != nil) { $0.setSpeedCurve(nil, frameRate: frameRate) } } } picture: { CurvePicture(curve: nil) }
                        ForEach(SpeedCurve.Preset.allCases, id: \.self) { p in
                            tile(L(p.title), on: !curvesDiffer && curve?.preset == p) {
                                picked = nil
                                guard p != .custom || curve == nil || curvesDiffer else { return }
                                each("Speed curve") { $0.change("Speed Curve \(p.title)") { $0.setSpeedCurve(SpeedCurve(p), frameRate: frameRate) } }
                            } picture: { CurvePicture(curve: SpeedCurve(p)) }
                        }
                    }
                }
                if let curve {
                    if several {
                        Text(L("This is the curve of one of the clips. Changing it gives every selected clip the same curve."))
                            .font(.system(size: 11)).foregroundColor(.white.opacity(0.5))
                    }
                    editor(live ?? curve)
                }
                if let video = videos.first {
                    Text(L("Velocity effects")).font(.system(size: 14, weight: .semibold)).foregroundColor(.white)
                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: 4) {
                            tile(L("None"), on: !looksDiffer && VelocityEffect(rawValue: video.velocityEffect ?? "") == nil) {
                                each("Velocity effects") { $0.setVelocity(nil) }
                            } picture: { CurvePicture(curve: nil) }
                            ForEach(VelocityEffect.allCases, id: \.self) { v in
                                tile(L(v.title), on: !looksDiffer && video.velocityEffect == v.rawValue) {
                                    each("Velocity effects") { $0.setVelocity(v) }
                                } picture: { VelocitySample(effect: v) }
                            }
                        }
                    }
                    if videos.allSatisfy(\.timeMap.isIdentity) {
                        Text(L("They follow the speed curve: pick a curve first to see them.")).font(.system(size: 11)).foregroundColor(.white.opacity(0.5))
                    }
                }
            }
        }
        
        // MARK: The curve
        
        private func editor(_ curve: SpeedCurve) -> some View {
            let footage = clip.footageSeconds
            return VStack(spacing: 8) {
                HStack {
                    Text(Lf("Duration %.1fs → %.1fs", footage, curve.playedSeconds(footage)))
                    Spacer()
                    if let picked, curve.points.indices.contains(picked) { Text(String(format: "%.1fx", curve.points[picked].y)) }
                }
                .font(.system(size: 12, design: .monospaced)).foregroundColor(.white.opacity(0.8))
                graph(curve, footage: footage).frame(height: 180)
                HStack {
                    small("Add point") { addPoint(curve, at: curve.place(atLocal: Double(playhead - clip.startTime), footage: footage)) }
                    small("Delete point") { removePicked(curve) }
                        .disabled(!((picked ?? 0) > 0 && (picked ?? 0) < curve.points.count - 1))
                    small("Reset") { picked = nil; commit("Reset Speed Curve", SpeedCurve(.custom)) }
                }
            }
        }
        
        private func small(_ title: String, _ action: @escaping () -> Void) -> some View {
            Button(L(title), action: action).font(.system(size: 12)).buttonStyle(.bordered).tint(Self.accent).frame(maxWidth: .infinity)
        }
        
        private func graph(_ curve: SpeedCurve, footage: Double) -> some View {
            GeometryReader { geo in
                let pad: CGFloat = 14, w = geo.size.width - 2 * pad, h = geo.size.height - 2 * pad
                let spot: (Double, Double) -> CGPoint = { CGPoint(x: pad + CGFloat($0) * w, y: pad + (1 - CGFloat($1)) * h) }
                Canvas { g, size in
                    g.fill(Path(roundedRect: CGRect(origin: .zero, size: size), cornerRadius: 10), with: .color(Self.dark))
                    for s in [0.1, 1.0, 10.0] {
                        let y = spot(0, SpeedCurve.height(of: s)).y
                        g.stroke(Path { $0.move(to: CGPoint(x: pad, y: y)); $0.addLine(to: CGPoint(x: size.width - pad, y: y)) },
                                 with: .color(.gray.opacity(0.4)), style: StrokeStyle(lineWidth: 1, dash: s == 1 ? [4, 4] : []))
                        g.draw(Text(s < 1 ? "0.1x" : "\(Int(s))x").font(.system(size: 9)).foregroundColor(.gray),
                               at: CGPoint(x: pad + 3, y: s == 10 ? y + 8 : y - 7), anchor: .leading)
                    }
                    let local = Double(playhead - clip.startTime)
                    if dragging == nil, local >= 0, local <= Double(clip.duration) {
                        let x = spot(curve.place(atLocal: local, footage: footage), 0).x
                        g.stroke(Path { $0.move(to: CGPoint(x: x, y: 4)); $0.addLine(to: CGPoint(x: x, y: size.height - 4)) }, with: .color(.white), lineWidth: 1)
                    }
                    g.stroke(Path { p in
                        for (i, q) in curve.line(perStretch: 24).enumerated() { i == 0 ? p.move(to: spot(q.x, q.h)) : p.addLine(to: spot(q.x, q.h)) }
                    }, with: .color(Self.accent), lineWidth: 2)
                    for (i, q) in curve.points.enumerated() {
                        let c = spot(q.x, SpeedCurve.height(of: q.y)), r: CGFloat = i == picked ? 8 : 6
                        let circle = Path(ellipseIn: CGRect(x: c.x - r, y: c.y - r, width: 2 * r, height: 2 * r))
                        g.fill(circle, with: .color(i == picked ? Self.accent : .white))
                        g.stroke(circle, with: .color(i == picked ? .white : Self.accent), lineWidth: 2)
                    }
                }
                .contentShape(Rectangle())
                .gesture(DragGesture(minimumDistance: 0).onChanged { value in
                    if live == nil {
                        live = curve
                        let near = curve.points.indices.map { i -> (Int, CGFloat) in
                            let c = spot(curve.points[i].x, SpeedCurve.height(of: curve.points[i].y))
                            return (i, hypot(c.x - value.startLocation.x, c.y - value.startLocation.y))
                        }.min { $0.1 < $1.1 }
                        dragging = near.flatMap { $0.1 < 28 ? $0.0 : nil }
                        picked = dragging
                    }
                    guard let i = dragging, hypot(value.translation.width, value.translation.height) > 4 else { return }
                    var speed = SpeedCurve.speed(ofHeight: Double(1 - (value.location.y - pad) / h))
                    if abs(SpeedCurve.height(of: speed) - 0.5) < 0.02 { speed = 1 }       // easy to hit 1x
                    live?.move(i, x: Double((value.location.x - pad) / w), y: speed)
                }.onEnded { value in
                    let made = live, onPoint = dragging
                    live = nil
                    dragging = nil
                    guard let made else { return }
                    if onPoint != nil, made != clip.speedCurve { commit("Edit Speed Curve", made); return }
                    // a tap; the second one adds a point or takes the one under it away
                    if Date().timeIntervalSince(lastTap) < 0.35 {
                        lastTap = .distantPast
                        if onPoint != nil { removePicked(made) } else { addPoint(made, at: Double((value.location.x - pad) / w)) }
                    } else {
                        lastTap = Date()
                    }
                })
            }
        }
        
        private func addPoint(_ curve: SpeedCurve, at x: Double) {
            var c = curve
            guard let i = c.add(x) else { return }
            picked = i
            commit("Add Speed Point", c)
        }
        
        private func removePicked(_ curve: SpeedCurve) {
            var c = curve
            guard let i = picked, c.remove(i) else { return }
            picked = nil
            commit("Delete Speed Point", c)
        }
        
        private func commit(_ name: String, _ curve: SpeedCurve) {
            each("Speed curve") { $0.change(name) { $0.setSpeedCurve(curve, frameRate: frameRate) } }
        }
        
        private func setVelocity(_ look: VelocityEffect?) {
            guard clip.type == .video else { return }
            change(look.map { "Velocity Effect \($0.title)" } ?? "Remove Velocity Effect", when: clip.velocityEffect != look?.rawValue) { $0.velocityEffect = look?.rawValue }
        }
        
        // MARK: One undo step
        
        private func change(_ name: String, when wanted: Bool = true, _ edit: (Clip) -> Void) {
            guard wanted else { return }
            let before = Snap(clip)
            edit(clip)
            let after = Snap(clip)
            guard after != before else { return }
            let target = clip, changed = onChanged
            commandManager.execute(GenericCommand(description: "\(name): \(clip.clipName)",
                                                  undo: { before.restore(target); changed() }, redo: { after.restore(target); changed() }))
            changed()
        }
        
        // MARK: Tiles
        
        private func tile<P: View>(_ title: String, on: Bool, action: @escaping () -> Void, @ViewBuilder picture: () -> P) -> some View {
            VStack(spacing: 4) {
                picture().frame(width: 84, height: 50).clipShape(RoundedRectangle(cornerRadius: 6))
                Text(title).font(.system(size: 11)).foregroundColor(.white.opacity(0.85)).lineLimit(1)
            }
            .padding(4)
            .overlay(RoundedRectangle(cornerRadius: 10).stroke(on ? Self.accent : .clear, lineWidth: 2))
            .contentShape(Rectangle())
            .onTapGesture(perform: action)
            .accessibilityElement(children: .combine)
            .accessibilityAddTraits(on ? [.isButton, .isSelected] : .isButton)
        }
        
        private struct CurvePicture: View {
            let curve: SpeedCurve?
            var body: some View {
                Canvas { g, size in
                    g.fill(Path(CGRect(origin: .zero, size: size)), with: .color(SpeedPanel.dark))
                    guard let curve else {
                        let r = size.height * 0.22, c = CGPoint(x: size.width / 2, y: size.height / 2), q = r * 0.707
                        g.stroke(Path { p in
                            p.addEllipse(in: CGRect(x: c.x - r, y: c.y - r, width: 2 * r, height: 2 * r))
                            p.move(to: CGPoint(x: c.x - q, y: c.y + q)); p.addLine(to: CGPoint(x: c.x + q, y: c.y - q))
                        }, with: .color(.gray), lineWidth: 2)
                        return
                    }
                    g.stroke(Path { p in
                        for (i, q) in curve.line(perStretch: 12).enumerated() {
                            let at = CGPoint(x: size.width * (0.1 + 0.8 * q.x), y: size.height * (0.88 - 0.76 * q.h))
                            i == 0 ? p.move(to: at) : p.addLine(to: at)
                        }
                    }, with: .color(SpeedPanel.accent), lineWidth: 2)
                }
            }
        }
        
        /// A little landscape with the look playing over a speed ramp.
        private struct VelocitySample: View {
            let effect: VelocityEffect
            var body: some View {
                TimelineView(.animation(minimumInterval: 1 / 20)) { context in
                    let t = context.date.timeIntervalSinceReferenceDate.truncatingRemainder(dividingBy: 1.6)
                    let f = effect.frame(speed: { 1 + 4 * exp(-pow(($0 - 0.8) / 0.28, 2)) }, at: t)
                    ZStack {
                        LinearGradient(stops: [.init(color: Color(hex: "#3B82F6"), location: 0), .init(color: Color(hex: "#FDBA74"), location: 0.62),
                                               .init(color: Color(hex: "#166534"), location: 0.63), .init(color: Color(hex: "#052E16"), location: 1)], startPoint: .top, endPoint: .bottom)
                        Circle().fill(Color(hex: "#FEF08A")).frame(width: 14).offset(x: 18, y: -9)
                        Rectangle().fill(Color(hex: "#F87171")).frame(width: 14, height: 20).offset(x: -18, y: 4)
                    }
                    .hueRotation(.degrees(Double(f.hueDegrees)))
                    .saturation(Double(f.saturation))
                    .contrast(Double(f.contrast))
                    .brightness(Double(f.exposure - 1) * 0.5)
                    .blur(radius: CGFloat(f.blurWidthFraction * 160 + f.motionBlurWidthFraction * 60 + f.value(.zoomBlur) * 12))
                    .scaleEffect(CGFloat(f.value(.panScale)))
                    .offset(x: CGFloat(f.value(.panX)) * 84, y: CGFloat(f.value(.panY)) * 50)
                    .overlay(Color.white.opacity(Double(f.whiteMix)))
                }
            }
        }
    }
}
