import Foundation
import AVFoundation
import CoreMedia

// MARK: - Composition builder (shared by the preview player and the exporter)
//
// The timeline -> AVMutableComposition + custom video composition step used to live inside
// `EditingPlayer.rebuildComposition`. Export has to render EXACTLY what the preview shows, so the
// logic now lives here and both callers use it: the preview wraps the result in an AVPlayerItem,
// the exporter feeds it to AVAssetReader/AVAssetWriter. Same compositor, same math, same frames.
//
// Transitions (EditingView+TransitionPlan.swift): while two clips of a track blend, both must be
// decodable at the same moment, so each clip goes on a "lane" (a composition video track) that has
// no other media at that time: normally one lane per timeline track, a second one only around a
// transition. B also gets its pre-roll and A its post-roll footage inserted next to its own range
// (the real footage when the file has it, otherwise a held first / last frame).

extension EditingView {

    struct BuiltComposition {
        let composition: AVMutableComposition
        /// nil when the timeline has no video / image / text layer (nothing to composite).
        let videoComposition: AVMutableVideoComposition?
        let settings: VideoSettings
        let scrubSources: [ScrubSource]
        /// Number of visual layers (video, image, text clips) that were composited.
        let layerCount: Int
        /// Clip volumes, static and keyframed (EditingView+AudioVolume.swift); nil = no clip changes its loudness.
        let audioMix: AVAudioMix?
    }

    enum CompositionBuilder {

