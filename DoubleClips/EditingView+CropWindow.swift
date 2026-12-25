import SwiftUI
import AVFoundation
#if canImport(UIKit)
import UIKit
#endif

// MARK: - Crop / Zoom / Pan window with keyframes (PowerDirector style)
//
// A full-screen window over the clip's own picture (the frame at the scrubbed time): the bright box is what stays visible, everything else
// is dimmed. Drag the box to pan, a corner or a side to resize it, the round knob above it to turn it, pinch to zoom; it snaps like the
// preview's handles. With "Maintain aspect ratio" the box keeps its shape; without it any shape can be cut out, and the clip shows that
// part undistorted inside its frame, which never changes. A time bar scrubs through the clip, with a diamond at each crop key;
// the key buttons add / remove a key at that time and jump between keys. Once the crop has a key, every change at a time writes a key
// there (all its numbers together); without keys it is the clip's static crop. OK = one undo step, Cancel puts it all back.

extension EditingView {
    
    struct ClipCropWindow: View {
        @ObservedObject var clip: Clip
        let commandManager: CommandManager
        let projectPath: String
        let frameRate: Int
        let onChanged: () -> Void
        let onClose: () -> Void
        
        @State private var time: Float = 0                   // clip-local seconds
        @State private var frame: UIImage?
        @State private var frameTask: Task<Void, Never>?
        @State private var before: (properties: VideoProperties, keys: AnimatedProperty)?
        @State private var keep = true                       // "Maintain aspect ratio"
        @State private var pinched: CropBox?                 // the box when the pinch began
        @State private var drag: Drag?
        @State private var guides: (x: Double?, y: Double?) = (nil, nil)
        
        /// What the finger has hold of, and the box when it went down: every move starts from that box again.
        private struct Drag {
            enum Grip { case nothing, move, turn, resize(Int, Int) }
            let grip: Grip
            let box: CropBox
            /// From the finger to the middle of the handle it holds.
            let offset: CGSize
        }
        
        private let channels: [VideoProperties.ValueType] = [.cropZoom, .cropRatio, .cropRot, .cropPanX, .cropPanY]
        
        // MARK: Values at the scrubbed time
        
        private var animated: Bool { channels.contains { clip.keyframes.isAnimated($0) } }
        private var globalTime: Float { clip.startTime + time }
        
        private func value(_ type: VideoProperties.ValueType) -> Float {
            clip.keyframes.isAnimated(type)
                ? clip.keyframes.value(for: type, base: clip.videoProperties, clipStartTime: clip.startTime, at: globalTime)
                : clip.videoProperties.value(type)
        }
        /// The crop at the scrubbed time, on a picture drawn at that size.
        private func crop(_ width: Double, _ height: Double) -> CropBox {
            var p = clip.videoProperties
            for type in channels { p.setValue(value(type), type) }
            return p.cropBox(pw: width, ph: height, fill: clip.frameFill)
        }
        private var crop: CropBox { crop(clip.pictureAspect, 1) }
        
        /// Writes the box at the scrubbed time (a key there when the crop is animated, else the static values).
        private func write(_ b: CropBox) {
            let values: [(VideoProperties.ValueType, Double)] = [(.cropZoom, b.zoom), (.cropRatio, b.ratio), (.cropRot, b.rot), (.cropPanX, b.panX), (.cropPanY, b.panY)]
            if animated {
                setKeys(values.map { ($0.0, Float($0.1)) })
            } else {
                var p = clip.videoProperties
                for (type, v) in values { p.setValue(Float(v), type) }
                clip.videoProperties = p
                onChanged()
            }
        }
        
        private func setKeys(_ values: [(VideoProperties.ValueType, Float)]) {
            var keys = clip.keyframes
            for (type, v) in values {
                keys.setKey(type, atLocal: time, value: v, base: clip.videoProperties, clipStartTime: clip.startTime, frameRate: frameRate)
            }
            clip.keyframes = keys
            onChanged()
        }
        
        // MARK: Keys
        
