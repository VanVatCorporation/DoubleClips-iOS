import AVFoundation
import CoreImage
import UIKit

// MARK: - Preview compositor
//
// AVPlayer's default pipeline can only show one video track at a time and knows nothing about
// keyframes, so the preview ignored position/scale/rotation/opacity/color, overlapping tracks,
// images and text. This file is the iOS counterpart of Android's OpenGLEdit/FFmpegEdit
// per-frame math, run through an `AVVideoCompositing` implementation on Core Image.
//
// Semantics copied from Android (OpenGLEdit.buildClipMvp / FFmpegEdit):
//   - Canvas = project resolution (project.settings), origin top-left, +Y down, pixels.
//   - PosX/PosY = canvas position of the clip's UNSCALED, unrotated top-left corner.
//   - Scale and rotation happen around the pivot (normalized 0..1 of the clip); the pivot
//     itself never moves. Base size = clip size (or the canvas when stretch-to-full).
//   - Rotation is stored in degrees; positive = clockwise.
//   - Layers draw in track order, later tracks on top.
//   - TEXT is drawn into its own bitmap (TextRenderer: font, colour, outline, shadow, box) and then
//     placed like any other layer. Its centre starts on the canvas centre (drawtext's
//     x=(w-text_w)/2), offset by PosX/PosY, but unlike Android's drawtext it also honours scale,
//     rotation about the pivot, opacity, colour adjustments and clip in/out animations.
//   - Clip in / out animations (assets/animations JSON, see ClipAnimation.swift) are evaluated per
//     frame and combined with the clip's own properties exactly as OpenGLEdit does: additive
//     (offset, rotation, hue, brightness, temperature), multiplicative (opacity, scale, saturation),
//     standalone (contrast, blur, warp). Videos and images only, as on Android.

extension EditingView {
    
    // MARK: Snapshot handed to the render thread (value types only)
    
    struct RenderLayer {
        enum Kind {
            case video(trackID: CMPersistentTrackID, preferredTransform: CGAffineTransform)
            case image(URL)
            case text(TextSpec)
            /// Not a picture: filters everything drawn before it (EditingView+Effects.swift).
            case effect(style: String, intensity: Float)
        }
        var kind: Kind
        var clipID: UUID
        var startTime: Float
        var width: CGFloat
        var height: CGFloat
        /// The picture is cut to the frame of a template's clip (FrameFill.swift).
        var fill = FrameFill()
        var baseProperties: VideoProperties
        var keyframes: AnimatedProperty
        /// Clip in / out animation slots (ids looked up in ClipAnimationLoader at render time) and the
        /// clip's timeline duration, which decides how the two windows fit inside the clip.
        var inAnimation = AnimationClip()
        var outAnimation = AnimationClip()
        /// A text clip's own In / Out / Loop (TextMotion.swift).
        var textAnimations = TextAnimations()
        var duration: Float = 0
        /// When set, the out animation plays over this stretch instead of ending with the clip. The outgoing
        /// side of a transition gets the transition's own window (CapCut's "combine out animation with the
        /// transition"), so a transition and an out animation play together instead of one after the other.
        struct OutWindow {
            var start: Float
            var duration: Float
        }
        var outWindow: OutWindow?
        /// iOS addition: clip mask (EditingView+Mask.swift), applied in the clip's own box.
        var masks: [ClipMask] = []
        var blendMode: ClipBlendMode = .normal
        /// The clip's chroma keys (EditingView+ChromaKey.swift): applied to its own picture first. Empty = none.
        var chromaKeys: [ChromaKey] = []
        /// Remove Background (EditingView+RemoveBackground.swift): the clip's picture is cut out of its background first.
        var removeBackground = false
        /// Remove Background's Edge controls and brush strokes (EditingView+RemoveBackground.swift).
        var cutoutEdge = CutoutEdge()
        var cutoutStrokes: CIImage?
        /// The clip's own effect (EditingView+ClipEffect.swift): filters this clip's picture alone. nil = none.
        var ownEffect: OwnEffect?
        /// The Motion panel (EditingView+Motion.swift): optical flow / motion blur of a video clip. nil = none.
        var motion: MotionLayerInfo?
        /// The look that comes and goes with the clip's speed curve (VelocityEffect.swift). nil = none.
        var velocity: VelocityEffect?
        var velocityMap: ClipTimeMap?
        /// The Adjust panel (ColorGrade.swift). nil = none.
        var colorGrade: ColorGrade?
    }
    
    /// A transition between two clips of one track (EditingView+TransitionPlan.swift): both sides are
    /// rendered as full-canvas pictures at the SAME timeline time and blended by `progress`.
    struct RenderTransition {
        var from: RenderLayer
        var to: RenderLayer
        /// Normalized style key (trimmed, lower case).
        var style: String
        var start: Float
        var duration: Float
    }
    
    /// One thing to draw in a stretch of the timeline: a plain layer, or a transition standing in for
    /// the two clips it joins.
    enum RenderEntry {
        case layer(RenderLayer)
        case transition(RenderTransition)
    }
    
    final class CompositorInstruction: NSObject, AVVideoCompositionInstructionProtocol {
        let timeRange: CMTimeRange
        let enablePostProcessing = false
        let containsTweening = true
        let requiredSourceTrackIDs: [NSValue]?
        let passthroughTrackID: CMPersistentTrackID = kCMPersistentTrackID_Invalid
        /// Draw order, bottom to top.
        let entries: [RenderEntry]
        let stretchToFull: Bool
        
        init(timeRange: CMTimeRange, entries: [RenderEntry], stretchToFull: Bool) {
            self.timeRange = timeRange
            self.entries = entries
            self.stretchToFull = stretchToFull
            var ids: [NSValue] = []
            var seen = Set<CMPersistentTrackID>()
            func collect(_ layer: RenderLayer) {
                if case .video(let id, _) = layer.kind, seen.insert(id).inserted {
                    ids.append(NSNumber(value: id))
                }
                if let next = layer.motion?.nextTrackID, next != kCMPersistentTrackID_Invalid, seen.insert(next).inserted {
                    ids.append(NSNumber(value: next))
                }
            }
            for entry in entries {
                switch entry {
                case .layer(let layer): collect(layer)
                case .transition(let transition): collect(transition.from); collect(transition.to)
                }
            }
            self.requiredSourceTrackIDs = ids
            super.init()
        }
    }
    
    // MARK: Compositor
    
    final class ClipCompositor: NSObject, AVVideoCompositing {
        
