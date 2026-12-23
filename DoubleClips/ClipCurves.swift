import SwiftUI

// MARK: - Curves drawn on a clip
//
// Opacity as a line across the picture of a video / image / text clip, volume as a line across the waveform of a video (with sound)
// or audio clip, the way other editors show them. They are the clip's real properties, nothing new is stored: a clip that is not
// keyframed has one flat line (`valueOpacity` / `valueVolume`); a keyframed one has a point per keyframe that holds the property, and
// the line follows the same interpolation the preview and the export use. Keyframe times are seconds into the clip.
// The same model as Desktop's and Android's ClipCurve.
//
// On the selected clip the points can be edited in place:
//   - drag a point: move it in time and level (it lets go of 100 % when it comes close); a tap on it moves the playhead there;
//   - double-tap the line: add a point there; double-tap a point: delete it.
// A touch anywhere else is left alone, so the timeline still scrolls and the clip still selects / long-press-drags as before.
// Every gesture is ONE undo step, made when the finger lifts.

extension EditingView {

    enum ClipCurve {

        enum Channel: CaseIterable {
            case opacity, volume

            var type: VideoProperties.ValueType { self == .opacity ? .opacity : .volume }
            var minValue: Float { 0 }
            /// The level the top of the curve's band stands for (volume goes to 200 %, as its slider does).
            var maxValue: Float { self == .opacity ? 1 : 2 }
            var label: String { self == .opacity ? "Opacity" : "Volume" }

            func clamp(_ v: Float) -> Float {
                guard !v.isNaN else { return minValue }
                return min(max(v, minValue), maxValue)
            }
        }

        /// Which curves the clip shows (opacity first: it is drawn above the volume).
        static func channels(of clip: Clip) -> [Channel] {
            switch clip.type {
            case .video: return clip.isClipHasAudio ? [.opacity, .volume] : [.opacity]
            case .image, .text, .scene3D: return [.opacity]
            case .audio: return [.volume]
            default: return []
            }
        }

        static func plain(_ clip: Clip, _ ch: Channel) -> Float {
            ch == .volume ? clip.videoProperties.valueVolume : clip.videoProperties.valueOpacity
        }

        static func setPlain(_ clip: Clip, _ ch: Channel, _ value: Float) {
            if ch == .volume { clip.videoProperties.valueVolume = value } else { clip.videoProperties.valueOpacity = value }
        }

        static func animated(_ clip: Clip, _ ch: Channel) -> Bool {
            clip.keyframes.isAnimated(ch.type)
        }

        /// The curve's value `local` seconds into the clip.
        static func value(_ clip: Clip, _ ch: Channel, atLocal local: Float) -> Float {
            let v = animated(clip, ch)
                ? clip.keyframes.value(for: ch.type, base: clip.videoProperties, clipStartTime: clip.startTime, at: clip.startTime + local)
                : plain(clip, ch)
            return v.isFinite ? v : 1
        }

        /// The keyframes that make the curve's points (indices into `clip.keyframes.keyframes`), in time order. Empty for a flat line.
        static func pointIndices(_ clip: Clip, _ ch: Channel) -> [Int] {
            guard animated(clip, ch) else { return [] }
            let keys = clip.keyframes.keyframes
            return keys.indices.filter { keys[$0].animates(ch.type) }.sorted { keys[$0].time < keys[$1].time }
        }

        static func pointValue(_ clip: Clip, _ ch: Channel, _ index: Int) -> Float {
            clip.keyframes.keyframes[index].value.value(ch.type)
        }

        static func setPointValue(_ clip: Clip, _ ch: Channel, _ index: Int, _ value: Float) {
            clip.keyframes.keyframes[index].value.setValue(ch.clamp(value), ch.type)
        }

        /// Is this keyframe already shown as a point on one of the clip's curves, and nothing else? Such a keyframe gets no diamond of
        /// its own on the clip (it would sit on top of the point).
        static func drawnAsCurvePoint(_ clip: Clip, _ key: Keyframe) -> Bool {
            guard let list = key.channels, !list.isEmpty else { return false }
            let shown = channels(of: clip).map { $0.type }
            return list.allSatisfy { shown.contains($0) }
        }