        private var keyTimes: [Float] {
            var out: [Float] = []
            for k in clip.keyframes.keyframes where channels.contains(where: { k.animates($0) }) { out.append(k.time) }
            return out.sorted()
        }
        private var onKey: Bool { clip.keyframes.keyframeIndex(atLocal: time, animating: .cropZoom) != nil }
        
        private func addKey() { setKeys(channels.map { ($0, value($0)) }) }
        
        private func removeKey() {
            var keys = clip.keyframes
            var kept: [VideoProperties.ValueType: Float] = [:]
            for type in channels { if let v = keys.removeKey(type, atLocal: time) { kept[type] = v } }
            // The last key leaves the crop where it was.
            if !channels.contains(where: { keys.isAnimated($0) }) {
                for (type, v) in kept { clip.videoProperties.setValue(v, type) }
            }
            clip.keyframes = keys
            onChanged()
        }
        
        private func jump(forward: Bool) {
            let eps = EditingView.minimumKeyframeSpacing
            if let t = forward ? keyTimes.first(where: { $0 > time + eps }) : keyTimes.last(where: { $0 < time - eps }) {
                time = min(max(t, 0), clip.duration)
            }
        }
        
        // MARK: Body
        
        var body: some View {
            VStack(spacing: 10) {
                HStack {
                    Button(L("Cancel")) { cancel() }.foregroundColor(.white.opacity(0.8))
                    Spacer()
                    Text(L("Crop / Zoom / Pan")).font(.system(size: 15, weight: .bold)).foregroundColor(.white)
                    Spacer()
                    Button(L("OK")) { commit() }.foregroundColor(Color.mdPrimary).font(.system(size: 15, weight: .bold))
                }
                .padding(.horizontal, 16).padding(.top, 10)
                
                preview
                
                timeBar.padding(.horizontal, 16)
                
                HStack(spacing: 18) {
                    keyButton("chevron.left.2", L("Previous keyframe")) { jump(forward: false) }
                    keyButton("diamond.fill", onKey ? L("Remove keyframe") : L("Add keyframe")) { if onKey { removeKey() } else { addKey() } }
                    keyButton("chevron.right.2", L("Next keyframe")) { jump(forward: true) }
                }
                
                VStack(spacing: 6) {
                    let b = crop
                    row("Zoom", Binding(get: { Float(b.zoom) }, set: { write(crop.zoomed(Double($0))) }), 1...8, String(format: "%.2fx", b.zoom))
                    row("Position X", Binding(get: { Float(b.panX) }, set: { write(crop.panned(Double($0), crop.panY)) }), -1...1, String(format: "%.0f%%", b.panX * 100))
                        .disabled(b.roomX < 1e-5)
                    row("Position Y", Binding(get: { Float(b.panY) }, set: { write(crop.panned(crop.panX, Double($0))) }), -1...1, String(format: "%.0f%%", b.panY * 100))
                        .disabled(b.roomY < 1e-5)
                    row("Rotation", Binding(get: { Float(b.rot) }, set: { write(crop.turned(Double($0), snap: snapping)) }), -180...180, String(format: "%.1f°", b.rot))
                    HStack {
                        Button(L("Reset")) {
                            keep = true
                            write(VideoProperties().cropBox(pw: clip.pictureAspect, ph: 1, fill: clip.frameFill))
                        }
                        .foregroundColor(Color.mdPrimary)
                        Spacer()
                        Button { keep.toggle() } label: {
                            HStack(spacing: 6) {
                                Text(L("Maintain aspect ratio")).font(.system(size: 12))
                                Image(systemName: keep ? "checkmark.square.fill" : "square").font(.system(size: 18))
                                    .foregroundColor(keep ? Color.mdPrimary : .white.opacity(0.7))
                            }
                            .foregroundColor(.white.opacity(0.9))
                            .frame(minHeight: 32).contentShape(Rectangle())
                        }
                        .accessibilityAddTraits(keep ? .isSelected : [])
                    }
                }
                .padding(.horizontal, 16).padding(.bottom, 12)
            }
            .background(Color.black.ignoresSafeArea())
            .onAppear {
                before = (clip.videoProperties, clip.keyframes)
                time = 0
                keep = value(.cropRatio) == 1            // a crop that already has a shape of its own opens free
                loadFrame()
            }
            .onChange(of: time) { _ in loadFrame() }
        }
        
