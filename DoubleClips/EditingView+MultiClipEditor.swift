import SwiftUI

// MARK: - Several clips, one properties panel
//
// Opened from the multi-select toolbar ("Properties"). A field whose value differs across the selected clips shows "-";
// typing a value sets it on every clip the field applies to, as ONE undo step. Properties with keyframes are read and keyed at
// the playhead, like the single-clip panel (ClipPropertiesEditor).

extension EditingView {
    
    /// A number box that shows "-" while the clips differ, and only commits something the user typed.
    struct MixedNumberField: View {
        let label: String
        /// nil = the clips differ.
        let shown: Float?
        let onCommit: (Float) -> Void
        @State private var text = ""
        @FocusState private var focused: Bool
        
        var body: some View {
            HStack {
                Text(LocalizedStringKey(label))
                    .font(.system(size: 12))
                    .foregroundColor(.white.opacity(0.8))
                    .frame(width: 96, alignment: .leading)
                TextField("", text: $text)
                    .keyboardType(.numbersAndPunctuation)
                    .focused($focused)
                    .font(.system(size: 13, design: .monospaced))
                    .foregroundColor(.white)
                    .padding(6)
                    .background(Color.white.opacity(0.08))
                    .cornerRadius(6)
                    .onSubmit(commit)
                    .onChange(of: focused) { isFocused in if !isFocused { commit() } }
            }
            .onAppear { text = Self.format(shown) }
            .onChange(of: shown) { newValue in if !focused { text = Self.format(newValue) } }
        }
        
        private func commit() {
            let trimmed = text.trimmingCharacters(in: .whitespaces)
            if trimmed.isEmpty || trimmed == "-" { text = Self.format(shown); return }
            if let parsed = Float(trimmed.replacingOccurrences(of: ",", with: ".")), parsed.isFinite {
                if shown == nil || abs(parsed - (shown ?? 0)) > 1e-6 { onCommit(parsed) }
            }
            text = Self.format(shown)
        }
        
        static func format(_ v: Float?) -> String {
            guard let v else { return "-" }
            let s = String(format: "%.2f", v)
            return s.contains(".") ? s.replacingOccurrences(of: #"\.?0+$"#, with: "", options: .regularExpression) : s
        }
    }
    
    struct MultiClipPropertiesEditor: View {
        let clips: [EditingView.Clip]
        let commandManager: CommandManager
        let playhead: Float
        let frameRate: Int
        let onChanged: () -> Void
        
        /// Bumped after every edit so the boxes re-read the clips.
        @State private var revision = 0
        
        private typealias KP = WritableKeyPath<EditingView.VideoProperties, Float>
        
        private func isVisual(_ c: EditingView.Clip) -> Bool { c.type == .video || c.type == .image || c.type == .text }
        private func hasAudio(_ c: EditingView.Clip) -> Bool { c.type == .video || c.type == .audio }
        
        var body: some View {
            VStack(spacing: 12) {
                Text(String(format: L("%d clips selected"), clips.count))
                    .font(.system(size: 13, weight: .bold))
                    .foregroundColor(.white)
                    .frame(maxWidth: .infinity, alignment: .leading)
                Text(L("A \"-\" means the clips differ. Changing a field sets it on every selected clip."))
                    .font(.system(size: 11))
                    .foregroundColor(.white.opacity(0.6))
                    .frame(maxWidth: .infinity, alignment: .leading)
                
                if clips.contains(where: isVisual) {
                    sectionTitle("Transform")
                    row("Position X", \.valuePosX, isVisual)
                    row("Position Y", \.valuePosY, isVisual)
                    row("Rotation", \.valueRot, isVisual)
                    row("Scale X", \.valueScaleX, isVisual)
                    row("Scale Y", \.valueScaleY, isVisual)
                    row("Pivot X", \.valuePivotX, isVisual)
                    row("Pivot Y", \.valuePivotY, isVisual)
                    sectionTitle("Look")
                    row("Opacity", \.valueOpacity, isVisual)
                    row("Saturation", \.valueSaturation, isVisual)
                    row("Brightness", \.valueBrightness, isVisual)
                    row("Temperature", \.valueTemperature, isVisual)
                    row("Hue", \.valueHue, isVisual)
                }
                if clips.contains(where: hasAudio) {
                    sectionTitle("Playback")
                    row("Speed", \.valueSpeed, hasAudio)
                    row("Volume", \.valueVolume, hasAudio)
                    stateRow("Mute audio", hasAudio, { $0.isMute }) { $0.isMute = $1 }
                }
                sectionTitle("Template")
                stateRow("Lock media for template", { _ in true }, { $0.isLockedForTemplate }) { $0.isLockedForTemplate = $1 }
            }
            .id(revision)
        }
        
