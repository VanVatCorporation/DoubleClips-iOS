import SwiftUI

// MARK: - Audio panel (toolbar "Audio": the Desktop's Audio tab, Android's Audio panel)
//
// Gain (dB), pan, left / right volume and the two fades of a video or audio clip (EditingView+AudioFx.swift). Each ruler drag or typed
// number is ONE undo step with the six values before and after. The sound is rebuilt when a change is committed (the audio tap is
// made with the composition), so a drag is heard once the finger lifts. The clip's own volume and its keyframes stay in Edit.

extension EditingView {

    struct AudioPanel: View {
        @ObservedObject var clip: Clip
        let commandManager: CommandManager
        let onChanged: () -> Void
        @State private var dragBefore: Values?

        /// The six values, in the units the rows show.
        struct Values: Equatable {
            var gainDb: Float, pan: Float, left: Float, right: Float, fadeIn: Float, fadeOut: Float, pitch: Float, adjust: Bool

            static let defaults = Values(gainDb: 0, pan: 0, left: 100, right: 100, fadeIn: 0, fadeOut: 0, pitch: 0, adjust: false)

            init(gainDb: Float, pan: Float, left: Float, right: Float, fadeIn: Float, fadeOut: Float, pitch: Float, adjust: Bool) {
                self.pitch = pitch; self.adjust = adjust
                self.gainDb = gainDb; self.pan = pan; self.left = left; self.right = right; self.fadeIn = fadeIn; self.fadeOut = fadeOut
            }

            init(_ clip: Clip) {
                self.init(gainDb: clip.audioGainDb, pan: clip.audioPan * 100, left: clip.audioVolumeL * 100,
                          right: clip.audioVolumeR * 100, fadeIn: clip.audioFadeIn, fadeOut: clip.audioFadeOut,
                          pitch: clip.audioPitchSemitones, adjust: clip.audioAdjustPitch)
            }

            func apply(_ clip: Clip) {
                clip.audioGainDb = min(max(gainDb, AudioFx.gainRange.lowerBound), AudioFx.gainRange.upperBound)
                clip.audioPan = min(max(pan, -100), 100) / 100
                clip.audioVolumeL = min(max(left, 0), 200) / 100
                clip.audioVolumeR = min(max(right, 0), 200) / 100
                clip.audioFadeIn = max(fadeIn, 0)
                clip.audioFadeOut = max(fadeOut, 0)
                clip.audioPitchSemitones = min(max(pitch, -12), 12)
                clip.audioAdjustPitch = adjust
            }
        }

        var body: some View {
            VStack(alignment: .leading, spacing: 12) {
                row("Gain (dB)", \.gainDb, -30...30, unitsPerTick: 0.5, decimals: 1)
                row("Pan", \.pan, -100...100, unitsPerTick: 1, decimals: 0)
                row("Left %", \.left, 0...200, unitsPerTick: 1, decimals: 0)
                row("Right %", \.right, 0...200, unitsPerTick: 1, decimals: 0)
                row("Fade in", \.fadeIn, 0...max(0.1, clip.duration), unitsPerTick: 0.05, decimals: 2)
                row("Fade out", \.fadeOut, 0...max(0.1, clip.duration), unitsPerTick: 0.05, decimals: 2)
                row("Pitch", \.pitch, -12...12, unitsPerTick: 0.5, decimals: 1)
                HStack {
                    Text(L("Adjust pitch with speed")).font(.system(size: 13)).foregroundColor(.white.opacity(0.85))
                    Spacer()
                    Toggle("", isOn: Binding(get: { clip.audioAdjustPitch },
                                             set: { on in var v = Values(clip); v.adjust = on; commit(before: Values(clip), after: v) }))
                        .labelsHidden().tint(Color.mdPrimary)
                }
                Text(L("Off: speed does not change the pitch. On: faster is higher, slower is lower."))
                    .font(.system(size: 11)).foregroundColor(.white.opacity(0.55))
                    .frame(maxWidth: .infinity, alignment: .leading)
                Button(L("Reset audio effects")) { var v = Values.defaults; v.adjust = clip.audioAdjustPitch; commit(before: Values(clip), after: v) }
                    .disabled({ var v = Values.defaults; v.adjust = clip.audioAdjustPitch; return Values(clip) == v }())
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 8)
                    .background(Color.white.opacity(0.08)).cornerRadius(8)
                Text(L("Gain, pan, left/right volume and fades are applied on top of the clip's volume. Pan: -100 is all left, 100 is all right."))
                    .font(.system(size: 11)).foregroundColor(.white.opacity(0.55))
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            .onDisappear { endDrag() }
        }

        private func row(_ title: String, _ key: WritableKeyPath<Values, Float>, _ range: ClosedRange<Float>,
                         unitsPerTick: Float, decimals: Int) -> some View {
            HStack(spacing: 6) {
                Text(L(title))
                    .font(.system(size: 12)).foregroundColor(.white.opacity(0.8))
                    .frame(width: 70, alignment: .leading)
                RulerSlider(value: Binding(get: { Values(clip)[keyPath: key] },
                                           set: { setLive(key, $0, range, decimals) }),
                            range: range, unitsPerTick: unitsPerTick,
                            onEditingBegan: beginDrag, onEditingEnded: endDrag)
                NumberField(label: "", value: Binding(
                    get: { Values(clip)[keyPath: key] },
                    set: { newValue in beginDrag(); setLive(key, newValue, range, decimals); endDrag() }
                )) {}
                .frame(width: 64)
            }
        }

        private func beginDrag() {
            if dragBefore == nil { dragBefore = Values(clip) }
        }

        private func setLive(_ key: WritableKeyPath<Values, Float>, _ value: Float, _ range: ClosedRange<Float>, _ decimals: Int) {
            beginDrag()
            let scale = powf(10, Float(decimals))
            var v = Values(clip)
            v[keyPath: key] = min(max(((value.isNaN ? 0 : value) * scale).rounded() / scale, range.lowerBound), range.upperBound)
            v.apply(clip)
        }

        private func endDrag() {
            guard let before = dragBefore else { return }
            dragBefore = nil
            commit(before: before, after: Values(clip))
        }

        private func commit(before: Values, after: Values) {
            guard before != after else { return }
            let target = clip
            let changed = onChanged
            after.apply(target)
            commandManager.execute(GenericCommand(
                description: "Audio effects: \(clip.clipName)",
                undo: { before.apply(target); changed() },
                redo: { after.apply(target); changed() }))
            changed()
        }
    }
}