        private func keyButton(_ icon: String, _ label: String, _ action: @escaping () -> Void) -> some View {
            Button(action: action) {
                VStack(spacing: 2) {
                    Image(systemName: icon).font(.system(size: 18))
                    Text(label).font(.system(size: 9)).lineLimit(1)
                }
                .foregroundColor(.white).frame(width: 84, height: 44)
                .background(Color.white.opacity(0.08)).cornerRadius(8)
            }
        }
        
        private func row(_ label: String, _ value: Binding<Float>, _ range: ClosedRange<Float>, _ text: String) -> some View {
            HStack {
                Text(L(label)).font(.system(size: 12)).foregroundColor(.white.opacity(0.8)).frame(width: 74, alignment: .leading)
                Slider(value: value, in: range)
                Text(text).font(.system(size: 12, design: .monospaced)).foregroundColor(.white).frame(width: 56, alignment: .trailing)
            }
        }
        
        // MARK: Preview with the crop box
        
        /// Width / height of the clip's picture (its frame shape).
        private var aspect: CGFloat {
            if let frame, frame.size.height > 0 { return frame.size.width / frame.size.height }
            return clip.width > 0 && clip.height > 0 ? CGFloat(clip.width) / CGFloat(clip.height) : 16.0 / 9.0
        }
        
        private var snapping: Bool { UserDefaults.standard.object(forKey: Constants.PREF_CANVAS_SNAPPING_KEY) as? Bool ?? true }
        
        private static let corners = [(-1, -1), (1, -1), (1, 1), (-1, 1)], sides = [(0, -1), (1, 0), (0, 1), (-1, 0)]
        /// The knob above the box, room around the picture for it, how far a finger may miss, the shortest side with a knob.
        private static let knobAway = 34.0, margin: CGFloat = 46, reach = 26.0, sideMin = 56.0
        
        private func knob(_ b: CropBox) -> CGPoint {
            let top = b.point(0, -1), a = b.rot * .pi / 180
            return CGPoint(x: top.x + sin(a) * Self.knobAway, y: top.y - cos(a) * Self.knobAway)
        }
        
        private func hasKnob(_ b: CropBox, _ side: (Int, Int)) -> Bool { (side.0 == 0 ? b.w : b.h) >= Self.sideMin }
        
        /// The nearest handle a finger at a point of the picture means; inside a small box its middle still moves it.
        private func grab(_ b: CropBox, at p: CGPoint) -> Drag {
            let inside = b.contains(Double(p.x), Double(p.y))
            var best = inside ? min(Self.reach, min(b.w, b.h) / 4) : Self.reach
            var found = Drag(grip: inside ? .move : .nothing, box: b, offset: .zero)
            let k = knob(b), away = Double(hypot(p.x - k.x, p.y - k.y))
            if away <= best { best = away; found = Drag(grip: .turn, box: b, offset: .zero) }
            for h in Self.corners + Self.sides.filter({ hasKnob(b, $0) }) {
                let at = b.point(Double(h.0), Double(h.1)), d = Double(hypot(p.x - at.x, p.y - at.y))
                if d < best { best = d; found = Drag(grip: .resize(h.0, h.1), box: b, offset: CGSize(width: at.x - p.x, height: at.y - p.y)) }
            }
            return found
        }
        
        private func dragged(_ d: Drag, from start: CGPoint, to p: CGPoint) {
            let snap = snapping ? Double(Constants.CANVAS_SNAP_SCREEN_POINTS) : 0
            let b: CropBox
            switch d.grip {
            case .nothing: return
            case .move: b = d.box.moved(Double(p.x - start.x), Double(p.y - start.y), snap: snap)
            case .resize(let hx, let hy): b = d.box.resized(hx, hy, to: Double(p.x + d.offset.width), Double(p.y + d.offset.height), keep: keep, snap: snap)
            case .turn:
                let turn = atan2(Double(p.y) - d.box.cy, Double(p.x) - d.box.cx) - atan2(Double(start.y) - d.box.cy, Double(start.x) - d.box.cx)
                b = d.box.turned(d.box.rot + turn * 180 / .pi, snap: snapping)
            }
            guides = (b.guideX, b.guideY)
            write(b)
        }
        