        /// Adds a point at `local` seconds where the line is now (so the picture does not change). A flat curve starts animating.
        /// Returns the index of the keyframe that holds it.
        @discardableResult
        static func addPoint(_ clip: Clip, _ ch: Channel, atLocal local: Float, frameRate: Int) -> Int? {
            let t = min(max(local, 0), clip.duration)
            let level = animated(clip, ch) ? value(clip, ch, atLocal: t) : plain(clip, ch)
            clip.keyframes.setKey(ch.type, atLocal: t, value: level, base: clip.videoProperties,
                                  clipStartTime: clip.startTime, frameRate: frameRate)
            return clip.keyframes.keyframes.indices.first {
                clip.keyframes.keyframes[$0].animates(ch.type) && abs(clip.keyframes.keyframes[$0].time - t) <= EditingView.minimumKeyframeSpacing * 2
            }
        }

        /// Takes a point off the curve; the last one leaves the line flat at the value it had.
        static func removePoint(_ clip: Clip, _ ch: Channel, _ index: Int) {
            guard clip.keyframes.keyframes.indices.contains(index), clip.keyframes.keyframes[index].animates(ch.type) else { return }
            let holders = clip.keyframes.keyframes.filter { $0.animates(ch.type) }.count
            let time = clip.keyframes.keyframes[index].time
            if let held = clip.keyframes.removeKey(ch.type, atLocal: time), holders == 1 { setPlain(clip, ch, held) }
        }

        /// Moves a point in time, never past its neighbours on the same curve nor out of the clip.
        static func movePoint(_ clip: Clip, _ ch: Channel, _ index: Int, toLocal local: Float) {
            let pts = pointIndices(clip, ch)
            let gap = EditingView.minimumKeyframeSpacing * 2
            var lo: Float = 0, hi = clip.duration
            if let p = pts.firstIndex(of: index) {
                if p > 0 { lo = clip.keyframes.keyframes[pts[p - 1]].time + gap }
                if p < pts.count - 1 { hi = clip.keyframes.keyframes[pts[p + 1]].time - gap }
            }
            if hi < lo { hi = lo }
            clip.keyframes.keyframes[index].time = min(max(local, lo), hi)
        }

        /// What one gesture changes, for one undo step.
        struct Snap: Equatable {
            var properties: VideoProperties
            var keys: AnimatedProperty

            init(_ clip: Clip) {
                properties = clip.videoProperties
                keys = clip.keyframes
            }

            func restore(_ clip: Clip) {
                clip.videoProperties = properties
                clip.keyframes = keys
            }
        }
    }
}

/// The curves of one clip block, drawn over its picture / waveform.
struct ClipCurveOverlay: View {
    @ObservedObject var clip: EditingView.Clip
    let pps: CGFloat
    let blockWidth: CGFloat
    let height: CGFloat
    /// The clip is the single selected one: its points can be dragged.
    let editable: Bool
    let frameRate: Int
    /// A point was tapped: the playhead goes to this timeline time.
    var onSeek: (Float) -> Void = { _ in }
    /// One finished gesture: (name, before, after).
    var onEdit: (String, EditingView.ClipCurve.Snap, EditingView.ClipCurve.Snap) -> Void = { _, _, _ in }

    private typealias Channel = EditingView.ClipCurve.Channel

    /// The point being dragged.
    private struct Drag {
        var channel: Channel
        var index: Int
        var before: EditingView.ClipCurve.Snap
        var startTime: Float
        var startValue: Float
        var startLocation: CGPoint
        var moved = false
    }
    @State private var drag: Drag?

    /// Where the curve of `ch` lives: the opacity line in the upper half of a video with sound, its volume line in the lower half.
    private func band(_ ch: Channel) -> (top: CGFloat, bottom: CGFloat) {
        if clip.type == .audio { return (12, height - 8) }
        let withSound = clip.type == .video && clip.isClipHasAudio
        if withSound {
            let mid = (height / 2).rounded()
            return ch == .volume ? (mid + 3, height - 4) : (8, mid - 3)
        }
        return (8, height - 8)
    }

    private func y(_ ch: Channel, _ value: Float) -> CGFloat {
        let b = band(ch)
        let t = CGFloat((ch.clamp(value) - ch.minValue) / (ch.maxValue - ch.minValue))
        return b.bottom - t * (b.bottom - b.top)
    }

