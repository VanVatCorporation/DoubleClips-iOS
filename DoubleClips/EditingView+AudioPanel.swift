import SwiftUI

// MARK: - Audio panel (toolbar "Audio": the Desktop's Audio tab, Android's Audio panel)
//
// Gain (dB), pan, left / right volume, pitch and the two fades of a video or audio clip (EditingView+AudioFx.swift). Each ruler drag or typed
// number is ONE undo step (the properties, every keyframe and the fades before and after). Gain, pan, left, right and pitch have a keyframe
// diamond like every other property; the pitch curve is marked Experimental and only follows its keys from the second key on. The sound is rebuilt when a change is committed (the audio tap is
// made with the composition), so a drag is heard once the finger lifts. The clip's own volume and its keyframes stay in Edit.

/// The voice filters by group, with a search box. `selected`: the id in use, nil = none, "-" = the selected clips differ.
struct VoiceFilterPicker: View {
    let selected: String?
    let onPick: (String?) -> Void
    @State private var query = ""

    var body: some View {
        VStack(spacing: 12) {
            Text(L("Voice filter")).font(.system(size: 16, weight: .semibold)).foregroundColor(.white).padding(.top, 16)
            StyleSearchField(text: $query)
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 4) {
                    if query.trimmingCharacters(in: .whitespaces).isEmpty { row(nil, "None") }
                    ForEach(VoiceFilter.groups, id: \.id) { group in
                        let found = VoiceFilter.all.filter { $0.group == group.id && StyleSearch.matches(query, $0.name, group.name) }
                        if !found.isEmpty {
                            Text(L(group.name)).font(.system(size: 12)).foregroundColor(.white.opacity(0.55)).padding(.top, 10)
                            ForEach(found) { row($0.id, $0.name) }
                        }
                    }
                    if !VoiceFilter.all.contains(where: { f in
                        StyleSearch.matches(query, f.name, VoiceFilter.groups.first { $0.id == f.group }?.name ?? "")
                    }) { StyleSearchEmpty() }
                }
            }
        }
        .padding(.horizontal, 16)
        .background(Color(hex: "#1C1C1E").ignoresSafeArea())
        .presentationDetents([.medium, .large])
    }

    private func row(_ id: String?, _ name: String) -> some View {
        Button { onPick(id) } label: {
            HStack {
                Text(L(name)).font(.system(size: 15)).foregroundColor(.white)
                Spacer()
                if id == selected { Image(systemName: "checkmark").foregroundColor(Color.mdPrimary) }
            }
            .padding(.vertical, 10).contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }
}

extension EditingView {

