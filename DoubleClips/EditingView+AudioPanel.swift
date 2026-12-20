import SwiftUI

// MARK: - Audio panel (toolbar "Audio": the Desktop's Audio tab, Android's Audio panel)
//
// Gain (dB), pan, left / right volume, pitch and the two fades of a video or audio clip (EditingView+AudioFx.swift). Each ruler drag or typed
// number is ONE undo step (the properties, every keyframe and the fades before and after). Gain, pan, left, right and pitch have a keyframe
// diamond like every other property; the pitch curve is marked Experimental and only follows its keys from the second key on. The sound is rebuilt when a change is committed (the audio tap is
// made with the composition), so a drag is heard once the finger lifts. The clip's own volume and its keyframes stay in Edit.

extension EditingView {

    struct AudioPanel: View {
        @ObservedObject var clip: Clip
        let commandManager: CommandManager
        let playhead: Float
        let frameRate: Int
        let onChanged: () -> Void
        @State private var dragBefore: Snap?
        @State private var confirmPitchKey = false
        @State private var measuring = false
        @State private var nothingToMeasure = false
        let projectPath: String

        /// What one undo step puts back.
        struct Snap: Equatable {
            var properties: VideoProperties
            var keys: AnimatedProperty
            var fadeIn: Float
            var fadeOut: Float
            var adjust: Bool
            var normalize: Bool
            var normalizeDb: Float
            var duck: Bool
            var duckDb: Float
            var denoise: Bool
            var denoiseDb: Float
            var voiceCleanup: String?

            init(_ clip: Clip) {
                properties = clip.videoProperties
                keys = clip.keyframes
                fadeIn = clip.audioFadeIn
                fadeOut = clip.audioFadeOut
                adjust = clip.audioAdjustPitch
                normalize = clip.audioNormalize
                normalizeDb = clip.audioNormalizeDb
                duck = clip.audioDuck
                duckDb = clip.audioDuckDb
                denoise = clip.audioDenoise
                denoiseDb = clip.audioDenoiseDb
                voiceCleanup = clip.voiceCleanup
            }

            func restore(_ clip: Clip) {
                clip.videoProperties = properties
                clip.keyframes = keys
                clip.audioFadeIn = fadeIn
                clip.audioFadeOut = fadeOut
                clip.audioAdjustPitch = adjust
                clip.audioNormalize = normalize
                clip.audioNormalizeDb = normalizeDb
                clip.audioDuck = duck
                clip.audioDuckDb = duckDb
                clip.audioDenoise = denoise
                clip.audioDenoiseDb = denoiseDb
                clip.voiceCleanup = voiceCleanup
            }
        }

        private var localTime: Float { min(max(playhead - clip.startTime, 0), clip.duration) }
        private var playheadInsideClip: Bool {
            playhead >= clip.startTime - 0.001 && playhead <= clip.startTime + clip.duration + 0.001
        }

        private static let audioTypes: [VideoProperties.ValueType] = [.audioGain, .audioPan, .audioLeft, .audioRight, .audioPitch]