    private func level(_ ch: Channel, atY yy: CGFloat) -> Float {
        let b = band(ch)
        let t = Float((b.bottom - yy) / max(1, b.bottom - b.top))
        return ch.clamp(ch.minValue + t * (ch.maxValue - ch.minValue))
    }

    /// A point is pulled in from the very edge so a trim handle never covers it (the value is still the exact one).
    private func x(_ time: Float) -> CGFloat {
        let exact = CGFloat(time) * pps
        return editable ? min(max(exact, 14), max(14, blockWidth - 14)) : exact
    }

    /// Is there anything worth drawing on a clip nobody is editing: a keyframed curve, or a level other than the default.
    private func worthShowing(_ ch: Channel) -> Bool {
        EditingView.ClipCurve.animated(clip, ch) || abs(EditingView.ClipCurve.plain(clip, ch) - 1) > 0.005
    }

    private var shown: [Channel] {
        EditingView.ClipCurve.channels(of: clip).filter { editable || worthShowing($0) }
            .filter { band($0).bottom - band($0).top >= 8 }
    }

    /// The curve's points inside the clip: one past its end (trimmed, or pasted from a longer clip) would sit on the next clip.
    private func visiblePoints(_ ch: Channel) -> [Int] {
        EditingView.ClipCurve.pointIndices(clip, ch).filter { KeyframeCut.inside(clip.keyframes.keyframes[$0].time, clip) }
    }

    /// The curve as a path across the block: the two ends, every point, and steps between (an eased stretch is not a straight one).
    private func path(_ ch: Channel) -> Path {
        var xs: [CGFloat] = [0, blockWidth]
        let keys = EditingView.ClipCurve.pointIndices(clip, ch)
        if !keys.isEmpty {
            for i in keys { xs.append(min(max(CGFloat(clip.keyframes.keyframes[i].time) * pps, 0), blockWidth)) }
            let step = max(4, blockWidth / 300)
            var sx = step
            while sx < blockWidth { xs.append(sx); sx += step }
        }
        xs.sort()
        var p = Path()
        for (n, px) in xs.enumerated() {
            let pt = CGPoint(x: px, y: y(ch, EditingView.ClipCurve.value(clip, ch, atLocal: Float(px / max(pps, 0.001)))))
            if n == 0 { p.move(to: pt) } else { p.addLine(to: pt) }
        }
        return p
    }

    var body: some View {
        ZStack(alignment: .topLeading) {
            Canvas { context, size in
                for ch in shown {
                    let line = path(ch)
                    if editable && ch == .volume {
                        var guide = Path()
                        guide.move(to: CGPoint(x: 0, y: y(ch, 1)))
                        guide.addLine(to: CGPoint(x: size.width, y: y(ch, 1)))
                        context.stroke(guide, with: .color(.white.opacity(0.35)), style: StrokeStyle(lineWidth: 1, dash: [3, 4]))
                    }
                    context.stroke(line, with: .color(.black.opacity(0.45)),
                                   style: StrokeStyle(lineWidth: 3.2, lineCap: .round, lineJoin: .round))
                    context.stroke(line, with: .color(.white),
                                   style: StrokeStyle(lineWidth: 1.5, lineCap: .round, lineJoin: .round))
                    // The points of a clip nobody is editing are only dots (the editable ones are views, below).
                    if !editable {
                        for i in visiblePoints(ch) {
                            let k = clip.keyframes.keyframes[i]
                            let c = CGPoint(x: x(k.time), y: y(ch, k.value.value(ch.type)))
                            let dot = Path(ellipseIn: CGRect(x: c.x - 2.8, y: c.y - 2.8, width: 5.6, height: 5.6))
                            context.fill(dot, with: .color(.white))
                            context.stroke(dot, with: .color(.black.opacity(0.45)), lineWidth: 1)
                        }
                    }
                }
            }
            .frame(width: blockWidth, height: height)
            .allowsHitTesting(false)

            if editable {
                ForEach(shown, id: \.self) { ch in
                    lineHitArea(ch)
                    ForEach(visiblePoints(ch), id: \.self) { index in
                        pointView(ch, index)
                    }
                }
                chip
            }
        }
        .frame(width: blockWidth, height: height, alignment: .topLeading)
    }

    // MARK: Gestures

