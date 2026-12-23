import SwiftUI
import AVFoundation

// MARK: - Motion tracking window
//
// Full screen like the crop window: box an object in a video clip, track it, and the clip this was opened for (text, picture or video)
// follows it. The following is ordinary position / scale keyframes (MotionTracking.swift). OK = one undo step, Cancel puts it all back.

extension EditingView {
    
    struct MotionTrackWindow: View {
        @ObservedObject var clip: Clip
        let targets: [Clip]
        let stage: MotionTrackApply.Stage
        let startTime: Float
        let commandManager: CommandManager
        let projectPath: String
        let onChanged: () -> Void
        let onClose: () -> Void
        
        private static let stepBox = "Drag the yellow box around the object you want to follow, then tap Track."
        /// Longest side of the frames the tracker looks at, and frames in a row without the object after which it stops.
        private nonisolated static let trackSize: CGFloat = 640, giveUpFrames = 20
        
        @State private var targetIndex = 0
        @State private var time: Float = 0
        /// Centre and size in fractions of the picture.
        @State private var box = CGRect(x: 0.375, y: 0.375, width: 0.25, height: 0.25)
        /// The box was put there by hand and is not (yet) part of the track.
        @State private var boxMoved = false
        @State private var picture: CGImage?
        @State private var hint = MotionTrackWindow.stepBox
        @State private var job: Task<Void, Never>?
        @State private var frameTask: Task<Void, Never>?
        @State private var before: (properties: VideoProperties, keys: AnimatedProperty, tracking: MotionTracking?)?
        @State private var drag: Drag?
        
        private enum Grip { case box, edge(Int, Int), clip, nothing }
        private struct Drag { var grip: Grip; var last: CGPoint }
        
        private var target: Clip { targets[min(targetIndex, targets.count - 1)] }
        private var range: (from: Float, to: Float) { MotionTrackApply.overlap(clip, target) ?? (clip.startTime, clip.startTime + clip.duration) }
        private var lastMoment: Float { max(range.from, range.to - 1 / Float(max(1, stage.frameRate))) }
        private var tracking: Bool { job != nil }
        private var tracked: Bool { clip.motionTracking.map { $0.hasTrack && $0.target == target.clipName } ?? false }
        private var following: Bool { tracked && clip.motionTracking?.enabled == true }
        
        var body: some View {
            VStack(spacing: 10) {
                HStack {
                    Button(L("Cancel")) { cancel() }.foregroundColor(.white.opacity(0.8))
                    Spacer()
                    Text(L("Motion tracking")).font(.system(size: 15, weight: .bold)).foregroundColor(.white)
                    Spacer()
                    Button(L("OK")) { commit() }.foregroundColor(Color.mdPrimary).font(.system(size: 15, weight: .bold)).disabled(tracking)
                }
                .padding(.horizontal, 16).padding(.top, 10)
                
                if targets.count > 1 {
                    Menu {
                        ForEach(targets.indices, id: \.self) { i in
                            Button(String(format: "%@  (%.1fs)", targets[i].clipName, targets[i].startTime)) { pickTarget(i) }
                        }
                    } label: {
                        Label(target.clipName, systemImage: "film").font(.system(size: 12)).lineLimit(1)
                    }
                    .disabled(tracking)
                }
                
                stageView.padding(.horizontal, 12)
                
                VStack(spacing: 4) {
                    Slider(value: Binding(get: { time }, set: { scrub($0) }), in: range.from...max(range.to, range.from + 0.01)).disabled(tracking)
                    trackedBar.frame(height: 4)
                    Text(String(format: "%.2f / %.2f s", time - range.from, range.to - range.from))
                        .font(.system(size: 11, design: .monospaced)).foregroundColor(.white.opacity(0.6))
                }
                .padding(.horizontal, 16)
                
                Text(L(hint)).font(.system(size: 12)).foregroundColor(.white.opacity(0.75)).multilineTextAlignment(.center)
                    .frame(maxWidth: .infinity, minHeight: 44).padding(.horizontal, 16)
                
                HStack(spacing: 12) {
                    button(tracking ? "stop.fill" : "scope", tracking ? "Stop" : tracked ? "Track again" : "Track", on: true) { tracking ? stop() : startTracking() }
                    button("plus.viewfinder", "Place on object", on: following && !tracking) { placeOnObject() }
                    button("trash", "Clear", on: tracked && !tracking) { clearTrack() }
                }
                
                VStack(spacing: 4) {
                    option("Apply motion tracking", \.enabled, on: tracked)
                    option("Adjust distance with tracked object", \.followDistance, on: following)
                    option("Adjust size with tracked object", \.followSize, on: following)
                    option("Show the tracker box during preview", \.showBox, on: following)
                }
                .padding(.horizontal, 16).padding(.bottom, 12)
            }
            .background(Color.black.ignoresSafeArea())
            .onAppear {
                guard before == nil else { return }
                before = (clip.videoProperties, clip.keyframes, clip.motionTracking)
                if let name = clip.motionTracking?.target, let i = targets.firstIndex(where: { $0.clipName == name }) { targetIndex = i }
                time = startTime >= range.from && startTime < range.to ? startTime : range.from
                showTrackedBox()
                loadFrame()
            }
            .onDisappear { job?.cancel(); frameTask?.cancel() }
        }
        
