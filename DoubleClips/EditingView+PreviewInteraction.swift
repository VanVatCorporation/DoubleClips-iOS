import SwiftUI
import UIKit
import Combine

// MARK: - On-canvas editing (Android: ClipRenderer.attachGestureControls)
//
//   tap        → select the clip under the finger
//   1-finger   → move  (PosX / PosY, canvas pixels)
//   pinch      → uniform scale (ScaleX & ScaleY multiplied by the same factor)
//   2-finger twist → rotate (degrees, snaps to 90° within 3°)
//   drag a handle of the selected clip → resize (desktop PreviewGizmo): a corner scales both axes
//              about the opposite corner, an edge handle stretches one axis in the clip's own
//              (rotated) frame about the opposite edge
//   moving / resizing snaps to the canvas edges + centre and to other visible clips, with pink
//              guide lines (Project Settings → Canvas Editing turns it off)
//
// Differences from Android, on purpose:
//   - Deltas are converted from screen points to canvas pixels (Android's own TODO: its moves
//     jitter when the canvas is scaled down to fit the screen).
//   - Every gesture is ONE undoable command (Android has no undo for these).
//   - If the clip has keyframes, the gesture edits the keyframe at the playhead, inserting one
//     first when there is none. Otherwise the change would be overwritten by interpolation.

extension EditingView {
    
    // MARK: Session (state of one gesture)
    
    final class PreviewEditSession: ObservableObject {
        @Published var tick = 0
        @Published var infoText: String?
        /// Canvas x / y of the snap line a move or resize is currently locked to (drawn as a guide).
        @Published var guideX: CGFloat?
        @Published var guideY: CGFloat?
        private(set) var target: Clip?
        /// The clip whose object `target` follows (motion tracking).
        private var trackTarget: Clip?
        
        // Handle resizing + snapping (EditingView+PreviewHandles.swift)
        private var handle: Int?
        /// What the grabbed handle does: resize the box, pull the corners, or move the pivot (GizmoModeState).
        private var kind = GizmoModeState.Mode.box
        private var flatQuad: [CGPoint] = []
        private var startQuad: [CGPoint] = []
        private var canvas: CGSize = .zero
        private var stretchToFull = false
        private var snapLines = CanvasGizmo.SnapLines()
        private var snappingOn = true
        private let feedback = UISelectionFeedbackGenerator()
        
        private var startProps = VideoProperties()
        private var startKeys = AnimatedProperty()
        private var basis = VideoProperties()
        /// Seconds into the clip the gesture happens at, and the frame rate keyframes snap to.
        private var localTime: Float = 0
        private var frameRate = 30
        /// The properties a gesture can change.
        private static let gestureChannels: [VideoProperties.ValueType] = [.posX, .posY, .rot, .scaleX, .scaleY] + VideoProperties.ValueType.perspective
        
        private var translation: CGSize = .zero
        private var scale: CGFloat = 1
        private var rotation: CGFloat = 0 // radians, clockwise
        private var fit: CGFloat = 1
        
        var isActive: Bool { target != nil }
        
        /// `handle`: the resize handle the gesture grabbed (nil = a move / pinch / twist). `otherQuads` are
        /// the other visible clips' boxes at the playhead, which the gesture can snap to.
        func begin(clip: Clip, playhead: Float, fit: CGFloat, frameRate: Int,
                   canvas: CGSize, stretchToFull: Bool, otherQuads: [[CGPoint]], handle: Int? = nil, kind: GizmoModeState.Mode = .box, timeline: Timeline? = nil) {
            self.kind = handle == nil ? .box : kind
            target = clip
            trackTarget = timeline.flatMap { MotionTrackApply.trackedTarget($0, clip) }
            self.fit = max(fit, 0.0001)
            self.canvas = canvas
            self.stretchToFull = stretchToFull
            self.handle = handle
            translation = .zero; scale = 1; rotation = 0
            startProps = clip.videoProperties
            startKeys = clip.keyframes
            // What is on screen at the playhead (static values, or the animated ones).
            basis = clip.keyframes.resolved(clip: clip, at: playhead)
            localTime = max(0, min(playhead - clip.startTime, clip.duration))
            self.frameRate = frameRate
            snapLines = CanvasGizmo.snapLines(canvas: canvas, others: otherQuads)
            snappingOn = UserDefaults.standard.object(forKey: Constants.PREF_CANVAS_SNAPPING_KEY) as? Bool ?? true
            guideX = nil; guideY = nil
            feedback.prepare()
            // The box the gesture started from (what is drawn at the playhead).
            startQuad = clip.quad(for: basis, canvas: canvas, stretchToFull: stretchToFull) ?? []
            flatQuad = clip.quad(for: basis, canvas: canvas, stretchToFull: stretchToFull, flat: true) ?? []
            if startQuad.count != 4 || flatQuad.count != 4 { self.handle = nil; self.kind = .box }
            livePivot = kind == .pivot ? basis : nil
        }
        