        private var preview: some View {
            GeometryReader { geo in
                let fit = fitted(in: CGSize(width: geo.size.width - 2 * Self.margin, height: geo.size.height - 2 * Self.margin))
                let origin = CGPoint(x: (geo.size.width - fit.width) / 2, y: (geo.size.height - fit.height) / 2)
                ZStack {
                    if let frame {
                        Image(uiImage: frame).resizable().frame(width: fit.width, height: fit.height)
                    } else {
                        Rectangle().fill(Color.white.opacity(0.08)).frame(width: fit.width, height: fit.height)
                    }
                    if fit.width > 1, fit.height > 1 {
                        let b = crop(Double(fit.width), Double(fit.height)), marks = guides
                        Canvas { context, _ in
                            context.translateBy(x: origin.x, y: origin.y)
                            draw(b, guides: marks, picture: fit, in: &context)
                        }
                    }
                }
                .frame(width: geo.size.width, height: geo.size.height)
                .contentShape(Rectangle())
                .gesture(
                    DragGesture(minimumDistance: 0)
                        .onChanged { g in
                            guard pinched == nil, fit.width > 1, fit.height > 1 else { return }
                            let start = CGPoint(x: g.startLocation.x - origin.x, y: g.startLocation.y - origin.y)
                            let hold = drag ?? grab(crop(Double(fit.width), Double(fit.height)), at: start)
                            if drag == nil { drag = hold }
                            if g.translation == .zero { return }
                            dragged(hold, from: start, to: CGPoint(x: g.location.x - origin.x, y: g.location.y - origin.y))
                        }
                        .onEnded { _ in drag = nil; guides = (nil, nil) }
                )
                .simultaneousGesture(
                    MagnificationGesture()
                        .onChanged { s in
                            let from = pinched ?? drag?.box ?? crop     // what the first finger did before the second came is undone
                            if pinched == nil { pinched = from; guides = (nil, nil) }
                            write(from.zoomed(from.zoom * Double(s)))
                        }
                        .onEnded { _ in pinched = nil; drag = nil }
                )
            }
            .frame(maxHeight: .infinity)
        }
        
        /// Dims what is cut away, then the dashed box with its thirds, corners, side pills and the turning knob, like the preview's handles.
        private func draw(_ b: CropBox, guides: (x: Double?, y: Double?), picture: CGSize, in context: inout GraphicsContext) {
            var outline = Path()
            outline.addLines(Self.corners.map { b.point(Double($0.0), Double($0.1)) })
            outline.closeSubpath()
            var outside = Path(CGRect(origin: .zero, size: picture))
            outside.addPath(outline)
            context.fill(outside, with: .color(.black.opacity(0.6)), style: FillStyle(eoFill: true))
            var thirds = Path()
            for i in [-1.0 / 3, 1.0 / 3] {
                thirds.move(to: b.point(i, -1)); thirds.addLine(to: b.point(i, 1))
                thirds.move(to: b.point(-1, i)); thirds.addLine(to: b.point(1, i))
            }
            context.stroke(thirds, with: .color(.white.opacity(0.45)), lineWidth: 1)
            context.stroke(outline, with: .color(.white), style: StrokeStyle(lineWidth: 1.5, dash: [6, 4]))
            var lines = Path()
            if let x = guides.x { lines.move(to: CGPoint(x: x, y: 0)); lines.addLine(to: CGPoint(x: x, y: picture.height)) }
            if let y = guides.y { lines.move(to: CGPoint(x: 0, y: y)); lines.addLine(to: CGPoint(x: picture.width, y: y)) }
            context.stroke(lines, with: .color(.pink), lineWidth: 1)
            let top = knob(b)
            var stem = Path()
            stem.move(to: b.point(0, -1)); stem.addLine(to: top)
            context.stroke(stem, with: .color(.white), lineWidth: 1.2)
            func handle(_ shape: Path) {
                context.fill(shape, with: .color(.white))
                context.stroke(shape, with: .color(.black.opacity(0.4)), lineWidth: 1)
            }
            func dot(_ at: CGPoint, _ r: CGFloat) { handle(Path(ellipseIn: CGRect(x: at.x - r, y: at.y - r, width: 2 * r, height: 2 * r))) }
            for h in Self.corners { dot(b.point(Double(h.0), Double(h.1)), 6) }
            dot(top, 7)
            for h in Self.sides where hasKnob(b, h) {
                let at = b.point(Double(h.0), Double(h.1)), turn = (b.rot + (h.0 == 0 ? 0 : 90)) * .pi / 180
                handle(Path(roundedRect: CGRect(x: -9, y: -3.5, width: 18, height: 7), cornerRadius: 3.5)
                    .applying(CGAffineTransform(rotationAngle: turn).concatenating(CGAffineTransform(translationX: at.x, y: at.y))))
            }
        }
        