        private func button(_ icon: String, _ label: String, on: Bool, _ action: @escaping () -> Void) -> some View {
            Button(action: action) {
                VStack(spacing: 2) {
                    Image(systemName: icon).font(.system(size: 18))
                    Text(L(label)).font(.system(size: 10)).lineLimit(1)
                }
                .foregroundColor(.white).frame(width: 104, height: 46)
                .background(Color.white.opacity(0.08)).cornerRadius(8)
            }
            .disabled(!on).opacity(on ? 1 : 0.4)
        }
        
        private func option(_ label: String, _ path: WritableKeyPath<MotionTracking, Bool>, on: Bool) -> some View {
            Toggle(L(label), isOn: Binding(get: { (clip.motionTracking ?? MotionTracking())[keyPath: path] }, set: { v in
                guard var m = clip.motionTracking else { return }
                m[keyPath: path] = v
                clip.motionTracking = m
                apply()
            }))
            .font(.system(size: 13)).foregroundColor(.white).tint(Color.mdPrimary).disabled(!on || tracking).opacity(on ? 1 : 0.5)
        }
        
        // MARK: Picture, box and the following clip
        
        private var aspect: CGFloat {
            if let picture, picture.height > 0 { return CGFloat(picture.width) / CGFloat(picture.height) }
            return target.width > 0 && target.height > 0 ? CGFloat(target.width) / CGFloat(target.height) : 16.0 / 9.0
        }
        
        private func pictureRect(in size: CGSize) -> CGRect {
            var w = max(1, size.width - 16), h = w / aspect
            if h > size.height - 16 { h = max(1, size.height - 16); w = h * aspect }
            return CGRect(x: (size.width - w) / 2, y: (size.height - h) / 2, width: w, height: h)
        }
        
        private func boxRect(_ r: CGRect) -> CGRect {
            CGRect(x: r.minX + box.minX * r.width, y: r.minY + box.minY * r.height, width: box.width * r.width, height: box.height * r.height)
        }
        
        /// The following clip's corners on this view, nil when the target can't be seen through (scale 0).
        private func clipQuad(_ r: CGRect) -> [CGPoint]? {
            let m = MotionTrackApply.pictureToCanvas(target, time, stage)
            guard abs(m.determinant) > 1e-6 else { return nil }
            return MotionTrackApply.quad(clip, time, stage).map { let p = m.back($0); return CGPoint(x: r.minX + p.x * r.width, y: r.minY + p.y * r.height) }
        }
        