        func pan(_ t: CGSize) { translation = t; recompute() }
        func pinch(_ s: CGFloat) { guard handle == nil else { return }; scale = s; recompute() }
        func rotate(_ r: CGFloat) { guard handle == nil else { return }; rotation = r; recompute() }
        
        private func recompute() {
            guard let clip = target else { return }
            if kind == .pivot { movePivot(); return }
            var p = basis
            if let h = handle {
                if kind == .perspective {
                    guard let pulled = pulledCorners(h) else { return }
                    p = pulled
                } else {
                    p = scaledByHandle(h)
                }
            } else {
            p.valuePosX = basis.valuePosX + Float(translation.width / fit)
            p.valuePosY = basis.valuePosY + Float(translation.height / fit)
            
            // Text is a bitmap layer now (TextRenderer), so it scales and rotates like any clip.
            // (Android's drawtext can only move it.)
            do {
                p.valueScaleX = basis.valueScaleX * Float(scale)
                p.valueScaleY = basis.valueScaleY * Float(scale)
                
                if rotation != 0 {      // a plain move must not touch (or snap) the clip's rotation
                    var rot = basis.valueRot + Float(rotation * 180 / .pi)
                    rot = (rot + 360).truncatingRemainder(dividingBy: 720) - 360 // Android's [-360, 360) wrap
                    let snap = Constants.CANVAS_ROTATE_SNAP_DEGREE
                    let nearest = (rot / snap).rounded() * snap
                    if abs(rot - nearest) <= Constants.CANVAS_ROTATE_SNAP_THRESHOLD_DEGREE { rot = nearest }
                    p.valueRot = rot
                }
            }
            // A pure move snaps; combined with a pinch / twist it would fight the gesture.
            if snappingOn, scale == 1, rotation == 0 { snapMove(&p) } else { setGuides(x: nil, y: nil) }
            }
            
            // Per property: one the clip animates gets a keyframe at the playhead (or the one there changes),
            // one it doesn't is just its static value. Properties the gesture didn't change are left alone,
            // so a move never adds a keyframe for scale, opacity, ...
            var props = clip.videoProperties
            var keys = startKeys
            for type in Self.gestureChannels {
                let v = p.value(type)
                guard v != basis.value(type) else { continue }
                if keys.isAnimated(type) {
                    keys.setKey(type, atLocal: localTime, value: v, base: clip.videoProperties,
                                clipStartTime: clip.startTime, frameRate: frameRate)
                } else {
                    props.setValue(v, type)
                }
            }
            let state = LiveClipState(properties: props, keyframes: keys)
            LiveOverrides.shared.set(state, for: clip.id)
            
            if kind == .perspective, let h = handle {
                let c = p.perspective, i = h < 4 ? h : h - CanvasGizmo.top
                infoText = L("Perspective") + String(format: ": %+.1f%% | %+.1f%%", c[i * 2] * 100, c[i * 2 + 1] * 100)
            } else {
            infoText = String(format: "Pos X: %.0f | Pos Y: %.0f\nScale X: %.2f | Scale Y: %.2f | Rot: %.1f",
                              p.valuePosX, p.valuePosY, p.valueScaleX, p.valueScaleY, p.valueRot)
            }
            tick += 1
        }
        
        // MARK: Perspective and pivot
        
        /// The grabbed corner (or both corners of the grabbed edge) follows the finger; nil when the picture couldn't be drawn any more.
        private func pulledCorners(_ h: Int) -> VideoProperties? {
            var d = CGSize(width: translation.width / fit, height: translation.height / fit)
            let first = h < 4 ? h : h - CanvasGizmo.top
            var x: CGFloat?, y: CGFloat?
            if snappingOn, h < 4 {
                let limit = Constants.CANVAS_SNAP_SCREEN_POINTS / fit
                let at = CGPoint(x: startQuad[h].x + d.width, y: startQuad[h].y + d.height)
                x = snapLines.xs.min { abs($0 - at.x) < abs($1 - at.x) }.flatMap { abs($0 - at.x) <= limit ? $0 : nil }
                y = snapLines.ys.min { abs($0 - at.y) < abs($1 - at.y) }.flatMap { abs($0 - at.y) <= limit ? $0 : nil }
                if let x { d.width += x - at.x }
                if let y { d.height += y - at.y }
            }
            guard let step = Perspective.boxStep(flatQuad, d) else { return nil }
            var c = basis.perspective
            for i in h < 4 ? [first] : [first, (first + 1) % 4] { c[i * 2] += step.x; c[i * 2 + 1] += step.y }
            guard Perspective.drawable(c) else { return nil }
            setGuides(x: x, y: y)
            var p = basis
            p.perspective = c
            return p
        }
        
        /// The clip's values while its pivot is dragged (the picture doesn't change, so nothing is rendered).
        private(set) var livePivot: VideoProperties?
        