        // The decoder's own format (8-bit 4:2:0) is taken as it is: asking for BGRA made the decoder convert every frame of every
        // track first (a full-frame pass and 2.7x the memory traffic). Core Image reads the YUV buffer directly, with the buffer's own
        // colour tags. BGRA stays in the list for what is made as BGRA (the blank-video track, generated clips).
        var sourcePixelBufferAttributes: [String: Any]? = [
            kCVPixelBufferPixelFormatTypeKey as String: [kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
                                                         kCVPixelFormatType_420YpCbCr8BiPlanarFullRange,
                                                         kCVPixelFormatType_32BGRA],
            kCVPixelBufferIOSurfacePropertiesKey as String: [String: Any](),
            kCVPixelBufferMetalCompatibilityKey as String: true
        ]
        var requiredPixelBufferAttributesForRenderContext: [String: Any] = [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA
        ]
        
        private let renderQueue = DispatchQueue(label: "com.vanvatcorporation.doubleclips.compositor")
        private let ciContext = CIContext(options: [.cacheIntermediates: false])
        private let colorSpace = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
        /// Pictures, decoded ONCE into GPU memory (see `cachedImage`). Cost = bytes.
        private static let mediaCache: NSCache<NSString, CIImage> = {
            let cache = NSCache<NSString, CIImage>()
            cache.totalCostLimit = 512 * 1024 * 1024
            return cache
        }()
        /// Decodes the pictures into their GPU buffers (Metal).
        private static let stillContext = CIContext(options: [.cacheIntermediates: false])
        /// Longest side a picture is kept at: a 48 MP photo would otherwise take ~190 MB of GPU memory for a 4K canvas at most.
        private static let stillMaxSide: CGFloat = 4096
        /// Optical flow / motion blur (EditingView+Motion.swift); nil when this GPU can't build the kernels. Render queue only.
        private lazy var motionEngine: MotionFlowEngine? = MotionFlowEngine()
        
        func renderContextChanged(_ newRenderContext: AVVideoCompositionRenderContext) {}
        
        func cancelAllPendingVideoCompositionRequests() {
            // Requests are short (one frame); draining the queue guarantees none run afterwards.
            renderQueue.sync {}
        }
        
        func startRequest(_ request: AVAsynchronousVideoCompositionRequest) {
            renderQueue.async { [self] in
                autoreleasepool {
                    guard let instruction = request.videoCompositionInstruction as? CompositorInstruction,
                          let output = request.renderContext.newPixelBuffer() else {
                        request.finish(with: NSError(domain: "ClipCompositor", code: -1))
                        return
                    }
                    let canvas = request.renderContext.size
                    let canvasRect = CGRect(origin: .zero, size: canvas)
                    let time = Float(request.compositionTime.seconds)
                    
                    let frame = picture(of: instruction.entries, request: request, canvas: canvas, time: time,
                                        stretchToFull: instruction.stretchToFull)
                    ciContext.render(frame, to: output, bounds: canvasRect, colorSpace: colorSpace)
                    request.finish(withComposedVideoFrame: output)
                }
            }
        }
        
        /// Everything on the canvas at `time`, bottom to top. `request` hands over the decoded video frames; without one (the package
        /// editor's preview, PackagePreview.swift) only pictures, text and effects are drawn.
        func picture(of entries: [RenderEntry], request: AVAsynchronousVideoCompositionRequest?, canvas: CGSize, time: Float,
                     stretchToFull: Bool) -> CIImage {
            let canvasRect = CGRect(origin: .zero, size: canvas)
            var frame = CIImage(color: .black).cropped(to: canvasRect)
            // A blend mode needs something drawn below to mix with; until a picture is on the canvas the first one goes on as it is.
            var hasBackdrop = false
            func put(_ picture: CIImage, mode: ClipBlendMode) {
                frame = Self.compose(picture, over: frame, mode: mode, canvas: canvasRect, hasBackdrop: hasBackdrop)
                hasBackdrop = true
            }
            for entry in entries {
                switch entry {
                case .layer(let layer):
                    if case .effect(let style, let intensity) = layer.kind {
                        // Adjustment layer: process the picture built so far, tracks after it stay clean.
                        let elapsed = time - layer.startTime
                        let progress = layer.duration > 0 ? min(max(elapsed / layer.duration, 0), 1) : 0
                        // Strength keyframes (an effect clip's Strength diamond) replace the static strength.
                        let strength = layer.keyframes.isAnimated(.strength)
                            ? layer.keyframes.value(for: .strength, base: layer.baseProperties,
                                                    clipStartTime: layer.startTime, at: time)
                            : intensity
                        let effected = EffectRenderer.apply(style: style, intensity: CGFloat(strength), to: frame,
                                                            progress: CGFloat(progress), time: time,
                                                            elapsed: elapsed, canvas: canvasRect)
                        // A mask on an effect clip (canvas-sized box) limits where the effect shows.
                        let effectMasks = Self.effectMasks(layer, time: time)
                        if !effectMasks.isEmpty, let picture = Self.clipMaskImage(effectMasks, size: canvas) {
                            frame = Self.masked(effected, over: frame, mask: picture).cropped(to: canvasRect)
                        } else {
                            frame = effected
                        }
                    } else if let image = render(layer, request: request, canvas: canvas,
                                                 time: time, stretchToFull: stretchToFull) {
                        put(image, mode: layer.blendMode)
                    }
                case .transition(let transition):
                    // The outgoing clip's out animation runs through the transition's window.
                    var outgoing = transition.from
                    if transition.duration > 0 {
                        outgoing.outWindow = RenderLayer.OutWindow(start: transition.start, duration: transition.duration)
                    }
                    let progress = transition.duration > 0
                        ? CGFloat(min(max((time - transition.start) / transition.duration, 0), 1)) : 1
                    // The clip that is more on screen sets the blend mode of the transition's picture.
                    let transitionMode = progress < 0.5 ? outgoing.blendMode : transition.to.blendMode
                    
                    if let style = TransitionStyleLoader.get(transition.style), style.mask != nil {
                        // Data-driven style in mode "mask" / "crop": both clips for the whole window, seen through the mask.
                        let a = render(outgoing, request: request, canvas: canvas, time: time,
                                       stretchToFull: stretchToFull,
                                       extraAnim: style.from.channels.isEmpty ? nil : style.from.evaluate(Float(progress)))
                        let b = render(transition.to, request: request, canvas: canvas, time: time,
                                       stretchToFull: stretchToFull,
                                       extraAnim: style.to.channels.isEmpty ? nil : style.to.evaluate(Float(progress)))
                        if a != nil || b != nil {
                            let clear = CIImage(color: .clear).cropped(to: canvasRect)
                            let picture = EditingView.ClipCompositor.maskBlend(a ?? clear, b ?? clear, style: style, progress: CGFloat(progress), canvas: canvasRect)
                            put(picture, mode: transitionMode)
                        }
                    } else if let style = TransitionStyleLoader.get(transition.style), style.layers {
                        // Data-driven style in mode "layers" (slides, cross fades): BOTH clips are drawn for the whole
                        // window, B over A (or A over B, when the style says so), each with its side's channels merged into its own animation frame.
                        let a = render(outgoing, request: request, canvas: canvas, time: time,
                                       stretchToFull: stretchToFull,
                                       extraAnim: style.from.evaluate(Float(progress)))
                        let b = render(transition.to, request: request, canvas: canvas, time: time,
                                       stretchToFull: stretchToFull,
                                       extraAnim: style.to.evaluate(Float(progress)))
                        let picture: CIImage? = (a != nil && b != nil) ? (style.fromOnTop ? a!.composited(over: b!) : b!.composited(over: a!)) : (b ?? a)
                        if let picture { put(picture, mode: transitionMode) }
                    } else if let style = TransitionStyleLoader.get(transition.style) {
                        // Data-driven style (animations/transitions/*.json): ONE of the two clips is drawn,
                        // A before the style's cut and B after it, each with its side's channels merged into
                        // its own animation frame. No cross dissolve.
                        let showOutgoing = Double(progress) < style.cut
                        let extra = (showOutgoing ? style.from : style.to).evaluate(Float(progress))
                        let picture = showOutgoing
                            ? render(outgoing, request: request, canvas: canvas, time: time,
                                     stretchToFull: stretchToFull, extraAnim: extra)
                            : render(transition.to, request: request, canvas: canvas, time: time,
                                     stretchToFull: stretchToFull, extraAnim: extra)
                        if let picture { put(picture, mode: transitionMode) }
                    } else {
                        // Both clips as full-canvas pictures at this very time, then the blend
                        // (Android: two offscreen layers + TransitionBlendShader).
                        let from = render(outgoing, request: request, canvas: canvas,
                                          time: time, stretchToFull: stretchToFull)
                        let to = render(transition.to, request: request, canvas: canvas,
                                        time: time, stretchToFull: stretchToFull)
                        if let blended = Self.blend(from, to, style: transition.style,
                                                    progress: progress, canvas: canvasRect) {
                            put(blended, mode: transitionMode)
                        }
                    }
                }
            }
            return frame
        }
        