        private var stageView: some View {
            GeometryReader { geo in
                let r = pictureRect(in: geo.size)
                Canvas { g, _ in
                    if let picture { g.draw(Image(decorative: picture, scale: 1), in: r) } else { g.fill(Path(r), with: .color(.white.opacity(0.08))) }
                    let b = boxRect(r)
                    if !tracking, let q = clipQuad(r) {
                        var p = Path(); p.addLines(q); p.closeSubpath()
                        g.stroke(p, with: .color(.white), style: StrokeStyle(lineWidth: 1.5, dash: [6, 4]))
                        var line = Path()
                        line.move(to: CGPoint(x: b.midX, y: b.midY))
                        line.addLine(to: CGPoint(x: (q[0].x + q[2].x) / 2, y: (q[0].y + q[2].y) / 2))
                        g.stroke(line, with: .color(.white), lineWidth: 1)
                    }
                    var frame = Path(b)
                    frame.move(to: CGPoint(x: b.midX - 9, y: b.midY)); frame.addLine(to: CGPoint(x: b.midX + 9, y: b.midY))
                    frame.move(to: CGPoint(x: b.midX, y: b.midY - 9)); frame.addLine(to: CGPoint(x: b.midX, y: b.midY + 9))
                    g.stroke(frame, with: .color(.yellow), lineWidth: 2)
                    guard !tracking else { return }
                    for (i, j) in Self.edges {
                        let c = CGPoint(x: b.midX + CGFloat(i) * b.width / 2, y: b.midY + CGFloat(j) * b.height / 2)
                        g.fill(Path(ellipseIn: CGRect(x: c.x - 5, y: c.y - 5, width: 10, height: 10)), with: .color(.yellow))
                    }
                }
                .contentShape(Rectangle())
                .gesture(DragGesture(minimumDistance: 0).onChanged { dragged($0, r) }.onEnded { _ in drag = nil })
            }
            .frame(maxHeight: .infinity)
            .clipped()
        }
        
        private static let edges = [(-1, -1), (0, -1), (1, -1), (-1, 0), (1, 0), (-1, 1), (0, 1), (1, 1)]
        
        private func grip(at p: CGPoint, _ r: CGRect) -> Grip {
            let b = boxRect(r), onBox = b.contains(p)
            var nearest: CGFloat = 26, found = Grip.nothing
            for (i, j) in Self.edges {
                let d = hypot(p.x - b.midX - CGFloat(i) * b.width / 2, p.y - b.midY - CGFloat(j) * b.height / 2)
                // on a small box the handles must not cover its middle
                if d < nearest && !(onBox && d > min(b.width, b.height) / 3) { nearest = d; found = .edge(i, j) }
            }
            if case .edge = found { return found }
            if following, !boxMoved, let q = clipQuad(r), ClipGeometry.contains(p, quad: q) {
                let area = hypot(q[1].x - q[0].x, q[1].y - q[0].y) * hypot(q[3].x - q[0].x, q[3].y - q[0].y)
                if !onBox || area < b.width * b.height { return .clip }
            }
            return onBox ? .box : .nothing
        }
        
        private func dragged(_ g: DragGesture.Value, _ r: CGRect) {
            guard !tracking, r.width > 0, r.height > 0 else { return }
            var d = drag ?? Drag(grip: grip(at: g.startLocation, r), last: g.startLocation)
            let du = (g.location.x - d.last.x) / r.width, dv = (g.location.y - d.last.y) / r.height
            d.last = g.location
            drag = d
            guard du != 0 || dv != 0 else { return }
            switch d.grip {
            case .nothing: return
            case .clip:
                let m = MotionTrackApply.pictureToCanvas(target, time, stage)
                adjust(m.a * Double(du) + m.b * Double(dv), m.c * Double(du) + m.d * Double(dv))
                return
            case .box:
                box.origin.x = min(max(box.midX + du, 0), 1) - box.width / 2
                box.origin.y = min(max(box.midY + dv, 0), 1) - box.height / 2
            case .edge(let i, let j):
                let u = min(max((g.location.x - r.minX) / r.width, 0), 1), v = min(max((g.location.y - r.minY) / r.height, 0), 1)
                if i < 0 { let right = box.maxX, w = max(0.02, right - u); box = CGRect(x: right - w, y: box.minY, width: w, height: box.height) }
                if i > 0 { box.size.width = max(0.02, u - box.minX) }
                if j < 0 { let bottom = box.maxY, h = max(0.02, bottom - v); box = CGRect(x: box.minX, y: bottom - h, width: box.width, height: h) }
                if j > 0 { box.size.height = max(0.02, v - box.minY) }
            }
            if !boxMoved { hint = "Tap Track to follow it from this moment on." }
            boxMoved = true
        }
        