    struct AudioPanel: View, DragPanel {
        @ObservedObject var clip: Clip
        var peers: [Clip] = []
        let commandManager: CommandManager
        let playhead: Float
        let frameRate: Int
        let onChanged: () -> Void
        @State private var dragBefore: Snap?
        @State var moved: ((AudioPanel) -> Void)?
        @State private var confirmPitchKey = false
        @State private var measuring = false
        @State private var nothingToMeasure = false
        @State private var pickingVoice = false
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
            var voiceFilter: String?
            var voiceFilterAmount: Float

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
                voiceFilter = clip.voiceFilter
                voiceFilterAmount = clip.voiceFilterAmount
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
                clip.voiceFilter = voiceFilter
                clip.voiceFilterAmount = voiceFilterAmount
            }
        }

        private var localTime: Float { min(max(playhead - clip.startTime, 0), clip.duration) }
        private var playheadInsideClip: Bool {
            playhead >= clip.startTime - 0.001 && playhead <= clip.startTime + clip.duration + 0.001
        }

        private static let audioTypes: [VideoProperties.ValueType] = [.audioGain, .audioPan, .audioLeft, .audioRight, .audioPitch]

        var body: some View {
            VStack(alignment: .leading, spacing: 12) {
                voiceFilterBlock
                keyedRow("Gain (dB)", .audioGain, -30...30, scale: 1, unitsPerTick: 0.5, decimals: 1)
                keyedRow("Pan", .audioPan, -100...100, scale: 100, unitsPerTick: 1, decimals: 0)
                keyedRow("Left %", .audioLeft, 0...200, scale: 100, unitsPerTick: 1, decimals: 0)
                keyedRow("Right %", .audioRight, 0...200, scale: 100, unitsPerTick: 1, decimals: 0)
                fadeRow("Fade in", \.audioFadeIn)
                fadeRow("Fade out", \.audioFadeOut)
                keyedRow("Pitch (Experimental)", .audioPitch, -12...12, scale: 1, unitsPerTick: 0.5, decimals: 1)
                if everyone.contains(where: { AudioFx.holders($0.clip, .audioPitch) == 1 }) {
                    Text(L("One keyframe is just a value. Add a second keyframe to make a pitch curve."))
                        .font(.system(size: 11)).foregroundColor(.white.opacity(0.55))
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                HStack {
                    Text(L("Adjust pitch with speed")).font(.system(size: 13)).foregroundColor(.white.opacity(0.85))
                    Spacer()
                    Toggle("", isOn: Binding(get: { everyone.allSatisfy(\.clip.audioAdjustPitch) },
                                             set: { on in each("Adjust pitch with speed") { $0.set { $0.adjust = on } } }))
                        .labelsHidden().tint(Color.mdPrimary)
                }
                Text(L("Off: speed does not change the pitch. On: faster is higher, slower is lower."))
                    .font(.system(size: 11)).foregroundColor(.white.opacity(0.55))
                    .frame(maxWidth: .infinity, alignment: .leading)
                normalizeBlock
                if let voice = everyone.first(where: { $0.clip.type == .audio }) { voiceCleanupBlock(voice.clip) }
                denoiseBlock
                duckBlock
                Button(L("Reset audio effects")) { each("Reset audio effects") { $0.resetAll() } }
                    .disabled(everyone.allSatisfy(\.isDefault))
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 8)
                    .background(Color.white.opacity(0.08)).cornerRadius(8)
                Text(L("Gain, pan, left/right volume and fades are applied on top of the clip's volume. Pan: -100 is all left, 100 is all right."))
                    .font(.system(size: 11)).foregroundColor(.white.opacity(0.55))
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            .onDisappear { release("Audio") }
            .alert(L("Pitch keyframes (Experimental)"), isPresented: $confirmPitchKey) {
                Button(L("Continue")) { toggleKeys("Pitch (Experimental)", { $0.keyMode(.audioPitch) }) { $0.toggleKey(.audioPitch) } }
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
                    Toggle("", isOn: Binding(get: { everyone.allSatisfy(\.clip.audioNormalize) }, set: { setNormalize($0) }))
                        .labelsHidden().tint(Color.mdPrimary).disabled(measuring)
                }
                if clip.audioNormalize {
                    Text(mixed { $0.clip.audioNormalize ? $0.clip.audioNormalizeDb : nil } ? "-" : String(format: "%+.1f dB", clip.audioNormalizeDb))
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
            let panels = everyone.filter { $0.clip.audioNormalize != on }
            guard !panels.isEmpty else { return }
            if !on {
                each("Normalize (peak)", of: panels) { $0.set { $0.normalize = false; $0.normalizeDb = 0 } }
                return
            }
            measuring = true
            let sounds = panels.map { p in
                (url: p.clip.mediaURL(projectPath: projectPath), from: Double(p.clip.startClipTrim),
                 seconds: p.clip.timeMap.sourceOffset(atLocal: Double(p.clip.duration)))
            }
            DispatchQueue.global(qos: .userInitiated).async {
                // each clip gets the gain its own sound needs
                let gains = sounds.map { AudioNormalize.measureGainDb(url: $0.url, from: $0.from, seconds: $0.seconds) }
                DispatchQueue.main.async {
                    measuring = false
                    let measured = zip(panels, gains).filter { $0.1 != nil }
                    guard !measured.isEmpty else { nothingToMeasure = true; return }
                    each("Normalize (peak)", of: measured.map(\.0)) { p in
                        guard let db = measured.first(where: { $0.0.clip === p.clip })?.1 else { return }
                        p.set { $0.normalize = true; $0.normalizeDb = db }
                    }
                }
            }
        }

        /// Voice clean-up (VoiceCleanup.swift): Off / Echo reduction / Enhance voice, one undo step; non-destructive.
        private func voiceCleanupBlock(_ voice: Clip) -> some View {
            VStack(alignment: .leading, spacing: 8) {
                Text(L("Voice clean-up")).font(.system(size: 13)).foregroundColor(.white.opacity(0.85))
                Picker("", selection: Binding(get: { mixed { $0.clip.type == .audio ? $0.clip.voiceCleanupMode ?? "" : nil } ? "-" : voice.voiceCleanupMode ?? "" }, set: { value in
                    each("Voice clean-up") { p in
                        if p.clip.type == .audio { p.set { $0.voiceCleanup = value.isEmpty ? nil : value } }
                    }
                })) {
                    Text(L("Off")).tag("")
                    Text(L("Echo reduction")).tag(VoiceCleanupMedia.echo)
                    Text(L("Enhance voice")).tag(VoiceCleanupMedia.enhance)
                }
                .pickerStyle(.segmented)
                Text(L(voice.voiceCleanupMode == nil
                       ? "Removes the project's sound picked up while recording a voiceover, or background noise; Enhance voice does it more strongly and evens out the level."
                       : "The cleaned copy is made in the background; until it is ready the original plays. Off plays the original again."))
                    .font(.system(size: 11)).foregroundColor(.white.opacity(0.55))
            }
        }

        /// Voice filter (VoiceFilter.swift): the one in use opens the list; its strength is a slider under it.
        private var voiceFilterBlock: some View {
            VStack(alignment: .leading, spacing: 8) {
                HStack {
                    Text(L("Voice filter")).font(.system(size: 13)).foregroundColor(.white.opacity(0.85))
                    Spacer()
                    Button { pickingVoice = true } label: {
                        HStack(spacing: 6) {
                            Text(mixed { $0.clip.voiceFilter ?? "" } ? "-" : L(VoiceFilter.find(clip.voiceFilter)?.name ?? "None"))
                            Image(systemName: "chevron.up.chevron.down").font(.system(size: 11))
                        }
                        .font(.system(size: 13)).padding(.horizontal, 12).padding(.vertical, 8)
                        .background(Color.white.opacity(0.08)).cornerRadius(8)
                    }
                }
                if VoiceFilter.find(clip.voiceFilter) != nil {
                    HStack(spacing: 6) {
                        Text(L("Strength (%)"))
                            .font(.system(size: 12)).foregroundColor(.white.opacity(0.8))
                            .frame(width: 70, alignment: .leading)
                        RulerSlider(value: Binding(get: { clip.voiceFilterAmount * 100 },
                                                   set: { v in move { $0.setVoiceAmount(v) } }),
                                    range: 0...100, unitsPerTick: 1,
                                    onEditingBegan: beginDrag, onEditingEnded: { release("Voice filter") })
                        NumberField(label: "", value: Binding(
                            get: { clip.voiceFilterAmount * 100 },
                            set: { v in typed("Voice filter") { $0.setVoiceAmount(v) } }
                        ), mixed: moved == nil && mixed { $0.clip.voiceFilter == nil ? nil : $0.clip.voiceFilterAmount }) {}
                        .frame(width: 64)
                        Color.clear.frame(width: 30, height: 30)
                    }
                }
            }
            .sheet(isPresented: $pickingVoice) {
                VoiceFilterPicker(selected: mixed { $0.clip.voiceFilter ?? "" } ? "-" : clip.voiceFilter) { id in
                    pickingVoice = false
                    each("Voice filter") { $0.set { $0.voiceFilter = id } }
                }
            }
        }

        private func setVoiceAmount(_ v: Float) {
            beginDrag()
            if clip.voiceFilter != nil { clip.voiceFilterAmount = min(max((v.isNaN ? 100 : v).rounded(), 0), 100) / 100 }
        }

        private var denoiseBlock: some View {
            VStack(alignment: .leading, spacing: 8) {
                HStack {
                    Text(L("Noise reduction")).font(.system(size: 13)).foregroundColor(.white.opacity(0.85))
                    Spacer()
                    Toggle("", isOn: Binding(get: { everyone.allSatisfy(\.clip.audioDenoise) }, set: { on in
                        each("Noise reduction") { p in
                            if on, several, p.clip.voiceCleanupMode != nil { return }
                            p.set {
                                $0.denoise = on
                                if on && $0.denoiseDb <= 0 { $0.denoiseDb = 12 }
                            }
                        }
                    })).labelsHidden().tint(Color.mdPrimary)
                    .disabled(everyone.allSatisfy { $0.clip.voiceCleanupMode != nil && !$0.clip.audioDenoise })   // the clean-up already removes the noise
                }
                if clip.audioDenoise {
                    HStack(spacing: 6) {
                        Text(L("Reduction (dB)"))
                            .font(.system(size: 12)).foregroundColor(.white.opacity(0.8))
                            .frame(width: 70, alignment: .leading)
                        RulerSlider(value: Binding(get: { clip.audioDenoiseStrength },
                                                   set: { v in move { $0.setDenoise(v) } }),
                                    range: 6...30, unitsPerTick: 1,
                                    onEditingBegan: beginDrag, onEditingEnded: { release("Noise reduction") })
                        NumberField(label: "", value: Binding(
                            get: { clip.audioDenoiseStrength },
                            set: { v in typed("Noise reduction") { $0.setDenoise(v) } }
                        ), mixed: moved == nil && mixed { $0.clip.audioDenoise ? $0.clip.audioDenoiseStrength : nil }) {}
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

        private func setDenoise(_ v: Float) {
            beginDrag()
            if clip.audioDenoise { clip.audioDenoiseDb = min(max((v.isNaN ? 12 : v).rounded(), 6), 30) }
        }
        
        private func setDuck(_ v: Float) {
            beginDrag()
            if clip.audioDuck { clip.audioDuckDb = min(max(v.isNaN ? 0 : v, AudioDuck.depthRange.lowerBound), AudioDuck.depthRange.upperBound) }
        }
        
        private var duckBlock: some View {
            VStack(alignment: .leading, spacing: 8) {
                HStack {
                    Text(L("Duck other audio while this plays")).font(.system(size: 13)).foregroundColor(.white.opacity(0.85))
                    Spacer()
                    Toggle("", isOn: Binding(get: { everyone.allSatisfy(\.clip.audioDuck) }, set: { on in
                        each("Duck other audio while this plays") { $0.set { $0.duck = on } }
                    })).labelsHidden().tint(Color.mdPrimary)
                }
                if clip.audioDuck {
                    HStack(spacing: 6) {
                        Text(L("Duck depth (dB)"))
                            .font(.system(size: 12)).foregroundColor(.white.opacity(0.8))
                            .frame(width: 70, alignment: .leading)
                        RulerSlider(value: Binding(get: { clip.audioDuckDb },
                                                   set: { v in move { $0.setDuck((v * 2).rounded() / 2) } }),
                                    range: AudioDuck.depthRange, unitsPerTick: 0.5,
                                    onEditingBegan: beginDrag, onEditingEnded: { release("Duck depth (dB)") })
                        NumberField(label: "", value: Binding(
                            get: { clip.audioDuckDb },
                            set: { v in typed("Duck depth (dB)") { $0.setDuck(v) } }
                        ), mixed: moved == nil && mixed { $0.clip.audioDuck ? $0.clip.audioDuckDb : nil }) {}
                        .frame(width: 64)
                        Color.clear.frame(width: 30, height: 30)
                    }
                }
            }
        }

        private var isDefault: Bool {
            let v = clip.videoProperties
            return clip.voiceFilter == nil && !clip.audioNormalize && !clip.audioDuck && !clip.audioDenoise && v.valueAudioGain == 0 && v.valueAudioPan == 0 && v.valueAudioLeft == 1 && v.valueAudioRight == 1 && v.valueAudioPitch == 0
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
                                           set: { v in move { $0.setLive(type, v, range, scale, decimals) } }),
                            range: range, unitsPerTick: unitsPerTick,
                            onEditingBegan: beginDrag, onEditingEnded: { release(title) })
                NumberField(label: "", value: Binding(
                    get: { shown(type, scale) },
                    set: { newValue in typed(title) { $0.setLive(type, newValue, range, scale, decimals) } }
                ), mixed: moved == nil && mixed { $0.shown(type, scale) }) {}
                .frame(width: 64)
                let mode = keyMode { $0.keyMode(type) }
                KeyDiamond(mode: mode, enabled: anyInside) {
                    if type == .audioPitch, mode == .off { confirmPitchKey = true } else { toggleKeys(title, { $0.keyMode(type) }) { $0.toggleKey(type) } }
                }
            }
        }

        private func fadeRow(_ title: String, _ key: ReferenceWritableKeyPath<Clip, Float>) -> some View {
            let range: ClosedRange<Float> = 0...max(0.1, everyone.map(\.clip.duration).max() ?? 0)
            return HStack(spacing: 6) {
                Text(L(title))
                    .font(.system(size: 12)).foregroundColor(.white.opacity(0.8))
                    .frame(width: 70, alignment: .leading)
                RulerSlider(value: Binding(get: { clip[keyPath: key] },
                                           set: { v in move { $0.setFade(key, (v * 100).rounded() / 100) } }),
                            range: range, unitsPerTick: 0.05,
                            onEditingBegan: beginDrag, onEditingEnded: { release(title) })
                NumberField(label: "", value: Binding(
                    get: { clip[keyPath: key] },
                    set: { newValue in typed(title) { $0.setFade(key, newValue) } }
                ), mixed: moved == nil && mixed { $0.clip[keyPath: key] }) {}
                .frame(width: 64)
                Color.clear.frame(width: 30, height: 30)   // where the others have their diamond
            }
        }

        // MARK: editing

        /// A fade is never longer than its own clip.
        private func setFade(_ key: ReferenceWritableKeyPath<Clip, Float>, _ v: Float) {
            beginDrag()
            clip[keyPath: key] = min(max(v.isNaN ? 0 : v, 0), max(0.1, clip.duration))
        }
        
        /// One undo step for one clip.
        private func set(_ change: (inout Snap) -> Void) {
            let before = Snap(clip)
            var after = before
            change(&after)
            commit(before: before, after: after)
        }

        func beginDrag() {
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

        func endDrag() {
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
            after.voiceFilter = nil
            after.voiceFilterAmount = 1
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