    /// A wide invisible strip along the line: a double tap on it adds a point there. It takes no other touch, so scrolling is unharmed.
    private func lineHitArea(_ ch: Channel) -> some View {
        let strip = path(ch).strokedPath(StrokeStyle(lineWidth: 30, lineCap: .round, lineJoin: .round))
        return Color.clear
            .contentShape(strip)
            .gesture(SpatialTapGesture(count: 2).onEnded { tap in
                let before = EditingView.ClipCurve.Snap(clip)
                let local = Float(tap.location.x / max(pps, 0.001))
                if EditingView.ClipCurve.addPoint(clip, ch, atLocal: local, frameRate: frameRate) != nil {
                    onEdit("Add \(ch.label) point", before, EditingView.ClipCurve.Snap(clip))
                }
            })
    }

    private func pointView(_ ch: Channel, _ index: Int) -> some View {
        let keys = clip.keyframes.keyframes
        let safe = keys.indices.contains(index)
        let time = safe ? keys[index].time : 0
        let value = safe ? keys[index].value.value(ch.type) : 1
        let active = drag?.index == index && drag?.channel == ch
        return Circle()
            .fill(Color.white)
            .overlay(Circle().stroke(Color.black.opacity(0.85), lineWidth: 1.5))
            .frame(width: active ? 16 : 12, height: active ? 16 : 12)
            .frame(width: 36, height: 36)
            .contentShape(Rectangle())
            .position(x: x(time), y: y(ch, value))
            .highPriorityGesture(
                DragGesture(minimumDistance: 2, coordinateSpace: .global)
                    .onChanged { v in moveChanged(ch, index, v) }
                    .onEnded { v in moveEnded(ch, index, v) }
            )
            .onTapGesture(count: 2) {
                let before = EditingView.ClipCurve.Snap(clip)
                EditingView.ClipCurve.removePoint(clip, ch, index)
                onEdit("Delete \(ch.label) point", before, EditingView.ClipCurve.Snap(clip))
            }
            .onTapGesture { onSeek(clip.startTime + time) }
    }

    private func moveChanged(_ ch: Channel, _ index: Int, _ v: DragGesture.Value) {
        guard clip.keyframes.keyframes.indices.contains(index) else { return }
        if drag == nil || drag?.startLocation != v.startLocation {
            drag = Drag(channel: ch, index: index, before: EditingView.ClipCurve.Snap(clip),
                        startTime: clip.keyframes.keyframes[index].time,
                        startValue: clip.keyframes.keyframes[index].value.value(ch.type),
                        startLocation: v.startLocation)
        }
        guard var d = drag else { return }
        d.moved = true
        drag = d
        EditingView.ClipCurve.movePoint(clip, ch, index, toLocal: d.startTime + Float(v.translation.width / max(pps, 0.001)))
        let target = y(ch, d.startValue) + v.translation.height
        var level = self.level(ch, atY: target)
        if abs(target - y(ch, 1)) < 6 { level = 1 }          // easy to put back to "as recorded"
        EditingView.ClipCurve.setPointValue(clip, ch, index, level)
    }

    private func moveEnded(_ ch: Channel, _ index: Int, _ v: DragGesture.Value) {
        defer { drag = nil }
        guard let d = drag, d.moved, clip.keyframes.keyframes.indices.contains(index) else { return }
        clip.keyframes.sortKeyframes()
        clip.keyframes.reassignKeyframes(frameRate: frameRate)      // the points land on whole frames
        onEdit("Move \(ch.label) point", d.before, EditingView.ClipCurve.Snap(clip))
    }

    /// "1.20 s  Volume 120 %" above the point being dragged.
    @ViewBuilder private var chip: some View {
        if let d = drag, d.moved, clip.keyframes.keyframes.indices.contains(d.index) {
            let k = clip.keyframes.keyframes[d.index]
            let text = String(format: "%.2fs  %@ %d%%", k.time, L(d.channel.label), Int((k.value.value(d.channel.type) * 100).rounded()))
            Text(text)
                .font(.system(size: 11, weight: .bold))
                .foregroundColor(.white)
                .padding(.horizontal, 8).padding(.vertical, 3)
                .background(Color.black.opacity(0.9)).cornerRadius(7)
                .position(x: min(max(x(k.time), 60), max(60, blockWidth - 60)),
                          y: max(12, y(d.channel, k.value.value(d.channel.type)) - 22))
                .allowsHitTesting(false)
        }
    }
}