        // MARK: Per-layer rendering
        
        /// One clip's picture, with the clip's own effect (if any) applied to it alone. Every path that draws a clip goes
        /// through here, so plain layers, both sides of a transition and export all get it.
        private func render(_ layer: RenderLayer, request: AVAsynchronousVideoCompositionRequest?,
                            canvas: CGSize, time: Float, stretchToFull: Bool,
                            extraAnim: ClipAnimationFrame? = nil) -> CIImage? {
            guard let picture = renderPicture(layer, request: request, canvas: canvas, time: time,
                                              stretchToFull: stretchToFull, extraAnim: extraAnim) else { return nil }
            let live = LiveOverrides.shared.state(for: layer.clipID)
            guard layer.ownEffect != nil || live?.ownEffect != nil else { return picture }
            return Self.applyOwnEffect(to: picture, layer: layer, live: live,
                                       time: time, canvas: CGRect(origin: .zero, size: canvas))
        }
        
        private func renderPicture(_ layer: RenderLayer, request: AVAsynchronousVideoCompositionRequest?,
                                   canvas: CGSize, time: Float, stretchToFull: Bool,
                                   extraAnim: ClipAnimationFrame? = nil) -> CIImage? {
            // A gesture in progress overrides the snapshot without rebuilding the player item.
            let live = LiveOverrides.shared.state(for: layer.clipID)
            let props = (live?.keyframes ?? layer.keyframes).resolved(base: live?.properties ?? layer.baseProperties,
                                                                     clipStartTime: layer.startTime, at: time)
            // A mask gesture in progress overrides the snapshot's mask the same way.
            let masks = (live?.masks ?? layer.masks).map { $0.resolved(atLocal: time - layer.startTime) }
            // The chroma keys at this frame (a slider drag in flight overrides the snapshot, like the masks above).
            let chromaKeys = live?.chromaKeys ?? layer.chromaKeys
            let chroma = chromaKeys.isEmpty ? [] : ChromaKey.resolve(chromaKeys, keyframes: live?.keyframes ?? layer.keyframes,
                                                                    clipStartTime: layer.startTime, at: time)
            
            let look = ColorGrade.look(live?.colorGrade ?? layer.colorGrade, Double(time - layer.startTime))
            
            switch layer.kind {
            case .text(let spec):
                // Per-character / word / line animation, while an In / Out window is open.
                let motion = TextMotion.of(layer, at: time)
                if motion.map({ $0.unitMode != nil }) ?? spec.style.animatesPerUnit,
                   let units = renderTextUnits(layer, spec: spec, motion: motion, props: props, canvas: canvas, time: time) {
                    return units
                }
                guard let rendered = TextRenderer.render(spec) else { return nil }
                // The bitmap is the clip's own box; PosX/PosY move its top-left from the canvas-centred spot.
                var box = layer
                box.width = rendered.size.width
                box.height = rendered.size.height
                let origin = CGPoint(x: (canvas.width - rendered.size.width) / 2,
                                     y: (canvas.height - rendered.size.height) / 2)
                return place(rendered.image, layer: box, props: props, canvas: canvas, stretchToFull: false,
                             anim: Self.animationFrame(layer, at: time).merged(with: motion?.whole).merged(with: extraAnim),
                             origin: origin, masks: masks)
                
            case .video(let trackID, let preferredTransform):
                guard let buffer = request?.sourceFrame(byTrackID: trackID) else { return nil }
                // Optical flow / motion blur make the picture from this frame and the one after it.
                let motionPicture = layer.motion.flatMap {
                    motionImage(layer, motion: $0, props: props, current: buffer, request: request, time: time)
                }
                var upright = Self.upright(motionPicture ?? CIImage(cvPixelBuffer: buffer), preferredTransform)
                var hasAlpha = false
                if layer.removeBackground {
                    upright = SubjectCutout.cutFrame(upright, clipID: layer.clipID, localTime: time - layer.startTime,
                                                     edge: layer.cutoutEdge, strokes: layer.cutoutStrokes)
                    hasAlpha = true
                }
                return place(upright, layer: layer, props: props, canvas: canvas, stretchToFull: stretchToFull,
                             anim: Self.animationFrame(layer, at: time).merged(with: extraAnim), masks: masks,
                             chroma: chroma, look: look, sourceHasAlpha: hasAlpha)
                
            case .image(let url):
                // An animated picture (GIF / APNG / animated WebP) shows the frame for the clip's time, looping; others are stills.
                let animatedFrame = AnimatedStills.frame(url, at: Double(max(0, time - layer.startTime)), maxSide: Self.stillMaxSide)
                guard var source = animatedFrame ?? Self.cachedImage(url) else { return nil }
                if layer.removeBackground { source = SubjectCutout.cutStill(source, key: url.path, edge: layer.cutoutEdge, strokes: layer.cutoutStrokes) }
                return place(source, layer: layer, props: props, canvas: canvas, stretchToFull: stretchToFull,
                             anim: Self.animationFrame(layer, at: time).merged(with: extraAnim), masks: masks,
                             chroma: chroma, look: look, sourceHasAlpha: true)
                
            case .effect:
                return nil      // handled where the layers are composited
            }
        }
        