        /// Which part of the clip is tracked (red where the object was hard to find).
        private var trackedBar: some View {
            Canvas { g, size in
                g.fill(Path(CGRect(origin: .zero, size: size)), with: .color(.white.opacity(0.12)))
                guard tracked, let m = clip.motionTracking, range.to > range.from else { return }
                for i in 0..<max(0, m.count - 1) where m.time(i + 1) - m.time(i) <= 3 / Float(VideoFrameReader.fps) {
                    let a = MotionTrackApply.timelineTime(target, m.time(i)), b = MotionTrackApply.timelineTime(target, m.time(i + 1))
                    let lo = max(range.from, min(a, b)), hi = min(range.to, max(a, b))
                    guard hi > lo else { continue }
                    let k = size.width / CGFloat(range.to - range.from)
                    g.fill(Path(CGRect(x: CGFloat(lo - range.from) * k, y: 0, width: CGFloat(hi - lo) * k + 1, height: size.height)),
                           with: .color(m.samples[i * MotionTracking.stride + 5] < 0.6 ? .red : .mdPrimary))
                }
            }
        }
        
        // MARK: Actions
        
        private func apply() {
            MotionTrackApply.apply(clip, target, stage)
            onChanged()
        }
        
        private func pickTarget(_ i: Int) {
            targetIndex = i
            time = min(max(time, range.from), lastMoment)
            picture = nil
            boxMoved = false
            hint = Self.stepBox
            showTrackedBox()
            loadFrame()
        }
        
        private func scrub(_ t: Float) {
            time = min(max(t, range.from), lastMoment)
            boxMoved = false
            showTrackedBox()
            loadFrame()
        }
        
        private func showTrackedBox() {
            guard tracked, let m = clip.motionTracking else { return }
            let b = MotionTracking.Smooth(m).at(MotionTrackApply.sourceTime(target, time))
            box = CGRect(x: b[0] - b[2] / 2, y: b[1] - b[3] / 2, width: b[2], height: b[3])
        }
        
        private func placeOnObject() {
            guard tracked, let m = clip.motionTracking else { return }
            let b = MotionTracking.Smooth(m).at(MotionTrackApply.sourceTime(target, time))
            let p = MotionTrackApply.pictureToCanvas(target, time, stage).point(b[0], b[1]), q = MotionTrackApply.quad(clip, time, stage)
            adjust(Double(p.x - (q[0].x + q[2].x) / 2), Double(p.y - (q[0].y + q[2].y) / 2))
        }
        
        private func adjust(_ dx: Double, _ dy: Double) {
            MotionTrackApply.adjust(clip, target, stage, at: time, dx: dx, dy: dy)
            onChanged()
        }
        
        private func clearTrack() {
            guard let m = clip.motionTracking else { return }
            MotionTrackApply.restoreBase(clip, m, frameRate: stage.frameRate)
            clip.motionTracking = nil
            boxMoved = true   // the box stays where it is shown
            hint = Self.stepBox
            onChanged()
        }
        
        private func stop() { job?.cancel() }
        
        private struct Found: Sendable { var samples: [[Float]] = []; var lost = false; var failed = false }
        