        var body: some View {
            VStack(alignment: .leading, spacing: 12) {
                keyedRow("Gain (dB)", .audioGain, -30...30, scale: 1, unitsPerTick: 0.5, decimals: 1)
                keyedRow("Pan", .audioPan, -100...100, scale: 100, unitsPerTick: 1, decimals: 0)
                keyedRow("Left %", .audioLeft, 0...200, scale: 100, unitsPerTick: 1, decimals: 0)
                keyedRow("Right %", .audioRight, 0...200, scale: 100, unitsPerTick: 1, decimals: 0)
                fadeRow("Fade in", \.audioFadeIn)
                fadeRow("Fade out", \.audioFadeOut)
                keyedRow("Pitch (Experimental)", .audioPitch, -12...12, scale: 1, unitsPerTick: 0.5, decimals: 1)
                if AudioFx.holders(clip, .audioPitch) == 1 {
                    Text(L("One keyframe is just a value. Add a second keyframe to make a pitch curve."))
                        .font(.system(size: 11)).foregroundColor(.white.opacity(0.55))
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                HStack {
                    Text(L("Adjust pitch with speed")).font(.system(size: 13)).foregroundColor(.white.opacity(0.85))
                    Spacer()
                    Toggle("", isOn: Binding(get: { clip.audioAdjustPitch },
                                             set: { on in let before = Snap(clip); var after = before; after.adjust = on; commit(before: before, after: after) }))
                        .labelsHidden().tint(Color.mdPrimary)
                }
                Text(L("Off: speed does not change the pitch. On: faster is higher, slower is lower."))
                    .font(.system(size: 11)).foregroundColor(.white.opacity(0.55))
                    .frame(maxWidth: .infinity, alignment: .leading)
                normalizeBlock
                if clip.type == .audio { voiceCleanupBlock }
                denoiseBlock
                duckBlock
                Button(L("Reset audio effects")) { resetAll() }
                    .disabled(isDefault)
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 8)
                    .background(Color.white.opacity(0.08)).cornerRadius(8)
                Text(L("Gain, pan, left/right volume and fades are applied on top of the clip's volume. Pan: -100 is all left, 100 is all right."))
                    .font(.system(size: 11)).foregroundColor(.white.opacity(0.55))
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            .onDisappear { endDrag() }
            .alert(L("Pitch keyframes (Experimental)"), isPresented: $confirmPitchKey) {
                Button(L("Continue")) { toggleKey(.audioPitch) }
                Button(L("Cancel"), role: .cancel) {}
            } message: {
                Text(L("With two or more pitch keyframes the pitch follows a curve. The preview and the export may sound slightly different, and fast changes can make the sound a little rough. With a single keyframe the pitch stays one value. Continue?"))
            }
        }

        // MARK: normalize and ducking

        private var normalizeBlock: some View {
            VStack(alignment: .leading, spacing: 4) {
                HStack {
                    Text(L("Normalize (peak)")).font(.system(size: 13)).foregroundColor(.white.opacity(0.85))
                    Spacer()
                    if measuring { ProgressView().scaleEffect(0.7) }
                    Toggle("", isOn: Binding(get: { clip.audioNormalize }, set: { setNormalize($0) }))
                        .labelsHidden().tint(Color.mdPrimary).disabled(measuring)
                }
                if clip.audioNormalize {
                    Text(String(format: "%+.1f dB", clip.audioNormalizeDb))
                        .font(.system(size: 11)).foregroundColor(.white.opacity(0.55))
                }
                if nothingToMeasure {
                    Text(L("Nothing to measure (no preview sound or silence)."))
                        .font(.system(size: 11)).foregroundColor(.orange)
                }
            }
        }

        private func setNormalize(_ on: Bool) {
            nothingToMeasure = false
            let before = Snap(clip)
            guard on != before.normalize else { return }
            if !on {
                var after = before
                after.normalize = false
                after.normalizeDb = 0
                commit(before: before, after: after)
                return
            }
            measuring = true
            let url = clip.mediaURL(projectPath: projectPath)
            let from = Double(clip.startClipTrim)
            let seconds = clip.timeMap.sourceOffset(atLocal: Double(clip.duration))
            DispatchQueue.global(qos: .userInitiated).async {
                let db = AudioNormalize.measureGainDb(url: url, from: from, seconds: seconds)
                DispatchQueue.main.async {
                    measuring = false
                    guard let db else { nothingToMeasure = true; return }
                    var after = before
                    after.normalize = true
                    after.normalizeDb = db
                    commit(before: before, after: after)
                }
            }
        }

        /// Voice clean-up (VoiceCleanup.swift): Off / Echo reduction / Enhance voice, one undo step; non-destructive.
        private var voiceCleanupBlock: some View {
            VStack(alignment: .leading, spacing: 8) {
                Text(L("Voice clean-up")).font(.system(size: 13)).foregroundColor(.white.opacity(0.85))
                Picker("", selection: Binding(get: { clip.voiceCleanupMode ?? "" }, set: { value in
                    let before = Snap(clip); var after = before
                    after.voiceCleanup = value.isEmpty ? nil : value
                    commit(before: before, after: after)
                })) {
                    Text(L("Off")).tag("")
                    Text(L("Echo reduction")).tag(VoiceCleanupMedia.echo)
                    Text(L("Enhance voice")).tag(VoiceCleanupMedia.enhance)
                }
                .pickerStyle(.segmented)
                Text(L(clip.voiceCleanupMode == nil
                       ? "Removes the project's sound picked up while recording a voiceover, or background noise; Enhance voice does it more strongly and evens out the level."
                       : "The cleaned copy is made in the background; until it is ready the original plays. Off plays the original again."))
                    .font(.system(size: 11)).foregroundColor(.white.opacity(0.55))
            }
        }

        private var denoiseBlock: some View {
            VStack(alignment: .leading, spacing: 8) {
                HStack {
                    Text(L("Noise reduction")).font(.system(size: 13)).foregroundColor(.white.opacity(0.85))
                    Spacer()
                    Toggle("", isOn: Binding(get: { clip.audioDenoise }, set: { on in
                        let before = Snap(clip); var after = before; after.denoise = on
                        if on && after.denoiseDb <= 0 { after.denoiseDb = 12 }
                        commit(before: before, after: after)
                    })).labelsHidden().tint(Color.mdPrimary)
                    .disabled(clip.voiceCleanupMode != nil && !clip.audioDenoise)   // the clean-up already removes the noise
                }
                if clip.audioDenoise {
                    HStack(spacing: 6) {
                        Text(L("Reduction (dB)"))
                            .font(.system(size: 12)).foregroundColor(.white.opacity(0.8))
                            .frame(width: 70, alignment: .leading)
                        RulerSlider(value: Binding(get: { clip.audioDenoiseStrength },
                                                   set: { beginDrag(); clip.audioDenoiseDb = min(max(($0.isNaN ? 12 : $0).rounded(), 6), 30) }),
                                    range: 6...30, unitsPerTick: 1,
                                    onEditingBegan: beginDrag, onEditingEnded: endDrag)
                        NumberField(label: "", value: Binding(
                            get: { clip.audioDenoiseStrength },
                            set: { v in beginDrag(); clip.audioDenoiseDb = min(max((v.isNaN ? 12 : v).rounded(), 6), 30); endDrag() }
                        )) {}
                        .frame(width: 64)
                        Color.clear.frame(width: 30, height: 30)
                    }
                    Text(L(FFmpegBackend.isAvailable
                           ? "The cleaned copy is made in the background; until it is ready the original plays."
                           : "The cleaned copy is made in the background; until it is ready the original plays. Without FFmpeg in this build the result is close to, not identical to, other versions of the app."))
                        .font(.system(size: 11)).foregroundColor(.white.opacity(0.55))
                }
            }
        }

        private var duckBlock: some View {
            VStack(alignment: .leading, spacing: 8) {
                HStack {
                    Text(L("Duck other audio while this plays")).font(.system(size: 13)).foregroundColor(.white.opacity(0.85))
                    Spacer()
                    Toggle("", isOn: Binding(get: { clip.audioDuck }, set: { on in
                        let before = Snap(clip); var after = before; after.duck = on; commit(before: before, after: after)
                    })).labelsHidden().tint(Color.mdPrimary)
                }
                if clip.audioDuck {
                    HStack(spacing: 6) {
                        Text(L("Duck depth (dB)"))
                            .font(.system(size: 12)).foregroundColor(.white.opacity(0.8))
                            .frame(width: 70, alignment: .leading)
                        RulerSlider(value: Binding(get: { clip.audioDuckDb },
                                                   set: { beginDrag(); clip.audioDuckDb = min(max((($0.isNaN ? 0 : $0) * 2).rounded() / 2, AudioDuck.depthRange.lowerBound), AudioDuck.depthRange.upperBound) }),
                                    range: AudioDuck.depthRange, unitsPerTick: 0.5,
                                    onEditingBegan: beginDrag, onEditingEnded: endDrag)
                        NumberField(label: "", value: Binding(
                            get: { clip.audioDuckDb },
                            set: { v in beginDrag(); clip.audioDuckDb = min(max(v.isNaN ? 0 : v, AudioDuck.depthRange.lowerBound), AudioDuck.depthRange.upperBound); endDrag() }
                        )) {}
                        .frame(width: 64)
                        Color.clear.frame(width: 30, height: 30)
                    }
                }
            }
        }

        private var isDefault: Bool {
            let v = clip.videoProperties
            return !clip.audioNormalize && !clip.audioDuck && !clip.audioDenoise && v.valueAudioGain == 0 && v.valueAudioPan == 0 && v.valueAudioLeft == 1 && v.valueAudioRight == 1 && v.valueAudioPitch == 0
                && !AudioFx.channelsKeyed(clip) && !AudioFx.isKeyed(clip, .audioPitch) && clip.audioFadeIn <= 0 && clip.audioFadeOut <= 0
        }

        // MARK: rows

        private func shown(_ type: VideoProperties.ValueType, _ scale: Float) -> Float {
            AudioFx.value(clip, type, at: playhead) * scale
        }

        private func keyMode(_ type: VideoProperties.ValueType) -> KeyDiamond.Mode {
            guard clip.keyframes.isAnimated(type) else { return .off }
            return clip.keyframes.keyframeIndex(atLocal: localTime, animating: type) != nil ? .onKey : .animated
        }

        private func keyedRow(_ title: String, _ type: VideoProperties.ValueType, _ range: ClosedRange<Float>, scale: Float,
                              unitsPerTick: Float, decimals: Int) -> some View {
            HStack(spacing: 6) {
                Text(L(title))
                    .font(.system(size: 12)).foregroundColor(.white.opacity(0.8))
                    .frame(width: 70, alignment: .leading)
                RulerSlider(value: Binding(get: { shown(type, scale) },
                                           set: { setLive(type, $0, range, scale, decimals) }),
                            range: range, unitsPerTick: unitsPerTick,
                            onEditingBegan: beginDrag, onEditingEnded: endDrag)
                NumberField(label: "", value: Binding(
                    get: { shown(type, scale) },
                    set: { newValue in beginDrag(); setLive(type, newValue, range, scale, decimals); endDrag() }
                )) {}
                .frame(width: 64)
                KeyDiamond(mode: keyMode(type), enabled: playheadInsideClip) {
                    if type == .audioPitch, !clip.keyframes.isAnimated(type) { confirmPitchKey = true } else { toggleKey(type) }
                }
            }
        }

        private func fadeRow(_ title: String, _ key: ReferenceWritableKeyPath<Clip, Float>) -> some View {
            let range: ClosedRange<Float> = 0...max(0.1, clip.duration)
            return HStack(spacing: 6) {
                Text(L(title))
                    .font(.system(size: 12)).foregroundColor(.white.opacity(0.8))
                    .frame(width: 70, alignment: .leading)
                RulerSlider(value: Binding(get: { clip[keyPath: key] },
                                           set: { beginDrag(); clip[keyPath: key] = min(max((($0.isNaN ? 0 : $0) * 100).rounded() / 100, range.lowerBound), range.upperBound) }),
                            range: range, unitsPerTick: 0.05,
                            onEditingBegan: beginDrag, onEditingEnded: endDrag)
                NumberField(label: "", value: Binding(
                    get: { clip[keyPath: key] },
                    set: { newValue in beginDrag(); clip[keyPath: key] = min(max(newValue.isNaN ? 0 : newValue, range.lowerBound), range.upperBound); endDrag() }
                )) {}
                .frame(width: 64)
                Color.clear.frame(width: 30, height: 30)   // where the others have their diamond
            }
        }

        // MARK: editing

        private func beginDrag() {
            if dragBefore == nil { dragBefore = Snap(clip) }
        }

        /// A ruler step or a typed number: heard once the finger lifts. A keyed property edits its key at the playhead (adding one);
        /// any other is the plain value.
        private func setLive(_ type: VideoProperties.ValueType, _ value: Float, _ range: ClosedRange<Float>, _ scale: Float, _ decimals: Int) {
            beginDrag()
            let rounder = powf(10, Float(decimals))
            let shownValue = min(max((((value.isNaN ? 0 : value) * rounder).rounded() / rounder), range.lowerBound), range.upperBound)
            let raw = shownValue / scale
            if clip.keyframes.isAnimated(type) {
                guard playheadInsideClip else { return }
                clip.keyframes.setKey(type, atLocal: localTime, value: raw, base: clip.videoProperties,
                                      clipStartTime: clip.startTime, frameRate: frameRate)
            } else {
                clip.videoProperties.setValue(raw, type)
            }
        }

        private func endDrag() {
            guard let before = dragBefore else { return }
            dragBefore = nil
            commit(before: before, after: Snap(clip))
        }

        /// The diamond: key the property at the playhead from its value, or take the key there off (the last one leaves it where it was).
        private func toggleKey(_ type: VideoProperties.ValueType) {
            guard playheadInsideClip else { return }
            let before = Snap(clip)
            let now = AudioFx.value(clip, type, at: playhead)
            if clip.keyframes.keyframeIndex(atLocal: localTime, animating: type) != nil {
                if let removed = clip.keyframes.removeKey(type, atLocal: localTime), !clip.keyframes.isAnimated(type) {
                    clip.videoProperties.setValue(removed, type)
                }
            } else {
                clip.keyframes.setKey(type, atLocal: localTime, value: now, base: clip.videoProperties,
                                      clipStartTime: clip.startTime, frameRate: frameRate)
            }
            commit(before: before, after: Snap(clip))
        }

        private func resetAll() {
            let before = Snap(clip)
            var after = before
            for type in Self.audioTypes {
                for i in after.keys.keyframes.indices.reversed() where after.keys.keyframes[i].animates(type) {
                    after.keys.keyframes[i].animate(type, false)
                    if after.keys.keyframes[i].channelList.isEmpty { after.keys.keyframes.remove(at: i) }
                }
            }
            after.properties.valueAudioGain = 0
            after.properties.valueAudioPan = 0
            after.properties.valueAudioLeft = 1
            after.properties.valueAudioRight = 1
            after.properties.valueAudioPitch = 0
            after.fadeIn = 0
            after.fadeOut = 0
            // Normalize, ducking and noise reduction go back to off too (their amounts to the defaults)
            after.normalize = false
            after.normalizeDb = 0
            after.duck = false
            after.duckDb = -12
            after.denoise = false
            after.denoiseDb = 12
            commit(before: before, after: after)
        }

        private func commit(before: Snap, after: Snap) {
            guard before != after else { return }
            let target = clip
            let changed = onChanged
            after.restore(target)
            commandManager.execute(GenericCommand(
                description: "Audio effects: \(clip.clipName)",
                undo: { before.restore(target); changed() },
                redo: { after.restore(target); changed() }))
            changed()
        }
    }
}