        // MARK: Motion (EditingView+Motion.swift)
        
        /// The clip's picture with optical flow and / or motion blur, or nil to draw the decoded frame as it is. The builder put the
        /// footage on a second track one frame later: `current` is frame N (a quarter frame early, see `lookAhead`), the second track gives N + 1.
        private func motionImage(_ layer: RenderLayer, motion: MotionLayerInfo, props: VideoProperties, current: CVPixelBuffer,
                                 request: AVAsynchronousVideoCompositionRequest?, time: Float) -> CIImage? {
            guard let engine = motionEngine, motion.sourceFPS > 0, motion.nextTrackID != kCMPersistentTrackID_Invalid,
                  let next = request?.sourceFrame(byTrackID: motion.nextTrackID) else { return nil }
            let elapsed = Double(time - layer.startTime)
            guard elapsed >= 0 else { return nil }          // a transition's pre-roll: no footage of its own
            let fps = motion.sourceFPS
            func sourceSeconds(_ e: Double) -> Double { motion.trim + motion.timeMap.sourceOffset(atLocal: e) }
            // The frame the first track hands over, and where (between it and the next) the picture falls. With optical flow the time is
            // snapped to the grid of its own frame rate first (ffmpeg's minterpolate=fps=N does the same).
            let delivered = Int(((sourceSeconds(elapsed) + motion.lookAhead) * fps + 1e-6).rounded(.down))
            let snapped = motion.flowFPS.map { MotionMath.snapToGrid(elapsed, fps: Double($0)) } ?? elapsed
            let alpha = min(max(sourceSeconds(snapped) * fps - Double(delivered), 0), 1)
            
            var blur: MotionFlowEngine.Blur?
            if motion.blurOn {
                let length = min(max(props.valueMotionBlur / 100, 0), 1)
                if length > 0 {        // Blur 0: nothing to smear
                    blur = MotionFlowEngine.Blur(length: length, blend: min(max(props.valueMotionBlend / 100, 0), 1),
                                                 direction: motion.direction, passes: motion.passes)
                }
            }
            if motion.flowFPS == nil && blur == nil { return nil }
            switch engine.render(clipID: layer.clipID, pairIndex: delivered, a: current, b: next, alpha: alpha,
                                 interpolate: motion.flowFPS != nil, blendOnly: motion.blendOnly, glitch: motion.glitch, blur: blur) {
            case .first: return nil
            case .second: return CIImage(cvPixelBuffer: next)
            case .picture(let image): return image
            }
        }
        
        // MARK: Per-unit text (EditingView+TextUnits.swift)
        //
        // Android's OpenGLEdit.buildTextUnitCommands: the clip's In / Out animation is evaluated per unit,
        // each unit starting a little after the previous one (stagger), and applied about the unit's OWN
        // centre on top of the clip's (keyframed) position / scale / rotation / pivot, which move the
        // whole block. Returns nil when the whole-block path should draw: no In / Out window is open
        // (every unit would be neutral anyway) or the text can't be split.
        // The clip's own text animation (`motion`) comes first: split its way, while the clip's In / Out animation, if one plays too,
        // moves the whole block.
        