        static func build(timeline: EditingView.Timeline, projectDir: URL, forPreview: Bool = false) -> BuiltComposition {
            // Bundled animations + installed packs must be in the registry before any frame is rendered
            // (idempotent, cheap after the first call).
            ClipAnimationStore.loadAll()
            let projectSettings = VideoSettings.load(projectPath: projectDir.path)
            
            let composition = AVMutableComposition()
            let scale: CMTimeScale = 600
            func cm(_ seconds: Float) -> CMTime { CMTime(seconds: Double(seconds), preferredTimescale: scale) }
            
            /// Draw order: track order, later tracks on top (FFmpegEdit's overlay chain order).
            /// `range` is where the clip's picture is shown: its own range, or wider around a transition.
            var layers: [(layer: RenderLayer, range: CMTimeRange, order: Int)] = []
            var transitionSpecs: [(from: UUID, to: UUID, style: String, start: Float, end: Float)] = []
            var layerByClip: [UUID: RenderLayer] = [:]
            var drawOrder = 0
            var contentEnd: Float = 0
            /// End of the last picture / text clip: these bring no media, so the filler below has to reach it.
            var stillEnd = CMTime.zero
            var scrubSources: [ScrubSource] = []
            var audioVolumes: [AudioVolumeEntry] = []
            
            let duckZones = AudioDuck.zones(in: timeline)
            for trackModel in timeline.tracks.sorted(by: { $0.timelineIndex < $1.timelineIndex }) {
                /// Video lanes of this track (see the header). Reused whenever they are free.
                var lanes: [AVMutableCompositionTrack] = []
                var compositionAudioTrack: AVMutableCompositionTrack?
                
                func lane(freeFrom time: CMTime) -> AVMutableCompositionTrack? {
                    if let free = lanes.first(where: { CMTimeCompare($0.timeRange.end, time) <= 0 }) { return free }
                    guard let created = composition.addMutableTrack(withMediaType: .video,
                                                                     preferredTrackID: kCMPersistentTrackID_Invalid) else { return nil }
                    lanes.append(created)
                    return created
                }
                
                // Sequential inserts require ascending order within a lane.
                let sortedClips = trackModel.clips.sorted(by: { $0.startTime < $1.startTime })
                let plan = TransitionPlan.make(clips: sortedClips)
                transitionSpecs += plan.windows.map { ($0.aID, $0.bID, $0.style, $0.start, $0.end) }
                
                for clip in sortedClips {
                    guard clip.duration > 0 else { continue }
                    let start = cm(clip.startTime)
                    let duration = cm(clip.duration)
                    let window = CMTimeRange(start: start, duration: duration)
                    let clipURL = clip.mediaURL(projectPath: projectDir.path)
                    
                    // Where the picture is shown: wider than the clip while it takes part in a blend.
                    let shownStart = cm(max(0, plan.visibleStart[clip.id] ?? clip.startTime))
                    let shownEnd = cm(plan.visibleEnd[clip.id] ?? (clip.startTime + clip.duration))
                    let shown = CMTimeRange(start: shownStart, end: CMTimeMaximum(shownEnd, shownStart))
                    let preRoll = Double(plan.preRoll[clip.id] ?? 0)
                    let postRoll = Double(plan.postRoll[clip.id] ?? 0)
                    
                    let velocity = VelocityEffect(rawValue: clip.velocityEffect ?? "")
                    func snapshot(_ kind: RenderLayer.Kind) -> RenderLayer {
                        RenderLayer(kind: kind, clipID: clip.id, startTime: clip.startTime,
                                    width: CGFloat(clip.width), height: CGFloat(clip.height), fill: clip.frameFill,
                                    baseProperties: clip.videoProperties, keyframes: clip.keyframes,
                                    inAnimation: clip.inAnimation, outAnimation: clip.outAnimation,
                                    textAnimations: clip.textAnimations,
                                    duration: clip.duration, masks: clip.masks, blendMode: clip.blendMode,
                                    chromaKeys: clip.chromaKeys, removeBackground: clip.removeBackground,
                                    cutoutEdge: CutoutEdge(feather: clip.removeBackgroundFeather, shift: clip.removeBackgroundShift,
                                                           sharpness: clip.removeBackgroundSharpness),
                                    cutoutStrokes: clip.removeBackground ? CutoutStrokes.image(projectPath: projectDir.path, clipName: clip.clipName) : nil,
                                    ownEffect: clip.ownEffect,
                                    velocity: clip.type == .video ? velocity : nil, velocityMap: velocity == nil ? nil : clip.timeMap,
                                    colorGrade: clip.colorGrade)
                    }
                    
                    switch clip.type {
                    case .video, .audio:
                        // A reversed clip (isReverse) plays the reversed copy of its source (EditingView+Reverse.swift) once it exists: time t of the
                        // original is time F - t of the copy (F = the copy's length), so the trims keep their meaning on the original's timeline.
                        var reversedCopy: (url: URL, copyLength: Double, originalLength: Double)?
                        // A reversed audio clip (the sound detached from a reversed video) plays the same copy's reversed sound.
                        if clip.type == .video || clip.type == .audio, clip.isReverse, let copyName = clip.reversedCopy {
                            let copyURL = projectDir.appendingPathComponent(Constants.DEFAULT_CLIP_DIRECTORY).appendingPathComponent(copyName)
                            if FileManager.default.fileExists(atPath: copyURL.path) {
                                let copyAsset = AVURLAsset(url: copyURL)
                                let copyLength = copyAsset.duration.seconds
                                // the file's real length (the trims are measured on it); the stored one only if it can't be read
                                let fileLength = AVURLAsset(url: clipURL).duration.seconds
                                let originalLength = fileLength.isFinite && fileLength > 0 ? fileLength : Double(clip.originalDuration)
                                let copyStart = copyLength - (originalLength - Double(clip.endClipTrim))     // where the used part begins in the copy
                                let copyEnd = copyLength - Double(clip.startClipTrim)                        // ... and ends
                                // A copy that doesn't fit the clip is not used (the clip would draw nothing): it plays forward instead.
                                if copyAsset.tracks(withMediaType: clip.type == .audio ? .audio : .video).first != nil, copyLength.isFinite, copyLength > 0,
                                   originalLength.isFinite, copyStart > -0.1, copyEnd > copyStart, copyEnd <= copyLength + 0.1 {
                                    reversedCopy = (copyURL, copyLength, originalLength)
                                    print("[Reverse] \(clip.clipName): playing \(copyName) from \(max(0, copyStart))s to \(copyEnd)s (copy \(copyLength)s, file \(originalLength)s)")
                                } else {
                                    print("[Reverse] \(clip.clipName): the copy does not fit (copy \(copyLength)s, file \(originalLength)s, used \(copyStart)...\(copyEnd)), playing forward")
                                }
                            }
                        }
                        // Preview only: a small proxy (PreviewClips) plays instead of the original when it exists and "Use proxy clips" is on.
                        // The export (forPreview == false) always reads the original. A reversed copy is already its own file.
                        let proxyAsset: AVURLAsset? = (forPreview && reversedCopy == nil && clip.type == .video)
                            ? ProxyMedia.asset(projectPath: projectDir.path, clipName: clip.clipName) : nil
                        let asset: AVAsset = proxyAsset ?? AVAsset(url: reversedCopy?.url ?? clipURL)
                        // The source from startClipTrim on plays at the clip's speed (a curve when speed is keyframed) inside the clip's
                        // window. Speed 1 is the old behaviour (Android trims [startClipTrim, startClipTrim + duration]); a clip that has
                        // speed edits runs out of source when the trim says so (`sourceLimit`).
                        let timeMap = clip.timeMap
                        let atSpeed1 = timeMap.isIdentity
                        // reversed: the clip starts at the original's used end (originalLength - endClipTrim), which is F - that in the copy
                        let trimStart = reversedCopy.map { max(0, $0.copyLength - ($0.originalLength - Double(clip.endClipTrim))) } ?? Double(clip.startClipTrim)
                        let windowSeconds = Double(clip.duration)
                        let sourceLimit: Double? = reversedCopy.map { atSpeed1 ? nil : $0.copyLength - Double(clip.startClipTrim) }
                            ?? ((!atSpeed1 && clip.originalDuration > 0) ? Double(clip.originalDuration - clip.endClipTrim) : nil)
                        /// Source seconds the whole window uses (the clip's "length" in the pre/post-roll maths below).
                        let sourceSpan = atSpeed1 ? windowSeconds
                            : max(0, min(timeMap.sourceOffset(atLocal: windowSeconds), (sourceLimit ?? .infinity) - trimStart))
                        let pieceScale: CMTimeScale = 24000
                        
                        /// Put the clip's footage into `track`: one scaled edit for a constant speed, short scaled pieces for a curve.
                        /// `shift` moves the source range later (the Motion panel's second track, see below); a shifted copy may use footage past the trim.
                        func insertFootage(of source: AVAssetTrack, into track: AVMutableCompositionTrack, shift: Double = 0) -> Bool {
                            let cap = shift == 0 ? min(source.timeRange.end.seconds, sourceLimit ?? .infinity) : source.timeRange.end.seconds
                            // The export of a very fast clip decodes only the frames it shows (FastFootage.swift).
                            if !forPreview, !atSpeed1, source.mediaType == .video, !clip.hasOpticalFlow, !clip.hasMotionBlur,
                               FastFootage.insert(source, into: track, start: Double(clip.startTime), window: windowSeconds,
                                                  fps: projectSettings.frameRate, trim: trimStart, end: cap,
                                                  offset: { timeMap.sourceOffset(atLocal: $0) }) { return true }
                            var inserted = false
                            for piece in timeMap.pieces(duration: windowSeconds) {
                                let s0 = trimStart + piece.s0 + shift
                                let s1 = min(trimStart + piece.s1 + shift, cap)
                                guard s1 - s0 > 0.0005 else { break }
                                let ratio = piece.s1 > piece.s0 ? (piece.b - piece.a) / (piece.s1 - piece.s0) : 1
                                let at = CMTime(seconds: Double(clip.startTime) + piece.a, preferredTimescale: pieceScale)
                                let range = CMTimeRange(start: CMTime(seconds: s0, preferredTimescale: pieceScale),
                                                        duration: CMTime(seconds: s1 - s0, preferredTimescale: pieceScale))
                                guard (try? track.insertTimeRange(range, of: source, at: at)) != nil else { return inserted }
                                inserted = true
                                let timelineLength = (s1 - s0) * ratio
                                if abs(timelineLength - (s1 - s0)) > 0.0005 {
                                    track.scaleTimeRange(CMTimeRange(start: at, duration: range.duration),
                                                         toDuration: CMTime(seconds: timelineLength, preferredTimescale: pieceScale))
                                }
                                if s1 < trimStart + piece.s1 + shift - 0.0005 { break }     // the source ran out inside this piece
                            }
                            return inserted
                        }
                        
                        if clip.type == .video, let sourceTrack = asset.tracks(withMediaType: .video).first {
                            // Footage around the trimmed range, for the blend (pre-roll / post-roll).
                            let trim = trimStart
                            let length = sourceSpan
                            let sourceEnd = max(sourceTrack.timeRange.end.seconds, 0)
                            // Footage around the clip is real only at speed 1; a clip with a speed edit blends over held frames.
                            let preReal = atSpeed1 ? min(preRoll, max(0, trim)) : 0
                            let preHold = max(0, preRoll - preReal)
                            let postReal = atSpeed1 ? min(postRoll, max(0, sourceEnd - (trim + length))) : 0
                            let postHold = max(0, postRoll - postReal)
                            
                            // Optical flow / motion blur: the picture is made from frame N and frame N + 1, so the footage goes on a SECOND track
                            // one source frame later; AVFoundation then hands both frames to the compositor (decoding, seeking, speed ramps and
                            // export included). Both tracks are shifted a quarter frame ahead, so a time that rounds a hair early never delivers
                            // the frame before the one the maths expects (MotionMath.lookAheadFrames).
                            let motionFPS = (clip.hasOpticalFlow || clip.hasMotionBlur) ? Double(sourceTrack.nominalFrameRate) : 0
                            let lookAhead = motionFPS > 0 ? MotionMath.lookAheadFrames / motionFPS : 0
                            
                            let firstNeeded = cm(clip.startTime - Float(preRoll))
                            if let target = lane(freeFrom: firstNeeded) {
                                let hold = CMTime(seconds: Constants.TRANSITION_HOLD_SAMPLE_SECONDS, preferredTimescale: scale)
                                /// A frozen frame: one sample of the source stretched over `seconds`.
                                func insertHold(sourceAt: Double, at: CMTime, seconds: Double) {
                                    guard seconds > 0.001 else { return }
                                    let at0 = max(0, min(sourceAt, max(0, sourceEnd - Constants.TRANSITION_HOLD_SAMPLE_SECONDS)))
                                    let range = CMTimeRange(start: CMTime(seconds: at0, preferredTimescale: scale), duration: hold)
                                    guard (try? target.insertTimeRange(range, of: sourceTrack, at: at)) != nil else { return }
                                    target.scaleTimeRange(CMTimeRange(start: at, duration: hold),
                                                          toDuration: CMTime(seconds: seconds, preferredTimescale: scale))
                                }
                                
                                // Before the clip (it is the B of a transition): held first frame, then real footage.
                                insertHold(sourceAt: trim - preReal, at: cm(clip.startTime - Float(preRoll)), seconds: preHold)
                                if preReal > 0.001 {
                                    let range = CMTimeRange(start: CMTime(seconds: trim - preReal, preferredTimescale: scale),
                                                            duration: CMTime(seconds: preReal, preferredTimescale: scale))
                                    _ = try? target.insertTimeRange(range, of: sourceTrack,
                                                                    at: cm(clip.startTime - Float(preReal)))
                                }
                                
                                if insertFootage(of: sourceTrack, into: target, shift: lookAhead) {
                                    var layer = snapshot(.video(trackID: target.trackID,
                                                                preferredTransform: sourceTrack.preferredTransform))
                                    if motionFPS > 0 {
                                        // `target` is busy now, so this is another lane.
                                        var nextID = kCMPersistentTrackID_Invalid
                                        if let second = lane(freeFrom: firstNeeded),
                                           insertFootage(of: sourceTrack, into: second, shift: lookAhead + 1 / motionFPS) {
                                            nextID = second.trackID
                                        }
                                        layer.motion = MotionLayerInfo(nextTrackID: nextID, sourceFPS: motionFPS, lookAhead: lookAhead,
                                                                       trim: trimStart, timeMap: timeMap,
                                                                       flowFPS: clip.hasOpticalFlow ? clip.opticalFlow?.effectiveFPS : nil,
                                                                       blendOnly: clip.opticalFlow?.method == .blend,
                                                                       glitch: clip.hasOpticalFlow && clip.opticalFlow?.method == .glitch ? clip.opticalFlow?.glitchLook : nil,
                                                                       blurOn: clip.hasMotionBlur,
                                                                       direction: clip.motionBlur?.directionValue.rawValue ?? 0,
                                                                       passes: clip.motionBlur?.effectivePasses ?? 1)
                                    }
                                    layers.append((layer, shown, drawOrder))
                                    layerByClip[clip.id] = layer
                                    drawOrder += 1
                                    contentEnd = max(contentEnd, clip.startTime + clip.duration)
                                    
                                    // After the clip (it is the A of a transition): real footage, then a held last frame.
                                    if postReal > 0.001 {
                                        let range = CMTimeRange(start: CMTime(seconds: trim + length, preferredTimescale: scale),
                                                                duration: CMTime(seconds: postReal, preferredTimescale: scale))
                                        _ = try? target.insertTimeRange(range, of: sourceTrack, at: window.end)
                                    }
                                    insertHold(sourceAt: trim + length + postReal - Constants.TRANSITION_HOLD_SAMPLE_SECONDS,
                                               at: CMTimeAdd(window.end, cm(Float(postReal))), seconds: postHold)
                                }
                            }
                        }
                        
                        // A clip whose pitch is changed plays its pitch-shifted copy (AudioPitchMedia.swift) once it is made.
                        let pitchedSource = reversedCopy == nil ? AudioPitchMedia.asset(for: clip, projectPath: projectDir.path)?.tracks(withMediaType: .audio).first : nil
                        // Noise reduction on: the cleaned copy (AudioDenoiseMedia.swift) once it is made; a pitched copy is made from it.
                        let cleanedSource = reversedCopy == nil ? AudioDenoiseMedia.asset(for: clip, projectPath: projectDir.path)?.tracks(withMediaType: .audio).first : nil
                        // Voice clean-up on: its cleaned copy (VoiceCleanup.swift) once it is made; a pitched copy is made from it.
                        let voiceSource = reversedCopy == nil ? VoiceCleanupMedia.asset(for: clip, projectPath: projectDir.path)?.tracks(withMediaType: .audio).first : nil
                        if clip.isClipHasAudio && !clip.isMute && !trackModel.muted, let audioSource = pitchedSource ?? voiceSource ?? cleanedSource ?? asset.tracks(withMediaType: .audio).first {
                            if compositionAudioTrack == nil {
                                compositionAudioTrack = composition.addMutableTrack(withMediaType: .audio,
                                                                                    preferredTrackID: kCMPersistentTrackID_Invalid)
                            }
                            if let audioTrack = compositionAudioTrack, insertFootage(of: audioSource, into: audioTrack) {
                                audioVolumes.append(AudioVolumeEntry(trackID: audioTrack.trackID, startTime: clip.startTime,
                                                                     duration: clip.duration, baseProperties: clip.videoProperties,
                                                                     keyframes: clip.keyframes,
                                                                     fx: clip.hasAudioFx ? AudioFx.Segment(clip: clip) : nil,
                                                                     duck: clip.audioDuck ? [] : AudioDuck.near(duckZones, from: Double(clip.startTime), to: Double(clip.startTime + clip.duration))))
                            }
                            // Same clips, same condition as the composition's audio: what scrubbing
                            // plays is exactly what playback would.
                            scrubSources.append(ScrubSource(url: clipURL, startTime: Double(clip.startTime),
                                                            startTrim: Double(clip.startClipTrim),
                                                            duration: Double(clip.duration), timeMap: clip.timeMap,
                                                            baseProperties: clip.videoProperties, keyframes: clip.keyframes))
                        }
                        
                    case .image:
                        let layer = snapshot(.image(clipURL))
                        layers.append((layer, shown, drawOrder))
                        layerByClip[clip.id] = layer
                        drawOrder += 1
                        contentEnd = max(contentEnd, clip.startTime + clip.duration)
                        stillEnd = CMTimeMaximum(stillEnd, shown.end)
                        
                    case .text:
                        let spec = TextSpec(text: clip.textContent ?? "", fontSize: CGFloat(clip.fontSize ?? 30),
                                            style: clip.textStyle ?? TextStyle(),
                                            canvasWidth: CGFloat(projectSettings.videoWidth))
                        layers.append((snapshot(.text(spec)), window, drawOrder))
                        drawOrder += 1
                        contentEnd = max(contentEnd, clip.startTime + clip.duration)
                        stillEnd = CMTimeMaximum(stillEnd, window.end)
                        
                    case .effect:
                        // Adjustment layer: no media. It sits in the draw order at its track's place and
                        // filters whatever the earlier tracks produced during [startTime, endTime).
                        let template = clip.effect
                        let style = template?.style ?? ""
                        if !style.isEmpty {
                            layers.append((snapshot(.effect(style: style, intensity: template?.intensity ?? 1)), window, drawOrder))
                            drawOrder += 1
                        }
                        
                    default:
                        break // EFFECT / SCENE_3D: not composited in the preview yet
                    }
                }
            }
            
            // (transitions of every track are collected below, once all layers exist)
            
            // Images and text add no media, so they'd leave the composition shorter than the timeline.
            if contentEnd > 0 {
                // An empty edit is not media: at the end of a track it does not lengthen the composition, so the preview and the export
                // stopped where the last video / sound ended (and a timeline of pictures only had nothing to play at all). Real black
                // frames (BlankVideo.swift) cover the part from the end of the media to the end of the last picture / text.
                let mediaEnd = composition.duration
                if CMTimeCompare(mediaEnd, stillEnd) < 0,
                   BlankVideo.addFiller(to: composition, from: mediaEnd, to: stillEnd) {
                    // done: the composition reaches the last clip's end
                } else {
                    let filler = composition.addMutableTrack(withMediaType: .video, preferredTrackID: kCMPersistentTrackID_Invalid)
                    filler?.insertEmptyTimeRange(CMTimeRange(start: .zero, duration: cm(contentEnd)))
                }
            }
            
            let end = composition.duration
            var builtVideoComposition: AVMutableVideoComposition?
            
            if !layers.isEmpty, CMTimeCompare(end, .zero) > 0 {
                // Split the timeline at every clip boundary so each instruction has a fixed layer stack.
                var points: [CMTime] = [.zero, end]
                for entry in layers {
                    points.append(CMTimeMinimum(CMTimeMaximum(entry.range.start, .zero), end))
                    points.append(CMTimeMinimum(CMTimeMaximum(entry.range.end, .zero), end))
                }
                points.sort { CMTimeCompare($0, $1) < 0 }
                var unique: [CMTime] = []
                for p in points where unique.last.map({ CMTimeCompare($0, p) != 0 }) ?? true { unique.append(p) }
                
                // One pass over the layers in the order they start, instead of all of them for every stretch.
                let byStart = layers.indices.sorted { CMTimeCompare(layers[$0].range.start, layers[$1].range.start) < 0 }
                var nextLayer = 0
                var showing: [Int] = []             // places in `layers`, kept in that order: it is the stack's
                var specsByClip: [UUID: [Int]] = [:]
                for (i, spec) in transitionSpecs.enumerated() {
                    specsByClip[spec.from, default: []].append(i)
                    if spec.to != spec.from { specsByClip[spec.to, default: []].append(i) }
                }
                
                var instructions: [AVVideoCompositionInstructionProtocol] = []
                for i in 0..<(unique.count - 1) {
                    let a = unique[i], b = unique[i + 1]
                    showing.removeAll { CMTimeCompare(layers[$0].range.end, b) < 0 }
                    while nextLayer < byStart.count, CMTimeCompare(layers[byStart[nextLayer]].range.start, a) <= 0 {
                        let place = byStart[nextLayer]
                        nextLayer += 1
                        guard CMTimeCompare(layers[place].range.end, b) >= 0 else { continue }
                        showing.insert(place, at: showing.firstIndex { $0 > place } ?? showing.count)
                    }
                    let active = showing.map { layers[$0].layer }
                    
                    // A transition replaces its two clips (same track, so same place in the stack)
                    // for exactly the stretch its window covers.
                    let segStart = Float(a.seconds), segEnd = Float(b.seconds)
                    let activeIDs = Set(active.map { $0.clipID })
                    var entries: [RenderEntry] = []
                    var consumed = Set<UUID>()
                    for layer in active {
                        if consumed.contains(layer.clipID) { continue }
                        if let spec = specsByClip[layer.clipID]?.lazy.map({ transitionSpecs[$0] }).first(where: {
                            activeIDs.contains($0.from) && activeIDs.contains($0.to)
                                && $0.start <= segStart + 0.001 && $0.end >= segEnd - 0.001
                        }), let from = layerByClip[spec.from], let to = layerByClip[spec.to] {
                            consumed.insert(spec.from)
                            consumed.insert(spec.to)
                            entries.append(.transition(RenderTransition(from: from, to: to, style: spec.style,
                                                                        start: spec.start,
                                                                        duration: spec.end - spec.start)))
                        } else {
                            entries.append(.layer(layer))
                        }
                    }
                    instructions.append(CompositorInstruction(timeRange: CMTimeRange(start: a, end: b),
                                                              entries: entries,
                                                              stretchToFull: projectSettings.isStretchToFull))
                }
                
                let videoComposition = AVMutableVideoComposition()
                videoComposition.customVideoCompositorClass = ClipCompositor.self
                videoComposition.renderSize = CGSize(width: projectSettings.videoWidth, height: projectSettings.videoHeight)
                videoComposition.frameDuration = CMTime(value: 1, timescale: CMTimeScale(max(projectSettings.frameRate, 1)))
                videoComposition.instructions = instructions
                builtVideoComposition = videoComposition
            }

            return BuiltComposition(composition: composition,
                                    videoComposition: builtVideoComposition,
                                    settings: projectSettings,
                                    scrubSources: scrubSources,
                                    layerCount: layers.count,
                                    audioMix: AudioVolume.makeMix(audioVolumes, in: composition))
        }
    }
}