        /// The pivot follows the finger inside the box; the position changes with it so that the picture stays where it is.
        private func movePivot() {
            guard let clip = target,
                  let step = Perspective.boxStep(flatQuad, CGSize(width: translation.width / fit, height: translation.height / fit)) else { return }
            let w = hypot(flatQuad[1].x - flatQuad[0].x, flatQuad[1].y - flatQuad[0].y) * fit
            let h = hypot(flatQuad[3].x - flatQuad[0].x, flatQuad[3].y - flatQuad[0].y) * fit
            func at(_ value: CGFloat, _ length: CGFloat) -> Float {
                if snappingOn, let stop = [0, 0.5, 1].first(where: { abs($0 - value) * length <= Constants.CANVAS_SNAP_SCREEN_POINTS }) { return Float(stop) }
                return Float(min(max(value, 0), 1))
            }
            var p = basis
            p.valuePivotX = at(CGFloat(basis.valuePivotX) + step.x, w)
            p.valuePivotY = at(CGFloat(basis.valuePivotY) + step.y, h)
            if let moved = clip.quad(for: p, canvas: canvas, stretchToFull: stretchToFull, flat: true) {
                p.valuePosX += Float(flatQuad[0].x - moved[0].x)
                p.valuePosY += Float(flatQuad[0].y - moved[0].y)
            }
            livePivot = p
            infoText = String(format: "Pivot X: %.2f | Pivot Y: %.2f", p.valuePivotX, p.valuePivotY)
            tick += 1
        }
        
        /// The new pivot, and the position that goes with it: for the whole clip (every position keyframe moves along), or as a keyframe
        /// where the pivot is animated.
        private func finishPivot(_ clip: Clip, commandManager: CommandManager, onChanged: @escaping () -> Void) {
            guard let to = livePivot, to.valuePivotX != basis.valuePivotX || to.valuePivotY != basis.valuePivotY else { return }
            let beforeProps = startProps, beforeKeys = startKeys
            var props = beforeProps, keys = beforeKeys
            if keys.isAnimated(.pivotX) || keys.isAnimated(.pivotY) {
                for type in [VideoProperties.ValueType.pivotX, .pivotY, .posX, .posY] {
                    if keys.isAnimated(type) {
                        keys.setKey(type, atLocal: localTime, value: to.value(type), base: beforeProps, clipStartTime: clip.startTime, frameRate: frameRate)
                    } else {
                        props.setValue(props.value(type) + to.value(type) - basis.value(type), type)
                    }
                }
            } else {
                func move(_ p: inout VideoProperties) {
                    p.valuePivotX = to.valuePivotX; p.valuePivotY = to.valuePivotY
                    p.valuePosX += to.valuePosX - basis.valuePosX; p.valuePosY += to.valuePosY - basis.valuePosY
                }
                move(&props)
                for i in keys.keyframes.indices { move(&keys.keyframes[i].value) }
            }
            commandManager.execute(GenericCommand(
                description: "Pivot: \(clip.clipName)",
                undo: { clip.videoProperties = beforeProps; clip.keyframes = beforeKeys; onChanged() },
                redo: { clip.videoProperties = props; clip.keyframes = keys; onChanged() }
            ))
        }
        
        // MARK: Resize handles + snapping
        
        /// Desktop PreviewGizmo.scaleTo: the grabbed handle follows the finger along the line from the
        /// opposite handle (the anchor) through where it started; f = how far along that line it now is
        /// (1 = unchanged). Every handle is the same formula: corners scale both axes, top / bottom only Y,
        /// left / right only X; PosX / PosY then shift so the anchor stays where it was.
        private func scaledByHandle(_ h: Int) -> VideoProperties {
            var p = basis
            guard let clip = target, startQuad.count == 4 else { return p }
            let grabbed = CanvasGizmo.handlePoint(startQuad, h)
            let anchor = CanvasGizmo.handlePoint(startQuad, CanvasGizmo.opposite(h))
            // The handle moves by the finger's movement, so a touch beside the dot doesn't make it jump.
            let pointer = CGPoint(x: grabbed.x + translation.width / fit, y: grabbed.y + translation.height / fit)
            let vx = grabbed.x - anchor.x, vy = grabbed.y - anchor.y
            let len2 = vx * vx + vy * vy
            guard len2 > 1e-3 else { return p }
            var f = ((pointer.x - anchor.x) * vx + (pointer.y - anchor.y) * vy) / len2
            f = max(Constants.CANVAS_MIN_SCALE_FACTOR, f)
            if snappingOn {
                let snapped = CanvasGizmo.scaleSnap(anchor: anchor, vx: vx, vy: vy, f: f, lines: snapLines,
                                                    threshold: Constants.CANVAS_SNAP_SCREEN_POINTS / fit)
                f = max(Constants.CANVAS_MIN_SCALE_FACTOR, snapped.f)
                setGuides(x: snapped.lineX, y: snapped.lineY)
            } else {
                setGuides(x: nil, y: nil)
            }
            
            if h < 4 {
                p.valueScaleX = basis.valueScaleX * Float(f)
                p.valueScaleY = basis.valueScaleY * Float(f)
            } else if h == CanvasGizmo.top || h == CanvasGizmo.bottom {
                p.valueScaleY = basis.valueScaleY * Float(f)
            } else {
                p.valueScaleX = basis.valueScaleX * Float(f)
            }
            if let q = clip.quad(for: p, canvas: canvas, stretchToFull: stretchToFull), q.count == 4 {
                let pt = CanvasGizmo.handlePoint(q, CanvasGizmo.opposite(h))
                p.valuePosX += Float(anchor.x - pt.x)
                p.valuePosY += Float(anchor.y - pt.y)
            }
            return p
        }
        