        private func startTracking() {
            frameTask?.cancel()
            let url = ProjectLibrary.playableURL(projectPath, target.clipName), reverse = target.isReverse, fps = Float(VideoFrameReader.fps)
            let start = box, startTime = time
            let startSource = MotionTrackApply.sourceTime(target, time), endSource = MotionTrackApply.sourceTime(target, range.to)
            let first = max(0, Int((startSource * fps).rounded()))
            let last = reverse ? max(0, Int((endSource * fps).rounded(.down))) : Int((endSource * fps).rounded(.up))
            boxMoved = false
            hint = "Tracking..."
            job = Task {
                let found = await Self.follow(url: url, start: start, first: first, last: last, reverse: reverse) { image, sample in
                    guard job != nil else { return }
                    picture = image
                    box = CGRect(x: CGFloat(sample[1] - sample[3] / 2), y: CGFloat(sample[2] - sample[4] / 2), width: CGFloat(sample[3]), height: CGFloat(sample[4]))
                    time = min(max(MotionTrackApply.timelineTime(target, sample[0]), range.from), lastMoment)
                }
                let stopped = Task.isCancelled
                job = nil
                finish(found, stopped: stopped, startSource: startSource, endSource: endSource, startTime: startTime)
            }
        }
        
        /// Goes through the frames away from the main thread; `progress` is told now and then.
        @concurrent
        private nonisolated static func follow(url: URL, start: CGRect, first: Int, last: Int, reverse: Bool,
                                               progress: @escaping @MainActor @Sendable (CGImage, [Float]) -> Void) async -> Found {
            var out = Found()
            guard let size = await VideoFrameReader.displaySize(AVURLAsset(url: url)), size.width > 0, size.height > 0 else { out.failed = true; return out }
            let k = min(1, trackSize / max(size.width, size.height))
            let w = max(16, Int((size.width * k / 2).rounded()) * 2), h = max(16, Int((size.height * k / 2).rounded()) * 2)
            let dw = Double(w), dh = Double(h), tracker = MotionTracker(width: w, height: h)
            var missing = 0, drawn = Date.distantPast
            func look(_ index: Int, _ rgb: UnsafePointer<UInt8>) -> Bool {
                if Task.isCancelled { return false }
                let seconds = Float(index) / Float(VideoFrameReader.fps)
                let sample: [Float]
                if out.samples.isEmpty {
                    tracker.start(rgb, cx: start.midX * dw, cy: start.midY * dh, w: start.width * dw, h: start.height * dh)
                    sample = [seconds, Float(start.midX), Float(start.midY), Float(start.width), Float(start.height), 1]
                } else {
                    let r = tracker.next(rgb)
                    if !r.found {
                        missing += 1
                        if missing < giveUpFrames { return true }   // hidden for a moment: bridged when it is back
                        out.lost = true
                        return false
                    }
                    missing = 0
                    sample = [seconds, Float(r.cx / dw), Float(r.cy / dh), Float(r.w / dw), Float(r.h / dh), r.confidence]
                }
                out.samples.append(sample)
                if Date().timeIntervalSince(drawn) > 0.06, let image = VideoFrameReader.image(rgb, width: w, height: h) {
                    drawn = Date()
                    Task { @MainActor in progress(image, sample) }
                }
                return true
            }
            do {
                if !reverse {
                    try await VideoFrameReader.read(url, first: first, count: last - first + 1, width: w, height: h, sink: look)
                } else {   // a reversed clip shows the file from its end: short runs, each gone through from its last frame
                    var end = first
                    while end >= last, !Task.isCancelled, !out.lost {
                        let begin = max(last, end - 44)
                        var frames: [(Int, Data)] = []
                        try await VideoFrameReader.read(url, first: begin, count: end - begin + 1, width: w, height: h) { i, rgb in
                            frames.append((i, Data(bytes: rgb, count: w * h * 3)))
                            return true
                        }
                        for (i, data) in frames.reversed() {
                            let on = data.withUnsafeBytes { look(i, $0.bindMemory(to: UInt8.self).baseAddress!) }
                            if !on { break }
                        }
                        end = begin - 1
                    }
                }
            } catch { out.failed = true }
            if out.samples.count < 2 { out.failed = true }
            return out
        }
        