        private func renderTextUnits(_ layer: RenderLayer, spec blockSpec: TextSpec, motion: TextMotion?, props: VideoProperties,
                                     canvas: CGSize, time t: Float) -> CIImage? {
            let inDef = ClipAnimationLoader.get(layer.inAnimation.type, direction: .in)
            let outDef = ClipAnimation.outBeside(inDef, ClipAnimationLoader.get(layer.outAnimation.type, direction: .out))
            if motion == nil && inDef == nil && outDef == nil { return nil }
            var spec = blockSpec
            if let motion, let mode = motion.unitMode { spec.style.unitMode = mode; spec.style.order = motion.order }
            let inRaw = ClipAnimation.inSeconds(inDef, slot: layer.inAnimation.duration, clip: layer.duration)
            let outRaw: Float = outDef != nil ? layer.outAnimation.duration : 0
            let inDur: Float = inDef != nil ? ClipAnimation.fitDuration(inRaw, other: outRaw, clip: layer.duration) : 0
            let outDur: Float = outDef != nil ? ClipAnimation.fitDuration(outRaw, other: inRaw, clip: layer.duration) : 0
            let clipEnd = layer.startTime + layer.duration
            let local = t - layer.startTime
            let inOpen = inDef != nil && inDur > 0 && local >= 0 && local < inDur
            let outOpen = outDef != nil && outDur > 0 && t >= clipEnd - outDur
            guard motion != nil || inOpen || outOpen else { return nil }
            guard let set = TextUnitRenderer.render(spec), !set.units.isEmpty else { return nil }
            
            let n = set.units.count
            let stagger = min(max(spec.style.stagger, 0), 0.95)
            let ranks = TextUnitRenderer.ranks(count: n, order: spec.style.order, seedText: spec.text)
            
            // The block's transform: the same quantities place() reads, without the clip-level animation (it is on the units, or, under a
            // text animation, on the block).
            let block = motion != nil ? Self.animationFrame(layer, at: t) : ClipAnimationFrame.neutral
            let tw = set.blockSize.width, th = set.blockSize.height
            let scaleX = CGFloat(props.valueScaleX * block.scale), scaleY = CGFloat(props.valueScaleY * block.scale)
            let pivotX = CGFloat(props.valuePivotX), pivotY = CGFloat(props.valuePivotY)
            let originX = (canvas.width - tw) / 2, originY = (canvas.height - th) / 2
            let pivotCanvasX = CGFloat(props.valuePosX) + CGFloat(block.offsetX) * canvas.width + originX + pivotX * tw
            let pivotCanvasY = CGFloat(props.valuePosY) + CGFloat(block.offsetY) * canvas.height + originY + pivotY * th
            let blockRot = CGFloat(props.value(.rotInRadians)) + CGFloat(block.rotationDegrees) * .pi / 180
            let cosB = cos(blockRot), sinB = sin(blockRot)
            
            // The perspective is the whole block's: a unit is placed as without it, then goes through it.
            let corners = props.perspective
            let blockBox = [CGPoint(x: 0, y: 0), CGPoint(x: 1, y: 0), CGPoint(x: 1, y: 1), CGPoint(x: 0, y: 1)].map { p -> CGPoint in
                let x = (p.x - pivotX) * tw * scaleX, y = (p.y - pivotY) * th * scaleY
                return CGPoint(x: pivotCanvasX + x * cosB - y * sinB, y: pivotCanvasY + x * sinB + y * cosB)
            }
            
            // The background box stays still under the units.
            var result: CIImage?
            if let box = set.box {
                var boxLayer = layer
                boxLayer.width = tw
                boxLayer.height = th
                result = place(box, layer: boxLayer, props: props, canvas: canvas, stretchToFull: false,
                               anim: block, origin: CGPoint(x: originX, y: originY))
            }
            
            for (i, unit) in set.units.enumerated() {
                let frac: Float = n > 1 ? Float(ranks[i]) / Float(n - 1) : 0
                var anim = ClipAnimationFrame.neutral
                if let motion {
                    anim = motion.unit(frac)
                } else if inOpen, let inDef {
                    let delay = stagger * inDur * frac
                    let length = max(inDur * (1 - stagger), 0.001)
                    let e = local - delay
                    if e < 0 { anim = inDef.evaluate(0) }                  // not started: held at the first frame
                    else if e < length { anim = inDef.evaluate(e / length) }
                    // else finished: neutral
                } else if let outDef {
                    let delay = stagger * outDur * frac
                    let length = max(outDur * (1 - stagger), 0.001)
                    let e = t - (clipEnd - outDur) - delay
                    if e >= length { anim = outDef.evaluate(1) }           // finished: held at the last frame
                    else if e >= 0 { anim = outDef.evaluate(e / length) }
                    // else not started: neutral
                }
                
                if motion == nil { anim = anim.scaledDeviation(Self.animStrength(layer, in: inOpen, at: t)) }
                // Its ghosts first (the same letter, a little earlier and fainter), then the letter itself on top.
                let own = anim
                for k in stride(from: motion?.echoes ?? 0, through: 0, by: -1) {
                    if k > 0, let motion {
                        anim = motion.echo(frac, k)
                        if anim.isNeutral && own.isNeutral { continue }
                    } else { anim = own }
                    let look = block.merged(with: anim)     // colours and light of both; the moves are applied apart
                    
                    // Unit centre on the canvas (y down): block-relative, scaled and turned about the pivot.
                    let dx = (unit.rect.midX - pivotX * tw) * scaleX
                    let dy = (unit.rect.midY - pivotY * th) * scaleY
                    let cx = pivotCanvasX + dx * cosB - dy * sinB + CGFloat(anim.offsetX) * canvas.width
                    let cy = pivotCanvasY + dx * sinB + dy * cosB + CGFloat(anim.offsetY) * canvas.height
                    let rotation = blockRot + CGFloat(anim.rotationDegrees) * .pi / 180
                    // A letter has no shape pass; a 3D turn or a stretch narrows it instead (Android / desktop do the same).
                    let narrowX = cos(CGFloat(anim.value(.turnY)) * .pi / 180) * CGFloat(anim.value(.stretchX))
                    let narrowY = cos(CGFloat(anim.value(.turnX)) * .pi / 180) * CGFloat(anim.value(.stretchY))
                    let sx = scaleX * CGFloat(anim.scale) * narrowX, sy = scaleY * CGFloat(anim.scale) * narrowY
                    guard abs(sx) > 0.001, abs(sy) > 0.001 else { continue }
                    
                    var image = Self.colorAdjusted(unit.image, props, anim: look)
                    if anim.hasWarp { image = Self.warped(image, anim: anim) }
                    // Blur isn't applied per unit (Android doesn't either).
                    let w = unit.rect.width, h = unit.rect.height
                    let transform = CGAffineTransform(translationX: -w / 2, y: -h / 2)
                        .concatenating(CGAffineTransform(scaleX: sx, y: sy))
                        .concatenating(CGAffineTransform(rotationAngle: -rotation))      // y-up: clockwise is negative
                        .concatenating(CGAffineTransform(translationX: cx, y: canvas.height - cy))
                    if k > 0, let motion { image = Self.faded(image, motion.echoOpacity(k)) }
                    guard let placed = Perspective.draw(image, transform, box: blockBox, corners: corners, canvasHeight: canvas.height) else { continue }
                    result = result.map { placed.composited(over: $0) } ?? placed
                }
            }
            return result
        }
        
        /// The picture with only `amount` of its opacity left.
        private static func faded(_ image: CIImage, _ amount: Float) -> CIImage {
            image.applyingFilter("CIColorMatrix", parameters: ["inputAVector": CIVector(x: 0, y: 0, z: 0, w: CGFloat(amount))])
        }
        