        private func fitted(in size: CGSize) -> CGSize {
            guard size.width > 0, size.height > 0 else { return .zero }
            var w = size.width, h = w / aspect
            if h > size.height { h = size.height; w = h * aspect }
            return CGSize(width: w, height: h)
        }
        
        // MARK: Time bar with the keys
        
        private var timeBar: some View {
            VStack(spacing: 4) {
                GeometryReader { geo in
                    ZStack(alignment: .leading) {
                        Capsule().fill(Color.white.opacity(0.1)).frame(height: 4)
                        ForEach(Array(keyTimes.enumerated()), id: \.offset) { _, t in
                            Image(systemName: "diamond.fill").font(.system(size: 10)).foregroundColor(Color.mdPrimary)
                                .position(x: geo.size.width * CGFloat(t / max(clip.duration, 0.01)), y: geo.size.height / 2)
                        }
                    }
                    .frame(height: 16)
                    .contentShape(Rectangle())
                    .gesture(DragGesture(minimumDistance: 0).onChanged { g in
                        time = Float(min(max(g.location.x / max(geo.size.width, 1), 0), 1)) * clip.duration
                    })
                }
                .frame(height: 16)
                Slider(value: Binding(get: { time }, set: { time = $0 }), in: 0...max(clip.duration, 0.01))
                Text(String(format: "%.2f / %.2f s", time, clip.duration))
                    .font(.system(size: 11, design: .monospaced)).foregroundColor(.white.opacity(0.6))
            }
        }
        
        // MARK: Frame
        
        private func loadFrame() {
            frameTask?.cancel()
            let name = clip.clipName, isImage = clip.type == .image
            let source = FreezeFrame.sourceSecond(of: clip, at: clip.startTime + time)
            let url = ProjectLibrary.playableURL(projectPath, name)
            frameTask = Task {
                if isImage {
                    if frame == nil, let image = UIImage(contentsOfFile: url.path) { await MainActor.run { frame = image } }
                    return
                }
                try? await Task.sleep(nanoseconds: 60_000_000)     // a scrub in flight asks for many frames: only the last is made
                if Task.isCancelled { return }
                let generator = AVAssetImageGenerator(asset: AVURLAsset(url: url))
                generator.appliesPreferredTrackTransform = true
                generator.maximumSize = CGSize(width: 1280, height: 1280)
                if let (cg, _) = try? await generator.image(at: CMTime(seconds: max(0, source), preferredTimescale: 600)), !Task.isCancelled {
                    await MainActor.run { frame = UIImage(cgImage: cg) }
                }
            }
        }
        
        // MARK: OK / Cancel
        
        private func cancel() {
            if let before { clip.videoProperties = before.properties; clip.keyframes = before.keys }
            onChanged()
            onClose()
        }
        
        private func commit() {
            defer { onClose() }
            guard let start = before else { return }
            let after = (properties: clip.videoProperties, keys: clip.keyframes)
            guard start.properties != after.properties || start.keys != after.keys else { return }
            let target = clip, changed = onChanged
            commandManager.execute(GenericCommand(
                description: "Crop / Zoom / Pan",
                undo: { target.videoProperties = start.properties; target.keyframes = start.keys; changed() },
                redo: { target.videoProperties = after.properties; target.keyframes = after.keys; changed() }))
        }
    }
}