        /// Nudges PosX / PosY so the clip's left / centre / right (and top / middle / bottom) land on a snap
        /// line when within a few screen points.
        private func snapMove(_ p: inout VideoProperties) {
            guard let clip = target,
                  let q = clip.quad(for: p, canvas: canvas, stretchToFull: stretchToFull), q.count == 4 else {
                setGuides(x: nil, y: nil)
                return
            }
            let snap = CanvasGizmo.moveSnap(quad: q, lines: snapLines,
                                            threshold: Constants.CANVAS_SNAP_SCREEN_POINTS / fit)
            if let dx = snap.shiftX { p.valuePosX += Float(dx) }
            if let dy = snap.shiftY { p.valuePosY += Float(dy) }
            setGuides(x: snap.lineX, y: snap.lineY)
        }
        
        /// Shows / hides the guide lines; a light tick when the clip latches onto a new line.
        private func setGuides(x: CGFloat?, y: CGFloat?) {
            if (x != nil && x != guideX) || (y != nil && y != guideY) {
                feedback.selectionChanged()
                feedback.prepare()
            }
            if guideX != x { guideX = x }
            if guideY != y { guideY = y }
        }
        
        /// Commit as a single undo step (or drop silently if nothing changed).
        func finish(commandManager: CommandManager, onChanged: @escaping () -> Void) {
            guard let clip = target else { return }
            defer {
                target = nil
                handle = nil
                LiveOverrides.shared.clear(clip.id)
                infoText = nil
                guideX = nil; guideY = nil
                kind = .box; livePivot = nil
                tick += 1
            }
            if kind == .pivot { finishPivot(clip, commandManager: commandManager, onChanged: onChanged); return }
            guard let state = LiveOverrides.shared.state(for: clip.id) else { return }
            
            let beforeProps = startProps, beforeKeys = startKeys
            var afterProps = state.properties, afterKeys = state.keyframes
            guard beforeProps != afterProps || !Self.sameKeyframes(beforeKeys, afterKeys) else { return }
            
            // A clip that follows an object: its new place relative to it, for the whole track, not one odd keyframe.
            let beforeTracking = clip.motionTracking
            if beforeTracking?.isApplied == true, let followed = trackTarget {
                let at = clip.startTime + localTime
                let end = afterKeys.resolved(base: afterProps, clipStartTime: clip.startTime, at: at)
                if end.valueRot == basis.valueRot, end.perspective == basis.perspective {
                    MotionTrackApply.adjust(clip, followed, MotionTrackApply.Stage(canvas: canvas, stretch: stretchToFull, frameRate: frameRate), at: at,
                                            dx: Double(end.valuePosX - basis.valuePosX), dy: Double(end.valuePosY - basis.valuePosY),
                                            scaleX: basis.valueScaleX == 0 ? 1 : Double(end.valueScaleX / basis.valueScaleX),
                                            scaleY: basis.valueScaleY == 0 ? 1 : Double(end.valueScaleY / basis.valueScaleY))
                    afterProps = clip.videoProperties
                    afterKeys = clip.keyframes
                }
            }
            let afterTracking = clip.motionTracking, newProps = afterProps, newKeys = afterKeys
            
            commandManager.execute(GenericCommand(
                description: "Move/Transform: \(clip.clipName)",
                undo: { clip.videoProperties = beforeProps; clip.keyframes = beforeKeys; clip.motionTracking = beforeTracking; onChanged() },
                redo: { clip.videoProperties = newProps; clip.keyframes = newKeys; clip.motionTracking = afterTracking; onChanged() }
            ))
        }
        
        private static func sameKeyframes(_ a: AnimatedProperty, _ b: AnimatedProperty) -> Bool { a == b }
    }
    
    // MARK: UIKit gesture surface
    
    struct PreviewGestureSurface: UIViewRepresentable {
        var onTap: (CGPoint) -> Void
        /// (location in view points, started with two fingers)
        var onBegin: (CGPoint, Bool) -> Void
        var onPan: (CGSize) -> Void
        var onPinch: (CGFloat) -> Void
        var onRotate: (CGFloat) -> Void
        var onEnd: () -> Void
        
        func makeCoordinator() -> Coordinator { Coordinator(self) }
        
