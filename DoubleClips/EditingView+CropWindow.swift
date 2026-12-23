import SwiftUI
import AVFoundation
#if canImport(UIKit)
import UIKit
#endif

// MARK: - Crop / Zoom / Pan window with keyframes (PowerDirector style)
//
// A full-screen window over the clip's own picture (the frame at the scrubbed time): the bright box is what stays visible, everything else
// is dimmed. Drag the box to pan, pinch (or the slider) to zoom. A time bar scrubs through the clip, with a diamond at each crop key;
// the key buttons add / remove a key at that time and jump between keys. Once the crop has a key, every change at a time writes a key
// there (zoom, pan X and pan Y are keyed together); without keys it is the clip's static crop. OK = one undo step, Cancel puts it all back.
// The box keeps the clip's frame shape (zoom 1...8, pan -1...1 as in VideoProperties).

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
        @State private var pinchBase: Float?
        @State private var dragBase: (x: Float, y: Float)?
        
        private let channels: [VideoProperties.ValueType] = [.cropZoom, .cropPanX, .cropPanY]
        
        // MARK: Values at the scrubbed time
        
        private var animated: Bool { channels.contains { clip.keyframes.isAnimated($0) } }
        private var globalTime: Float { clip.startTime + time }
        
        private func value(_ type: VideoProperties.ValueType) -> Float {
            clip.keyframes.isAnimated(type)
                ? clip.keyframes.value(for: type, base: clip.videoProperties, clipStartTime: clip.startTime, at: globalTime)
                : clip.videoProperties.value(type)
        }
        private var zoom: Float { min(max(value(.cropZoom), 1), 8) }
        /// The picture is cut to a template's frame: it can be moved inside the frame even without a zoom.
        private var fill: FrameFill { clip.frameFill }
        private var panX: Float { min(max(value(.cropPanX), -1), 1) }
        private var panY: Float { min(max(value(.cropPanY), -1), 1) }
        
        /// Writes the three values at the scrubbed time (a key there when the crop is animated, else the static values).
        private func write(zoom z: Float, panX px: Float, panY py: Float) {
            let zoomV = min(max(z, 1), 8)
            let x = fill.roomX(CGFloat(zoomV)) <= 0 ? 0 : min(max(px, -1), 1), y = fill.roomY(CGFloat(zoomV)) <= 0 ? 0 : min(max(py, -1), 1)
            if animated {
                var keys = clip.keyframes
                let base = clip.videoProperties
                keys.setKey(.cropZoom, atLocal: time, value: zoomV, base: base, clipStartTime: clip.startTime, frameRate: frameRate)
                keys.setKey(.cropPanX, atLocal: time, value: x, base: base, clipStartTime: clip.startTime, frameRate: frameRate)
                keys.setKey(.cropPanY, atLocal: time, value: y, base: base, clipStartTime: clip.startTime, frameRate: frameRate)
                clip.keyframes = keys
            } else {
                clip.videoProperties.valueCropZoom = zoomV
                clip.videoProperties.valueCropPanX = x
                clip.videoProperties.valueCropPanY = y
            }
            onChanged()
        }
        
        // MARK: Keys
        
        private var keyTimes: [Float] {
            var out: [Float] = []
            for k in clip.keyframes.keyframes where channels.contains(where: { k.animates($0) }) { out.append(k.time) }
            return out.sorted()
        }
        private var onKey: Bool { clip.keyframes.keyframeIndex(atLocal: time, animating: .cropZoom) != nil }
        
        private func addKey() {
            let z = zoom, x = panX, y = panY
            var keys = clip.keyframes
            let base = clip.videoProperties
            keys.setKey(.cropZoom, atLocal: time, value: z, base: base, clipStartTime: clip.startTime, frameRate: frameRate)
            keys.setKey(.cropPanX, atLocal: time, value: x, base: base, clipStartTime: clip.startTime, frameRate: frameRate)
            keys.setKey(.cropPanY, atLocal: time, value: y, base: base, clipStartTime: clip.startTime, frameRate: frameRate)
            clip.keyframes = keys
            onChanged()
        }
        
        private func removeKey() {
            var keys = clip.keyframes
            var kept: [VideoProperties.ValueType: Float] = [:]
            for type in channels { if let v = keys.removeKey(type, atLocal: time) { kept[type] = v } }
            // The last key leaves the crop where it was.
            if !channels.contains(where: { keys.isAnimated($0) }) {
                clip.videoProperties.valueCropZoom = kept[.cropZoom] ?? clip.videoProperties.valueCropZoom
                clip.videoProperties.valueCropPanX = kept[.cropPanX] ?? clip.videoProperties.valueCropPanX
                clip.videoProperties.valueCropPanY = kept[.cropPanY] ?? clip.videoProperties.valueCropPanY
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
                
                preview.padding(.horizontal, 12)
                
                timeBar.padding(.horizontal, 16)
                
                HStack(spacing: 18) {
                    keyButton("chevron.left.2", L("Previous keyframe")) { jump(forward: false) }
                    keyButton("diamond.fill", onKey ? L("Remove keyframe") : L("Add keyframe")) { if onKey { removeKey() } else { addKey() } }
                    keyButton("chevron.right.2", L("Next keyframe")) { jump(forward: true) }
                }
                
                VStack(spacing: 6) {
                    row("Zoom", Binding(get: { zoom }, set: { write(zoom: $0, panX: panX, panY: panY) }), 1...8, String(format: "%.2fx", zoom))
                    row("Position X", Binding(get: { panX }, set: { write(zoom: zoom, panX: $0, panY: panY) }), -1...1, String(format: "%.0f%%", panX * 100))
                        .disabled(fill.roomX(CGFloat(zoom)) <= 0)
                    row("Position Y", Binding(get: { panY }, set: { write(zoom: zoom, panX: panX, panY: $0) }), -1...1, String(format: "%.0f%%", panY * 100))
                        .disabled(fill.roomY(CGFloat(zoom)) <= 0)
                    HStack {
                        Button(L("Reset")) { write(zoom: 1, panX: 0, panY: 0) }.foregroundColor(Color.mdPrimary)
                        Spacer()
                        Text(L("Maintain aspect ratio")).font(.system(size: 11)).foregroundColor(.white.opacity(0.4))
                        Image(systemName: "checkmark.square.fill").foregroundColor(.white.opacity(0.3))
                    }
                }
                .padding(.horizontal, 16).padding(.bottom, 12)
            }
            .background(Color.black.ignoresSafeArea())
            .onAppear {
                before = (clip.videoProperties, clip.keyframes)
                time = min(max(0, 0), clip.duration)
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
        
        private var preview: some View {
            GeometryReader { geo in
                let fit = fitted(in: geo.size)
                let z = CGFloat(zoom)
                let bw = fit.width / (z * fill.x), bh = fit.height / (z * fill.y)
                let roomX = (fit.width - bw) / 2, roomY = (fit.height - bh) / 2
                let cx = fit.width / 2 + CGFloat(panX) * roomX, cy = fit.height / 2 + CGFloat(panY) * roomY
                ZStack {
                    if let frame {
                        Image(uiImage: frame).resizable().frame(width: fit.width, height: fit.height)
                    } else {
                        Rectangle().fill(Color.white.opacity(0.08)).frame(width: fit.width, height: fit.height)
                    }
                    // Dim outside the box (even-odd), then the box, thirds and corner handles.
                    Path { p in
                        p.addRect(CGRect(x: 0, y: 0, width: fit.width, height: fit.height))
                        p.addRect(CGRect(x: cx - bw / 2, y: cy - bh / 2, width: bw, height: bh))
                    }
                    .fill(Color.black.opacity(0.55), style: FillStyle(eoFill: true))
                    .frame(width: fit.width, height: fit.height)
                    Path { p in
                        let r = CGRect(x: cx - bw / 2, y: cy - bh / 2, width: bw, height: bh)
                        p.addRect(r)
                        for i in 1...2 {
                            let fx = r.minX + r.width * CGFloat(i) / 3, fy = r.minY + r.height * CGFloat(i) / 3
                            p.move(to: CGPoint(x: fx, y: r.minY)); p.addLine(to: CGPoint(x: fx, y: r.maxY))
                            p.move(to: CGPoint(x: r.minX, y: fy)); p.addLine(to: CGPoint(x: r.maxX, y: fy))
                        }
                    }
                    .stroke(Color.white.opacity(0.9), lineWidth: 1)
                    .frame(width: fit.width, height: fit.height)
                    ForEach(0..<4, id: \.self) { i in
                        Circle().fill(Color.white).frame(width: 10, height: 10)
                            .position(x: cx + (i % 2 == 0 ? -bw / 2 : bw / 2), y: cy + (i < 2 ? -bh / 2 : bh / 2))
                    }
                }
                .frame(width: fit.width, height: fit.height)
                .contentShape(Rectangle())
                .gesture(
                    DragGesture(minimumDistance: 0)
                        .onChanged { g in
                            if dragBase == nil { dragBase = (panX, panY) }
                            guard let base = dragBase, roomX > 0.5 || roomY > 0.5 else { return }
                            let nx = base.x + Float(g.translation.width / max(roomX, 1))
                            let ny = base.y + Float(g.translation.height / max(roomY, 1))
                            write(zoom: zoom, panX: nx, panY: ny)
                        }
                        .onEnded { _ in dragBase = nil }
                )
                .simultaneousGesture(
                    MagnificationGesture()
                        .onChanged { s in
                            if pinchBase == nil { pinchBase = zoom }
                            write(zoom: (pinchBase ?? 1) * Float(s), panX: panX, panY: panY)
                        }
                        .onEnded { _ in pinchBase = nil }
                )
                .position(x: geo.size.width / 2, y: geo.size.height / 2)
            }
            .frame(maxHeight: .infinity)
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