        /// Color adjustments (same order as FFmpegEdit: hue/sat/brightness → temperature → opacity),
        /// then the pivot-based scale/rotate/translate from OpenGLEdit.buildClipMvp.
        private func place(_ source: CIImage, layer: RenderLayer, props: VideoProperties,
                           canvas: CGSize, stretchToFull: Bool, anim: ClipAnimationFrame,
                           origin: CGPoint = .zero, masks: [EditingView.ClipMask] = [],
                           chroma: [EditingView.ChromaKey.Resolved] = [], look: ColorGrade.Look? = nil, sourceHasAlpha: Bool = false) -> CIImage? {
            let srcW = source.extent.width, srcH = source.extent.height
            guard srcW > 0, srcH > 0 else { return nil }
            
            let baseW = stretchToFull ? canvas.width : (layer.width > 0 ? layer.width : srcW)
            let baseH = stretchToFull ? canvas.height : (layer.height > 0 ? layer.height : srcH)
            // The animation's scale multiplies the clip's own (about its pivot).
            let scaledW = baseW * CGFloat(props.valueScaleX * anim.scale)
            let scaledH = baseH * CGFloat(props.valueScaleY * anim.scale)
            guard scaledW > 0, scaledH > 0 else { return nil }
            
            // Chroma keys act on the clip's own picture, before its colour grade, masks and transform (EditingView+ChromaKey.swift).
            let fill = stretchToFull ? FrameFill() : layer.fill
            var framed = props.hasCrop || fill != FrameFill() ? Self.internallyCropped(source, props, fill) : source
            // Mirror (flipH / flipV): the clip's own picture, about the middle of its extent.
            if props.flipH || props.flipV {
                let e = framed.extent
                if e.width > 0, e.height > 0, !e.isInfinite {
                    let sx: CGFloat = props.flipH ? -1 : 1, sy: CGFloat = props.flipV ? -1 : 1
                    framed = framed.transformed(by: CGAffineTransform(translationX: -e.midX, y: -e.midY)
                        .concatenating(CGAffineTransform(scaleX: sx, y: sy))
                        .concatenating(CGAffineTransform(translationX: e.midX, y: e.midY)))
                }
            }
            let cut = chroma.isEmpty ? framed : Self.applyChromaKeys(chroma, to: framed, hasAlpha: sourceHasAlpha)
            // The colour grading (GradeFx.swift) comes next, before the clip's own hue / saturation / brightness.
            let keyed = GradeFx.apply(look, to: cut, aspect: abs(scaledW / scaledH), zoom: props.hasCrop ? CGFloat(max(1, min(props.valueCropZoom, 20))) : 1)
            var colored = Self.colorAdjusted(keyed, props, anim: anim)
            // Top-centre squish (warp.* channels) happens on the clip's own box, before scale/rotate.
            if anim.hasWarp { colored = Self.warped(colored, anim: anim) }
            
            // Offsets are fractions of the canvas size added to PosX/PosY.
            let posX = CGFloat(props.valuePosX) + CGFloat(anim.offsetX) * canvas.width + origin.x
            let posY = CGFloat(props.valuePosY) + CGFloat(anim.offsetY) * canvas.height + origin.y
            let pivotX = CGFloat(props.valuePivotX), pivotY = CGFloat(props.valuePivotY)
            // Pivot inside the scaled clip, in Core Image's y-up space.
            let pivotLocal = CGPoint(x: pivotX * scaledW, y: scaledH - pivotY * scaledH)
            // Pivot on the canvas: located on the UNSCALED clip, so it stays put (Android's rule).
            let pivotCanvasDown = CGPoint(x: posX + pivotX * baseW,
                                          y: posY + pivotY * baseH)
            let pivotCanvas = CGPoint(x: pivotCanvasDown.x, y: canvas.height - pivotCanvasDown.y)
            // The animation's rotation (degrees) is added to the clip's own.
            let theta = CGFloat(props.value(.rotInRadians)) + CGFloat(anim.rotationDegrees) * .pi / 180
            
            // scale → move pivot to origin → rotate → move pivot to its canvas position.
            // Android's positive angle is clockwise on a y-down canvas = -theta in y-up space.
            // The clip mask works in the scaled, still unrotated box (EditingView+Mask.swift), so it turns and moves
            // with the clip and keeps its proportions however the clip is stretched.
            var scaledPicture = colored.transformed(by: CGAffineTransform(scaleX: scaledW / srcW, y: scaledH / srcH))
            if !masks.isEmpty {
                scaledPicture = Self.applyClipMask(masks, to: scaledPicture, size: CGSize(width: scaledW, height: scaledH))
            }
            let transform = CGAffineTransform(translationX: -pivotLocal.x, y: -pivotLocal.y)
                .concatenating(CGAffineTransform(rotationAngle: -theta))
                .concatenating(CGAffineTransform(translationX: pivotCanvas.x, y: pivotCanvas.y))
            // Perspective (Perspective.swift): the box as it is placed, its corners pulled.
            let corners = props.perspective
            var placed: CIImage
            if Perspective.isFlat(corners) {
                placed = scaledPicture.transformed(by: transform)
            } else {
                let c = cos(theta), s = sin(theta)
                let box = [CGPoint(x: 0, y: 0), CGPoint(x: 1, y: 0), CGPoint(x: 1, y: 1), CGPoint(x: 0, y: 1)].map { p -> CGPoint in
                    let x = (p.x - pivotX) * scaledW, y = (p.y - pivotY) * scaledH
                    return CGPoint(x: pivotCanvasDown.x + x * c - y * s, y: pivotCanvasDown.y + x * s + y * c)
                }
                guard let bent = Perspective.draw(scaledPicture, transform, box: box, corners: corners, canvasHeight: canvas.height) else { return nil }
                placed = bent
            }
            
            // Blur sigma is a fraction of the canvas WIDTH, applied to the drawn layer in canvas
            // pixels (Android blurs the layer after drawing it). Transparent surroundings fade in
            // exactly as they do there; the final render crops to the canvas.
            // Edge fill, edge slide, squeeze, motion blur, blur (EditingView+TransitionLook.swift).
            placed = Self.streakStack(placed, anim: anim, canvas: CGRect(origin: .zero, size: canvas))
            return placed
        }
        
        // MARK: Helpers
        
        /// Clip properties plus the animation's channels: hue / brightness / temperature add,
        /// saturation / opacity multiply, contrast stands alone (the clip has none). Brightness is in
        /// Android's -10..10 units for both the clip and the animation; the shader scales the sum by 0.1.
        /// What the clip's crop shows of its own picture, back at the full extent (the clip's frame is unchanged). Beside a box of another
        /// shape than the frame there is nothing.
        static func internallyCropped(_ image: CIImage, _ p: VideoProperties, _ fill: FrameFill = FrameFill()) -> CIImage {
            let e = image.extent
            guard e.width > 0, e.height > 0, !e.isInfinite else { return image }
            let w = Double(e.width), h = Double(e.height), shown = p.cropBox(pw: w, ph: h, fill: fill).window, m = shown.inverse
            // The box works y down from the top left corner, Core Image y up: there and back around the map picture -> frame.
            let toDown = CGAffineTransform(a: 1, b: 0, c: 0, d: -1, tx: -e.minX, ty: e.maxY)
            let map = CGAffineTransform(a: m.a, b: m.c * h / w, c: m.b * w / h, d: m.d, tx: m.e * w, ty: m.g * h)
            let toUp = CGAffineTransform(a: 1, b: 0, c: 0, d: -1, tx: e.minX, ty: e.maxY)
            let cut = image.clampedToExtent().transformed(by: toDown.concatenating(map).concatenating(toUp))
            guard shown.fitX < 1 || shown.fitY < 1 else { return cut.cropped(to: e) }
            let part = e.insetBy(dx: e.width * (1 - shown.fitX) / 2, dy: e.height * (1 - shown.fitY) / 2)
            return cut.cropped(to: part).composited(over: CIImage(color: .clear).cropped(to: e))
        }
        