        private func finish(_ found: Found, stopped: Bool, startSource: Float, endSource: Float, startTime: Float) {
            if found.failed {
                time = startTime
                if tracked { showTrackedBox() } else { box = found.samples.first.map { s in
                    CGRect(x: CGFloat(s[1] - s[3] / 2), y: CGFloat(s[2] - s[4] / 2), width: CGFloat(s[3]), height: CGFloat(s[4])) } ?? box; boxMoved = true }
                hint = stopped ? Self.stepBox : "Could not track here. Try a smaller box on a part with a clear colour."
                loadFrame()
                return
            }
            var m = clip.motionTracking ?? MotionTracking()
            if m.target != target.clipName {
                var fresh = MotionTracking()
                if let old = clip.motionTracking {   // it followed something in another clip
                    MotionTrackApply.restoreBase(clip, old, frameRate: stage.frameRate)
                    fresh.followDistance = old.followDistance
                    fresh.followSize = old.followSize
                    fresh.showBox = old.showBox
                }
                MotionTrackApply.rememberBase(clip, &fresh)
                fresh.target = target.clipName
                fresh.anchorTime = found.samples[0][0]
                m = fresh
            }
            m.enabled = true
            // What was tracked from here on before is replaced, also past where this run ended.
            let fps = Float(VideoFrameReader.fps)
            m.replace(from: min(startSource, endSource) - 0.5 / fps, to: max(startSource, endSource) + 1 / fps, with: found.samples)
            clip.motionTracking = m
            time = min(max(MotionTrackApply.timelineTime(target, found.samples.last![0]), range.from), lastMoment)
            hint = found.lost ? "Lost the object here. Move the box onto it and tap Track again, or box a smaller part with a clear colour."
                : "Done. Drag the dashed frame to place your clip. If the box slips off the object somewhere, fix it there and track again."
            apply()
            showTrackedBox()
            loadFrame()
        }
        
        private func loadFrame() {
            frameTask?.cancel()
            let url = ProjectLibrary.playableURL(projectPath, target.clipName), source = MotionTrackApply.sourceTime(target, time)
            frameTask = Task {
                try? await Task.sleep(nanoseconds: 50_000_000)     // a scrub in flight asks for many frames: only the last is made
                if Task.isCancelled { return }
                let generator = AVAssetImageGenerator(asset: AVURLAsset(url: url))
                generator.appliesPreferredTrackTransform = true
                generator.maximumSize = CGSize(width: 1280, height: 1280)
                generator.requestedTimeToleranceBefore = .zero
                generator.requestedTimeToleranceAfter = .zero
                if let (cg, _) = try? await generator.image(at: CMTime(seconds: Double(max(0, source)), preferredTimescale: 6000)), !Task.isCancelled { picture = cg }
            }
        }
        
        // MARK: OK / Cancel
        
        private func cancel() {
            job?.cancel()
            if let before { clip.videoProperties = before.properties; clip.keyframes = before.keys; clip.motionTracking = before.tracking }
            onChanged()
            onClose()
        }
        
        private func commit() {
            defer { onClose() }
            guard let start = before else { return }
            if clip.motionTracking?.hasTrack == false { clip.motionTracking = nil }   // nothing was tracked
            let after = (properties: clip.videoProperties, keys: clip.keyframes, tracking: clip.motionTracking)
            guard start.properties != after.properties || start.keys != after.keys || start.tracking != after.tracking else { return }
            let target = clip, changed = onChanged
            commandManager.execute(GenericCommand(
                description: "Motion tracking",
                undo: { target.videoProperties = start.properties; target.keyframes = start.keys; target.motionTracking = start.tracking; changed() },
                redo: { target.videoProperties = after.properties; target.keyframes = after.keys; target.motionTracking = after.tracking; changed() }))
        }
    }
}