        private func sectionTitle(_ text: String) -> some View {
            Text(L(text).uppercased())
                .font(.system(size: 11, weight: .bold))
                .foregroundColor(Color.mdPrimary)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.top, 6)
        }
        
        // MARK: Numbers
        
        private func local(_ c: EditingView.Clip) -> Float { min(max(playhead - c.startTime, 0), c.duration) }
        private func inside(_ c: EditingView.Clip) -> Bool { playhead >= c.startTime - 0.001 && playhead <= c.startTime + c.duration + 0.001 }
        
        private func value(_ c: EditingView.Clip, _ type: EditingView.VideoProperties.ValueType?, _ kp: KP) -> Float {
            guard let type, c.keyframes.isAnimated(type) else { return c.videoProperties[keyPath: kp] }
            return c.keyframes.value(for: type, base: c.videoProperties, clipStartTime: c.startTime, at: c.startTime + local(c))
        }
        
        private func row(_ label: String, _ kp: KP, _ applies: (EditingView.Clip) -> Bool) -> some View {
            let targets = clips.filter(applies)
            let type = EditingView.VideoProperties.channel(for: kp)
            let values = targets.map { value($0, type, kp) }
            let shown: Float? = {
                guard let first = values.first else { return nil }
                return values.allSatisfy({ abs($0 - first) <= 1e-4 }) ? first : nil
            }()
            return MixedNumberField(label: label, shown: shown) { newValue in
                apply(label, kp, newValue, to: targets)
            }
        }
        
        /// Sets the property on every target as one undo step (a key at the playhead for the ones with keyframes).
        private func apply(_ label: String, _ kp: KP, _ newValue: Float, to targets: [EditingView.Clip]) {
            guard !targets.isEmpty else { return }
            let type = EditingView.VideoProperties.channel(for: kp)
            struct Snap { let clip: EditingView.Clip; let props: EditingView.VideoProperties; let keys: EditingView.AnimatedProperty; let duration: Float }
            let before = targets.map { Snap(clip: $0, props: $0.videoProperties, keys: $0.keyframes, duration: $0.duration) }
            for c in targets {
                if let type, c.keyframes.isAnimated(type) {
                    guard inside(c) else { continue }      // nowhere to put a keyframe
                    c.keyframes.setKey(type, atLocal: local(c), value: newValue, base: c.videoProperties,
                                       clipStartTime: c.startTime, frameRate: frameRate)
                } else {
                    c.videoProperties[keyPath: kp] = newValue
                }
                if type == .speed, c.type == .video || c.type == .audio { c.refitDuration() }
            }
            let after = targets.map { Snap(clip: $0, props: $0.videoProperties, keys: $0.keyframes, duration: $0.duration) }
            guard zip(before, after).contains(where: { $0.props != $1.props || $0.keys != $1.keys }) else { return }
            commandManager.execute(GenericCommand(
                description: "\(label): \(targets.count) clips",
                undo: { for s in before { s.clip.videoProperties = s.props; s.clip.keyframes = s.keys; s.clip.duration = s.duration }; onChanged() },
                redo: { for s in after { s.clip.videoProperties = s.props; s.clip.keyframes = s.keys; s.clip.duration = s.duration }; onChanged() }
            ))
            revision += 1
            onChanged()
        }
        
        // MARK: On / off
        
        /// "-" while the clips differ; picking On / Off sets all of them.
        private func stateRow(_ label: String, _ applies: (EditingView.Clip) -> Bool,
                              _ get: @escaping (EditingView.Clip) -> Bool,
                              _ set: @escaping (EditingView.Clip, Bool) -> Void) -> some View {
            let targets = clips.filter(applies)
            let on = targets.filter(get).count
            let state = on == 0 ? 1 : (on == targets.count ? 2 : 0)         // 0 = mixed, 1 = off, 2 = on
            return HStack {
                Text(LocalizedStringKey(label)).font(.system(size: 12)).foregroundColor(.white.opacity(0.8))
                Spacer()
                Picker("", selection: Binding(
                    get: { state },
                    set: { picked in
                        guard picked != 0 else { return }
                        let value = picked == 2
                        let previous = targets.map { ($0, get($0)) }
                        commandManager.execute(GenericCommand(
                            description: "\(label): \(targets.count) clips",
                            undo: { for (c, old) in previous { set(c, old) }; onChanged() },
                            redo: { for c in targets { set(c, value) }; onChanged() }
                        ))
                        revision += 1
                    })) {
                    Text("-").tag(0)
                    Text(L("Off")).tag(1)
                    Text(L("On")).tag(2)
                }
                .pickerStyle(.segmented)
                .frame(width: 150)
            }
        }
    }
}