        static func colorAdjusted(_ image: CIImage, _ p: VideoProperties, anim: ClipAnimationFrame) -> CIImage {
            let saturation = p.valueSaturation * anim.saturation
            let brightness = (p.valueBrightness + anim.brightness) * 0.1
            let contrast = anim.contrast
            let hue = p.valueHue + anim.hueDegrees
            let temperature = p.valueTemperature + anim.temperatureKelvin
            let opacity = p.valueOpacity * anim.opacity
            
            var out = image
            if saturation != 1 || brightness != 0 || contrast != 1 {
                out = out.applyingFilter("CIColorControls", parameters: [
                    kCIInputSaturationKey: saturation,
                    kCIInputBrightnessKey: brightness,
                    kCIInputContrastKey: contrast
                ])
            }
            if hue != 0 {
                out = out.applyingFilter("CIHueAdjust", parameters: [kCIInputAngleKey: hue * .pi / 180])
            }
            if abs(temperature - 6500) > 1 {
                out = out.applyingFilter("CITemperatureAndTint", parameters: [
                    "inputNeutral": CIVector(x: CGFloat(temperature), y: 0),
                    "inputTargetNeutral": CIVector(x: 6500, y: 0)
                ])
            }
            let exposure = CGFloat(anim.exposure)
            let tint = CGFloat(anim.redTint)
            let white = CGFloat(anim.whiteMix)
            if abs(exposure - 1) > 0.001 || tint > 0.001 || white > 0.001 {
                // Brightness multiplier on the colours (alpha untouched); a red tint also lifts red and cuts green / blue;
                // a white mix lerps the colours toward white (the alpha column keeps transparent areas transparent).
                let keep = 1 - white
                let red = exposure * (1 + 0.15 * tint) * keep
                let other = exposure * (1 - 0.6 * tint) * keep
                out = out.applyingFilter("CIColorMatrix", parameters: [
                    "inputRVector": CIVector(x: red, y: 0, z: 0, w: white),
                    "inputGVector": CIVector(x: 0, y: other, z: 0, w: white),
                    "inputBVector": CIVector(x: 0, y: 0, z: other, w: white)
                ])
            }
            if opacity < 1 {
                out = out.applyingFilter("CIColorMatrix", parameters: [
                    "inputAVector": CIVector(x: 0, y: 0, z: 0, w: CGFloat(max(0, opacity)))
                ])
            }
            return out
        }
        
        // MARK: Clip animations
        
        /// The clip's animation channel values at this output time (`.neutral` when none is active).
        /// The in window starts at the clip's first frame, the out window ends at its last; if the two
        /// don't fit in the clip together both shrink proportionally, so they never overlap and at most
        /// one is active at any time. The out animation is held at its end state past the clip's nominal
        /// end (the outgoing clip of a transition keeps drawing there). Same rules as Android's
        /// OpenGLEdit.animationFrame.
        /// How hard the clip's In / Out animation plays at `t`: its keyframes when it has some, else the animation's own strength.
        static func animStrength(_ layer: RenderLayer, in isIn: Bool, at t: Float) -> Float {
            let type: VideoProperties.ValueType = isIn ? .animInStrength : .animOutStrength
            let plain = isIn ? layer.inAnimation.strength : layer.outAnimation.strength
            let v = layer.keyframes.isAnimated(type)
                ? layer.keyframes.value(for: type, base: layer.baseProperties, clipStartTime: layer.startTime, at: t)
                : plain
            return v.isFinite ? min(max(v, 0), 2) : 1
        }
        
        static func animationFrame(_ layer: RenderLayer, at t: Float) -> ClipAnimationFrame {
            let own = inOutFrame(layer, at: t)
            guard let velocity = layer.velocity, let map = layer.velocityMap else { return own }
            return own.merged(with: velocity.frame(speed: { map.speed(atLocal: $0) }, at: Double(min(max(t - layer.startTime, 0), layer.duration))))
        }
        
        /// The clip's In / Out animation alone.
        private static func inOutFrame(_ layer: RenderLayer, at t: Float) -> ClipAnimationFrame {
            let inDef = ClipAnimationLoader.get(layer.inAnimation.type, direction: .in)
            let outDef = ClipAnimation.outBeside(inDef, ClipAnimationLoader.get(layer.outAnimation.type, direction: .out))
            if inDef == nil && outDef == nil { return .neutral }
            
            let inRaw = ClipAnimation.inSeconds(inDef, slot: layer.inAnimation.duration, clip: layer.duration)
            let outRaw: Float = outDef != nil ? layer.outAnimation.duration : 0
            if let inDef {
                let inDur = ClipAnimation.fitDuration(inRaw, other: outRaw, clip: layer.duration)
                var p = ClipAnimation.progress(elapsed: t - layer.startTime, duration: inDur)
                if inDef.spansClip, t >= layer.startTime + layer.duration { p = 1 }     // held through a transition, like an Out
                if p >= 0 { return inDef.evaluate(p).scaledDeviation(Self.animStrength(layer, in: true, at: t)) }
            }
            if let outDef {
                let outDur: Float
                let clipEnd: Float
                if let window = layer.outWindow {          // combined with a transition
                    outDur = window.duration
                    clipEnd = window.start + window.duration
                } else {
                    outDur = ClipAnimation.fitDuration(outRaw, other: inRaw, clip: layer.duration)
                    clipEnd = layer.startTime + layer.duration
                }
                let p = ClipAnimation.progressOut(clipEnd: clipEnd, t: t, duration: outDur)
                if p >= 0 { return outDef.evaluate(p).scaledDeviation(Self.animStrength(layer, in: false, at: t)) }
            }
            return .neutral
        }
        
        // MARK: Warp (top-centre squish)
        //
        // Android does this per pixel in the fragment shader as an inverse mapping with edge clamping:
        // the TOP edge is topWidth wide, the BOTTOM edge bottomWidth wide (relative to normal, about the
        // vertical centre line), the height is scaled by `height` keeping the top edge fixed, and source
        // positions outside the clip clamp to its edge, so the area the shrunken picture no longer
        // covers is filled with edge pixels instead of showing a gap. This is the same mapping as a
        // Core Image warp kernel. Should the (deprecated) kernel language be unavailable on a future
        // iOS, it falls back to a perspective trapezoid: same silhouette, no edge fill.
        
        private static let warpKernel: CIWarpKernel? = {
            let source = """
            kernel vec2 clipWarp(vec4 box, vec3 w)
            {
                vec2 d = destCoord();
                float qx = ((d.x - box.x) / box.z) * 2.0 - 1.0;
                float qy = 1.0 - 2.0 * ((d.y - box.y) / box.w);
                float srcQy = clamp((qy + 1.0) / w.z - 1.0, -1.0, 1.0);
                float edgeW = mix(w.x, w.y, (qy + 1.0) * 0.5);
                float srcQx = clamp(qx / edgeW, -1.0, 1.0);
                float sx = box.x + (srcQx * 0.5 + 0.5) * box.z;
                float sy = box.y + (1.0 - (srcQy + 1.0) * 0.5) * box.w;
                return vec2(clamp(sx, box.x + 0.5, box.x + box.z - 0.5),
                            clamp(sy, box.y + 0.5, box.y + box.w - 0.5));
            }
            """
            return CIWarpKernel(source: source)
        }()
        