        func makeUIView(context: Context) -> UIView {
            let view = UIView()
            view.backgroundColor = .clear
            let c = context.coordinator
            let tap = UITapGestureRecognizer(target: c, action: #selector(Coordinator.handleTap(_:)))
            let pan = UIPanGestureRecognizer(target: c, action: #selector(Coordinator.handlePan(_:)))
            pan.maximumNumberOfTouches = 1 // two fingers are pinch/rotate, as on Android
            let pinch = UIPinchGestureRecognizer(target: c, action: #selector(Coordinator.handlePinch(_:)))
            let rotation = UIRotationGestureRecognizer(target: c, action: #selector(Coordinator.handleRotation(_:)))
            for g in [tap, pan, pinch, rotation] as [UIGestureRecognizer] {
                g.delegate = c
                view.addGestureRecognizer(g)
            }
            return view
        }
        
        func updateUIView(_ uiView: UIView, context: Context) {
            context.coordinator.parent = self
        }
        
        final class Coordinator: NSObject, UIGestureRecognizerDelegate {
            var parent: PreviewGestureSurface
            private var began = Set<ObjectIdentifier>()
            
            init(_ parent: PreviewGestureSurface) { self.parent = parent }
            
            func gestureRecognizer(_ g: UIGestureRecognizer,
                                   shouldRecognizeSimultaneouslyWith other: UIGestureRecognizer) -> Bool { true }
            
            @objc func handleTap(_ g: UITapGestureRecognizer) {
                if g.state == .ended { parent.onTap(g.location(in: g.view)) }
            }
            @objc func handlePan(_ g: UIPanGestureRecognizer) {
                // A pan is recognised only after the finger has moved a few points: hit-test (clip /
                // handle) where it first touched, which is the current spot minus the translation so far.
                track(g, twoFinger: false, start: {
                    let l = g.location(in: g.view), t = g.translation(in: g.view)
                    return CGPoint(x: l.x - t.x, y: l.y - t.y)
                }) {
                    let t = g.translation(in: g.view)
                    parent.onPan(CGSize(width: t.x, height: t.y))
                }
            }
            @objc func handlePinch(_ g: UIPinchGestureRecognizer) {
                track(g, twoFinger: true) { parent.onPinch(g.scale) }
            }
            @objc func handleRotation(_ g: UIRotationGestureRecognizer) {
                track(g, twoFinger: true) { parent.onRotate(g.rotation) }
            }
            
            /// One session spans every recognizer that is active at once; it ends with the last one.
            private func track(_ g: UIGestureRecognizer, twoFinger: Bool, start: (() -> CGPoint)? = nil,
                               _ change: () -> Void) {
                let id = ObjectIdentifier(g)
                switch g.state {
                case .began:
                    if began.isEmpty { parent.onBegin(start?() ?? g.location(in: g.view), twoFinger) }
                    began.insert(id)
                    change()
                case .changed:
                    if began.contains(id) { change() }
                case .ended, .cancelled, .failed:
                    if began.remove(id) != nil, began.isEmpty { parent.onEnd() }
                default:
                    break
                }
            }
        }
    }
    
    // MARK: Overlay (selection box + info + gestures)
    
    struct PreviewInteractionLayer: View {
        let timeline: Timeline
        let selectedClipID: UUID?
        let playhead: Float
        let settings: VideoSettings
        let commandManager: CommandManager
        @ObservedObject var session: PreviewEditSession
        let onSelect: (Clip) -> Void
        let onLiveChange: () -> Void
        let onChanged: () -> Void
        
        /// Mask editing (EditingView+Mask.swift): while on, every gesture drives the selected clip's mask.
        @ObservedObject private var maskEdit = MaskEditState.shared
        @ObservedObject private var gizmo = GizmoModeState.shared
        /// The Background panel's eyedropper (EditingView+Background.swift): while it waits, a tap takes a colour instead of selecting.
        @ObservedObject private var chromaEdit = ChromaEditState.shared
        @StateObject private var maskSession = MaskEditSession()
        
        var body: some View {
            GeometryReader { geo in
                let canvas = CGSize(width: CGFloat(max(settings.videoWidth, 1)), height: CGFloat(max(settings.videoHeight, 1)))
                // Same fit as VideoPlayer's .resizeAspect: centered, letterboxed.
                let fit = max(0.0001, min(geo.size.width / canvas.width, geo.size.height / canvas.height))
                let origin = CGPoint(x: (geo.size.width - canvas.width * fit) / 2,
                                     y: (geo.size.height - canvas.height * fit) / 2)
                
                ZStack(alignment: .bottom) {
                    PreviewGestureSurface(
                        onTap: { point in
                            if chromaEdit.isPicking { pickChromaColor(at: point, canvas: canvas, fit: fit, origin: origin); return }
                            if maskEdit.isEditing { return }
                            if let hit = hits(at: point, canvas: canvas, fit: fit, origin: origin).first { onSelect(hit) }
                        },
                        onBegin: { point, twoFinger in
                            if chromaEdit.isPicking { return }      // the eyedropper only listens for taps
                            // Mask editing: the gesture belongs to the mask of the selected clip.
                            if maskEdit.isEditing,
                               let clip = maskTarget(),
                               !clip.masks.isEmpty,
                               let quad = maskQuad(clip, canvas: canvas),
                               let frame = MaskFrame(quad: quad) {
                                maskSession.begin(clip: clip, index: min(maskEdit.selected, clip.masks.count - 1),
                                                  playhead: playhead, frameRate: settings.frameRate, frame: frame,
                                                  canvasPoint: CGPoint(x: (point.x - origin.x) / fit, y: (point.y - origin.y) / fit),
                                                  fit: fit)
                                return
                            }
                            let candidates = hits(at: point, canvas: canvas, fit: fit, origin: origin)
                            let selected = visualClips().first { $0.id == selectedClipID && $0.isActive(at: playhead) }
                            
                            // A finger that lands on a handle of the selected clip resizes it; handles
                            // win over the move area (and over clips stacked on top).
                            if !twoFinger, let selected,
                               let quad = selected.previewQuad(at: playhead, canvas: canvas, stretchToFull: settings.isStretchToFull,
                                                               live: LiveOverrides.shared.state(for: selected.id)) {
                                let screen = quad.map { CGPoint(x: origin.x + $0.x * fit, y: origin.y + $0.y * fit) }
                                let kind = gizmo.mode(for: selected.id)
                                let grabbed: Int?
                                if kind == .pivot {
                                    let at = pivotPoint(selected, canvas: canvas, fit: fit, origin: origin)
                                    grabbed = at.map { hypot(point.x - $0.x, point.y - $0.y) <= Constants.CANVAS_HANDLE_HIT_POINTS * 1.3 } == true ? 0 : nil
                                } else {
                                    grabbed = CanvasGizmo.hit(screenQuad: screen, at: point)
                                }
                                if let h = grabbed {
                                    session.begin(clip: selected, playhead: playhead, fit: fit, frameRate: settings.frameRate,
                                                  canvas: canvas, stretchToFull: settings.isStretchToFull,
                                                  otherQuads: otherQuads(excluding: selected.id, canvas: canvas), handle: h, kind: kind, timeline: timeline)
                                    return
                                }
                            }
                            
                            let chosen: Clip?
                            if twoFinger {
                                chosen = selected ?? candidates.first
                            } else if let selected, candidates.contains(where: { $0.id == selected.id }) {
                                chosen = selected   // dragging inside the selected clip never grabs one above it
                            } else {
                                chosen = candidates.first
                            }
                            if let chosen {
                                session.begin(clip: chosen, playhead: playhead, fit: fit, frameRate: settings.frameRate,
                                              canvas: canvas, stretchToFull: settings.isStretchToFull,
                                              otherQuads: otherQuads(excluding: chosen.id, canvas: canvas), timeline: timeline)
                            }
                        },
                        onPan: {
                            if maskSession.isActive { maskSession.pan($0); onLiveChange() }
                            else if session.isActive { session.pan($0); onLiveChange() }
                        },
                        onPinch: {
                            if maskSession.isActive { maskSession.pinch($0); onLiveChange() }
                            else if session.isActive { session.pinch($0); onLiveChange() }
                        },
                        onRotate: {
                            if maskSession.isActive { maskSession.rotate($0); onLiveChange() }
                            else if session.isActive { session.rotate($0); onLiveChange() }
                        },
                        onEnd: {
                            if maskSession.isActive { maskSession.finish(commandManager: commandManager, onChanged: onChanged) }
                            else { session.finish(commandManager: commandManager, onChanged: onChanged) }
                        }
                    )
                    
                    trackerBoxes(canvas: canvas, fit: fit, origin: origin)
                        .allowsHitTesting(false)
                    
                    if maskEdit.isEditing {
                        maskOverlay(canvas: canvas, fit: fit, origin: origin)
                            .allowsHitTesting(false)
                    } else {
                        selectionBox(canvas: canvas, fit: fit, origin: origin)
                            .allowsHitTesting(false)
                    }
                    
                    guides(canvas: canvas, fit: fit, origin: origin)
                        .allowsHitTesting(false)
                    
                    if chromaEdit.isPicking {
                        Text(L("Tap the colour to remove"))
                            .font(.system(size: 12, weight: .semibold))
                            .foregroundColor(.white)
                            .padding(.horizontal, 12).padding(.vertical, 7)
                            .background(Color.black.opacity(0.65))
                            .cornerRadius(14)
                            .frame(maxHeight: .infinity, alignment: .top)
                            .padding(.top, 8)
                            .allowsHitTesting(false)
                    }
                    
                    if let info = session.infoText {
                        Text(info)
                            .font(.system(size: 11, design: .monospaced))
                            .foregroundColor(.white)
                            .multilineTextAlignment(.center)
                            .padding(6)
                            .background(Color.black.opacity(0.6))
                            .cornerRadius(6)
                            .padding(.bottom, 8)
                            .allowsHitTesting(false)
                    }
                }
            }
        }
        
        // MARK: Helpers
        
        /// The eyedropper: the spot tapped on the preview, as fractions of the target clip's own box, goes to the Background panel.
        private func pickChromaColor(at point: CGPoint, canvas: CGSize, fit: CGFloat, origin: CGPoint) {
            guard let id = chromaEdit.targetClipID,
                  let clip = timeline.tracks.flatMap({ $0.clips }).first(where: { $0.id == id }),
                  let quad = clip.previewQuad(at: playhead, canvas: canvas, stretchToFull: settings.isStretchToFull,
                                              live: LiveOverrides.shared.state(for: clip.id)) else { return }
            let canvasPoint = CGPoint(x: (point.x - origin.x) / fit, y: (point.y - origin.y) / fit)
            guard var uv = ChromaSampler.boxPoint(of: canvasPoint, in: quad) else { return }
            // From the clip's frame to its picture: mirrored, cropped, cut to a template's frame.
            let p = clip.keyframes.resolved(clip: clip, at: playhead)
            if clip.videoProperties.flipH { uv.x = 1 - uv.x }
            if clip.videoProperties.flipV { uv.y = 1 - uv.y }
            let shown = (settings.isStretchToFull ? FrameFill() : clip.frameFill)
                .window(zoom: CGFloat(p.valueCropZoom), panX: CGFloat(p.valueCropPanX), panY: CGFloat(p.valueCropPanY))
            uv = CGPoint(x: (uv.x - 0.5) / shown.x + 0.5 + shown.shiftX, y: (uv.y - 0.5) / shown.y + 0.5 + shown.shiftY)
            chromaEdit.onSample?(uv)
        }
        
        /// The selected clip when it can carry a mask and is on screen at the playhead: a picture clip or an effect clip.
        private func maskTarget() -> Clip? {
            guard let id = selectedClipID else { return nil }
            return timeline.tracks.flatMap { $0.clips }.first {
                $0.id == id && ($0.isVisualClip || $0.type == .effect) && $0.isActive(at: playhead)
            }
        }
        
        /// The box the mask lives in, in canvas pixels: the clip's quad, or the whole canvas for an effect clip.
        private func maskQuad(_ clip: Clip, canvas: CGSize) -> [CGPoint]? {
            if clip.type == .effect {
                return [CGPoint(x: 0, y: 0), CGPoint(x: canvas.width, y: 0),
                        CGPoint(x: canvas.width, y: canvas.height), CGPoint(x: 0, y: canvas.height)]
            }
            return clip.previewQuad(at: playhead, canvas: canvas, stretchToFull: settings.isStretchToFull,
                                    live: LiveOverrides.shared.state(for: clip.id), flat: true)     // a mask works in the clip's own box
        }
        
        /// The selected clip's mask outline + handles (live while a mask gesture is running), with a Done pill.
        @ViewBuilder
        private func maskOverlay(canvas: CGSize, fit: CGFloat, origin: CGPoint) -> some View {
            let _ = maskSession.tick       // redraw while a mask gesture is running
            if let clip = maskTarget(),
               case let masks = clip.resolvedMasks(at: playhead, live: LiveOverrides.shared.state(for: clip.id)),
               !masks.isEmpty,
               let quad = maskQuad(clip, canvas: canvas),
               let frame = MaskFrame(quad: quad) {
                let pts = quad.map { CGPoint(x: origin.x + $0.x * fit, y: origin.y + $0.y * fit) }
                ZStack {
                    Path { path in
                        path.move(to: pts[0])
                        for p in pts.dropFirst() { path.addLine(to: p) }
                        path.closeSubpath()
                    }
                    .stroke(Color.white.opacity(0.5), style: StrokeStyle(lineWidth: 1, dash: [6, 4]))
                    
                    MaskOverlay(masks: masks, selected: maskEdit.selected, frame: frame, fit: fit, origin: origin)
                }
            }
        }
        
        /// Draw order (bottom → top) — identical to the compositor's layer order.
        private func visualClips() -> [Clip] {
            timeline.tracks
                .sorted { $0.timelineIndex < $1.timelineIndex }
                .flatMap { $0.clips.sorted { $0.startTime < $1.startTime } }
                .filter { $0.isVisualClip }
        }
        
        /// The other visible clips' boxes at the playhead: what a move / resize can snap to.
        private func otherQuads(excluding id: UUID, canvas: CGSize) -> [[CGPoint]] {
            visualClips().compactMap { clip in
                guard clip.id != id, clip.isActive(at: playhead) else { return nil }
                return clip.previewQuad(at: playhead, canvas: canvas, stretchToFull: settings.isStretchToFull)
            }
        }
        
        /// The clip's pivot on the screen (live while it is dragged).
        private func pivotPoint(_ clip: Clip, canvas: CGSize, fit: CGFloat, origin: CGPoint) -> CGPoint? {
            let live = LiveOverrides.shared.state(for: clip.id)
            let p = session.target?.id == clip.id ? session.livePivot : nil
            let props = p ?? (live?.keyframes ?? clip.keyframes).resolved(base: live?.properties ?? clip.videoProperties, clipStartTime: clip.startTime, at: playhead)
            guard let q = clip.quad(for: props, canvas: canvas, stretchToFull: settings.isStretchToFull, flat: true), q.count == 4 else { return nil }
            let u = CGFloat(props.valuePivotX), v = CGFloat(props.valuePivotY)
            return CGPoint(x: origin.x + (q[0].x + u * (q[1].x - q[0].x) + v * (q[3].x - q[0].x)) * fit,
                           y: origin.y + (q[0].y + u * (q[1].y - q[0].y) + v * (q[3].y - q[0].y)) * fit)
        }
        
        /// The boxes of followed objects (motion tracking) whose clip asks for it, also while playing.
        private func trackerBoxes(canvas: CGSize, fit: CGFloat, origin: CGPoint) -> some View {
            let stage = MotionTrackApply.Stage(canvas: canvas, stretch: settings.isStretchToFull, frameRate: settings.frameRate)
            // While a clip is dragged its new place is not in the timeline yet: the box would stay behind.
            let boxes = session.isActive ? [] : MotionTrackApply.shownBoxes(timeline, at: playhead, stage)
            return Path { path in
                for q in boxes {
                    path.addLines(q.map { CGPoint(x: origin.x + $0.x * fit, y: origin.y + $0.y * fit) })
                    path.closeSubpath()
                }
            }
            .stroke(Color(hex: "#FFCC00"), lineWidth: 2)
        }
        
        /// Snap guides: pink lines across the canvas while a move / resize is latched onto a line.
        @ViewBuilder
        private func guides(canvas: CGSize, fit: CGFloat, origin: CGPoint) -> some View {
            Path { path in
                if let x = session.guideX {
                    let sx = origin.x + x * fit
                    path.move(to: CGPoint(x: sx, y: origin.y))
                    path.addLine(to: CGPoint(x: sx, y: origin.y + canvas.height * fit))
                }
                if let y = session.guideY {
                    let sy = origin.y + y * fit
                    path.move(to: CGPoint(x: origin.x, y: sy))
                    path.addLine(to: CGPoint(x: origin.x + canvas.width * fit, y: sy))
                }
            }
            .stroke(Color(red: 1, green: 0.25, blue: 0.65), lineWidth: 1)
        }
        
        /// Clips under a view point, topmost first.
        private func hits(at point: CGPoint, canvas: CGSize, fit: CGFloat, origin: CGPoint) -> [Clip] {
            let canvasPoint = CGPoint(x: (point.x - origin.x) / fit, y: (point.y - origin.y) / fit)
            return visualClips().reversed().filter { clip in
                guard clip.isActive(at: playhead),
                      let quad = clip.previewQuad(at: playhead, canvas: canvas, stretchToFull: settings.isStretchToFull,
                                                  live: LiveOverrides.shared.state(for: clip.id)) else { return false }
                return ClipGeometry.contains(canvasPoint, quad: quad)
            }
        }
        
        @ViewBuilder
        private func selectionBox(canvas: CGSize, fit: CGFloat, origin: CGPoint) -> some View {
            if let id = session.target?.id ?? selectedClipID,
               let clip = visualClips().first(where: { $0.id == id }),
               clip.isActive(at: playhead),
               let quad = clip.previewQuad(at: playhead, canvas: canvas, stretchToFull: settings.isStretchToFull,
                                           live: LiveOverrides.shared.state(for: clip.id)) {
                let pts = quad.map { CGPoint(x: origin.x + $0.x * fit, y: origin.y + $0.y * fit) }
                let kind = gizmo.mode(for: id)
                let accent = Color(hex: "#FFB340")
                let color = kind == .perspective ? accent : Color.white
                ZStack {
                    Path { path in
                        path.move(to: pts[0])
                        for p in pts.dropFirst() { path.addLine(to: p) }
                        path.closeSubpath()
                    }
                    .stroke(color, style: StrokeStyle(lineWidth: 1.5, dash: [6, 4]))
                    
                    if kind == .pivot, let at = pivotPoint(clip, canvas: canvas, fit: fit, origin: origin) {
                        Circle().fill(Color.black.opacity(0.35)).overlay(Circle().stroke(accent, lineWidth: 2)).frame(width: 18, height: 18).position(at)
                        Path { path in
                            path.move(to: CGPoint(x: at.x - 15, y: at.y)); path.addLine(to: CGPoint(x: at.x + 15, y: at.y))
                            path.move(to: CGPoint(x: at.x, y: at.y - 15)); path.addLine(to: CGPoint(x: at.x, y: at.y + 15))
                        }
                        .stroke(accent, lineWidth: 2)
                    }
                    // Edge handles (a short bar along the edge) where the edge is long enough on screen.
                    if kind != .pivot {
                    ForEach(0..<4, id: \.self) { i in
                        if CanvasGizmo.edgeIsLongEnough(pts, edge: i) {
                            let a = pts[i], b = pts[(i + 1) % 4]
                            Capsule().fill(color)
                                .frame(width: 18, height: 6)
                                .overlay(Capsule().stroke(Color.black.opacity(0.4), lineWidth: 0.5))
                                .rotationEffect(.radians(atan2(b.y - a.y, b.x - a.x)))
                                .position(CGPoint(x: (a.x + b.x) / 2, y: (a.y + b.y) / 2))
                        }
                    }
                    ForEach(0..<4, id: \.self) { i in
                        Circle().fill(color).frame(width: 11, height: 11)
                            .overlay(Circle().stroke(Color.black.opacity(0.4), lineWidth: 0.5))
                            .position(pts[i])
                    }
                    }
                }
            }
        }
    }
}