        static func warped(_ image: CIImage, anim: ClipAnimationFrame) -> CIImage {
            let box = image.extent
            guard box.width > 1, box.height > 1, box.width.isFinite, box.height.isFinite else { return image }
            let topW = CGFloat(max(anim.warpTopWidth, 0.1))
            let bottomW = CGFloat(max(anim.warpBottomWidth, 0.1))
            let height = CGFloat(max(anim.warpHeight, 0.1))
            
            if let kernel = warpKernel,
               // The kernel answers with edge pixels for every position, so only its extent keeps it inside the box, and Core Image
               // drops that limit once the clip is scaled and laid over another picture (the edges then ran across the whole
               // canvas). A crop to that same extent is dropped too, so it is drawn a little larger and cropped back.
               let result = kernel.apply(extent: box.insetBy(dx: -2, dy: -2),
                                         roiCallback: { _, _ in box },
                                         image: image,
                                         arguments: [CIVector(x: box.minX, y: box.minY, z: box.width, w: box.height),
                                                     CIVector(x: topW, y: bottomW, z: height)]) {
                return result.cropped(to: box)
            }
            
            // Fallback: trapezoid (y-up coordinates; the top edge stays where it is).
            let cx = box.midX
            let topY = box.maxY
            let bottomY = box.maxY - box.height * height
            return image.applyingFilter("CIPerspectiveTransform", parameters: [
                "inputTopLeft": CIVector(x: cx - box.width * topW / 2, y: topY),
                "inputTopRight": CIVector(x: cx + box.width * topW / 2, y: topY),
                "inputBottomLeft": CIVector(x: cx - box.width * bottomW / 2, y: bottomY),
                "inputBottomRight": CIVector(x: cx + box.width * bottomW / 2, y: bottomY)
            ])
        }
        
        /// Apply a track's preferredTransform (defined in y-down video space) to a y-up CIImage,
        /// and normalise the result to origin (0,0). Without this, portrait iPhone clips are sideways.
        private static func upright(_ image: CIImage, _ t: CGAffineTransform) -> CIImage {
            let normalized: (CIImage) -> CIImage = {
                $0.transformed(by: CGAffineTransform(translationX: -$0.extent.minX, y: -$0.extent.minY))
            }
            if t.isIdentity { return normalized(image) }
            let h = image.extent.height
            var img = image.transformed(by: CGAffineTransform(a: 1, b: 0, c: 0, d: -1, tx: 0, ty: h)) // → y-down
            img = img.transformed(by: t)
            let e = img.extent
            img = img.transformed(by: CGAffineTransform(a: 1, b: 0, c: 0, d: -1, tx: 0, ty: e.minY + e.maxY)) // → y-up
            return normalized(img)
        }
        
        /// A picture as an image backed by an IOSurface buffer. `CIImage(contentsOf:)` alone is lazy: with `.cacheIntermediates`
        /// off, Core Image could decode the file and upload it again for every frame. Rendered once here, every frame after reads
        /// the same GPU buffer (the zero-copy path decoded video frames already take).
        private static func cachedImage(_ url: URL) -> CIImage? {
            let key = url.path as NSString
            if let hit = mediaCache.object(forKey: key) { return hit }
            guard let loaded = CIImage(contentsOf: url, options: [.applyOrientationProperty: true]) else { return nil }
            var picture = loaded.transformed(by: CGAffineTransform(translationX: -loaded.extent.minX, y: -loaded.extent.minY))
            let side = max(picture.extent.width, picture.extent.height)
            if side > stillMaxSide {
                let k = stillMaxSide / side
                picture = picture.transformed(by: CGAffineTransform(scaleX: k, y: k))
                picture = picture.transformed(by: CGAffineTransform(translationX: -picture.extent.minX, y: -picture.extent.minY))
            }
            let resident = gpuResident(picture, colorSpace: loaded.colorSpace) ?? picture      // the lazy image if the buffer can't be made
            let bytes = Int(resident.extent.width * resident.extent.height * 4)
            mediaCache.setObject(resident, forKey: key, cost: bytes)
            return resident
        }
        
        /// `image` drawn into an IOSurface-backed BGRA buffer (in its own colour space, so a Display P3 photo keeps its colours).
        private static func gpuResident(_ image: CIImage, colorSpace: CGColorSpace?) -> CIImage? {
            let w = Int(image.extent.width.rounded(.up)), h = Int(image.extent.height.rounded(.up))
            guard w > 0, h > 0 else { return nil }
            let space = (colorSpace?.model == .rgb ? colorSpace : nil) ?? CGColorSpace(name: CGColorSpace.sRGB)!
            let attributes: [String: Any] = [kCVPixelBufferIOSurfacePropertiesKey as String: [String: Any](),
                                             kCVPixelBufferMetalCompatibilityKey as String: true]
            var buffer: CVPixelBuffer?
            guard CVPixelBufferCreate(kCFAllocatorDefault, w, h, kCVPixelFormatType_32BGRA, attributes as CFDictionary, &buffer) == kCVReturnSuccess,
                  let buffer else { return nil }
            let destination = CIRenderDestination(pixelBuffer: buffer)
            destination.colorSpace = space
            destination.alphaMode = .premultiplied
            do {
                try stillContext.startTask(toClear: destination).waitUntilCompleted()
                try stillContext.startTask(toRender: image, to: destination).waitUntilCompleted()
            } catch {
                return nil
            }
            // BGRA buffers hold premultiplied alpha for Core Image, so a transparent PNG stays transparent.
            return CIImage(cvPixelBuffer: buffer, options: [.colorSpace: space])
        }
    }
}

// MARK: - Project settings (project.settings)

extension EditingView.VideoSettings {
    /// Android's default when a project has no settings file (EditingActivity.onCreate).
    static var androidDefault: EditingView.VideoSettings {
        EditingView.VideoSettings(videoWidth: 1366, videoHeight: 768, frameRate: 30, crf: 30,
                                  clipCap: 30, preset: "MEDIUM", tune: "ZEROLATENCY", isStretchToFull: false)
    }
    
    static func load(projectPath: String) -> EditingView.VideoSettings {
        let path = IOHelper.combinePath(projectPath, Constants.DEFAULT_VIDEO_SETTINGS_FILENAME)
        let json = IOHelper.readFromFile(path)
        guard !json.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              let data = json.data(using: .utf8),
              let decoded = try? JSONDecoder().decode(EditingView.VideoSettings.self, from: data),
              decoded.videoWidth > 0, decoded.videoHeight > 0, decoded.frameRate > 0 else {
            return androidDefault
        }
        return decoded
    }
}
