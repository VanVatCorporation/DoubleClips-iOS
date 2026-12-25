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
    
    /// Simple mode of the multi-clip panel: a slider. While the clips differ the value reads "-" and the thumb sits at the FIRST clip's
    /// value; dragging sets that value on every clip (committed when the finger lifts: one undo step).
    struct MixedSliderField: View {
        let label: String
        let shown: Float?
        let thumb: Float
        let range: ClosedRange<Float>
        let onCommit: (Float) -> Void
        @State private var dragging: Float?
        
        var body: some View {
            HStack {
                Text(LocalizedStringKey(label))
                    .font(.system(size: 12))
                    .foregroundColor(.white.opacity(0.8))
                    .frame(width: 96, alignment: .leading)
                Slider(value: Binding(get: { dragging ?? min(max(thumb, range.lowerBound), range.upperBound) },
                                      set: { dragging = $0 }),
                       in: range) { editing in
                    if !editing, let v = dragging { dragging = nil; onCommit(v) }
                }
                Text(dragging.map { MixedNumberField.format($0) } ?? MixedNumberField.format(shown))
                    .font(.system(size: 12, design: .monospaced)).foregroundColor(.white)
                    .frame(width: 56, alignment: .trailing)
            }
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
        /// Simple: a slider per property. Advanced: a text box per property (the same switch as the single-clip panel).
        @AppStorage("properties_advanced") private var advanced = false
        @AppStorage("properties_uniform_scale") private var uniformScale = true
        
        private typealias KP = WritableKeyPath<EditingView.VideoProperties, Float>
        
        private func isVisual(_ c: EditingView.Clip) -> Bool { c.type == .video || c.type == .image || c.type == .text }
        private func hasAudio(_ c: EditingView.Clip) -> Bool { c.type == .video || c.type == .audio }
        
        var body: some View {
            VStack(spacing: 12) {
                Picker("", selection: $advanced) {
                    Text("Simple").tag(false)
                    Text("Advanced").tag(true)
                }
                .pickerStyle(.segmented)
                Text(String(format: L("%d clips selected"), clips.count))
                    .font(.system(size: 13, weight: .bold))
                    .foregroundColor(.white)
                    .frame(maxWidth: .infinity, alignment: .leading)
                Text(L("A \"-\" means the clips differ. Changing a field sets it on every selected clip."))
                    .font(.system(size: 11))
                    .foregroundColor(.white.opacity(0.6))
                    .frame(maxWidth: .infinity, alignment: .leading)
                
                if clips.contains(where: isVisual) {
                    PanelSection(name: "Transform", canReset: canReset(ClipPropertiesEditor.transformTypes, isVisual), onReset: { reset("Transform", ClipPropertiesEditor.transformTypes, isVisual) }) {
                    row("Position X", \.valuePosX, -4000...4000, isVisual)
                    row("Position Y", \.valuePosY, -4000...4000, isVisual)
                    row("Rotation", \.valueRot, -360...360, isVisual)
                    row("Scale X", \.valueScaleX, 0...5, isVisual)
                    row("Scale Y", \.valueScaleY, 0...5, isVisual)
                    Toggle("Uniform scale", isOn: $uniformScale)
                        .font(.system(size: 13)).foregroundColor(.white).tint(Color.mdPrimary)
                    row("Pivot X", \.valuePivotX, 0...1, isVisual)
                    row("Pivot Y", \.valuePivotY, 0...1, isVisual)
                    }
                    PanelSection(name: "Look", canReset: canReset(ClipPropertiesEditor.lookTypes, isVisual), onReset: { reset("Look", ClipPropertiesEditor.lookTypes, isVisual) }) {
                    row("Opacity", \.valueOpacity, 0...1, isVisual)
                    row("Saturation", \.valueSaturation, 0...3, isVisual)
                    row("Brightness", \.valueBrightness, -10...10, isVisual)
                    row("Temperature", \.valueTemperature, 1000...12000, isVisual)
                    row("Hue", \.valueHue, -180...180, isVisual)
                    }
                }
                if clips.contains(where: hasAudio) {
                    PanelSection(name: "Playback", canReset: canReset([.speed, .volume], hasAudio), onReset: { reset("Playback", [.speed, .volume], hasAudio) }) {
                    row("Speed", \.valueSpeed, 0.1...5, hasAudio)
                    row("Volume", \.valueVolume, 0...2, hasAudio)
                    stateRow("Mute audio", hasAudio, { $0.isMute }) { $0.isMute = $1 }
                    }
                }
                PanelSection(name: "Template") {
                stateRow("Lock media for template", { _ in true }, { $0.isLockedForTemplate }) { $0.isLockedForTemplate = $1 }
                if clips.contains(where: { $0.type == .text }) {
                    stateRow("Let template users change font and color", { $0.type == .text }, { $0.allowTemplateStyle }) { $0.allowTemplateStyle = $1 }
                }
                }
            }
            .id(revision)
        }
        
        // MARK: Numbers
        
        private func local(_ c: EditingView.Clip) -> Float { min(max(playhead - c.startTime, 0), c.duration) }
        private func inside(_ c: EditingView.Clip) -> Bool { playhead >= c.startTime - 0.001 && playhead <= c.startTime + c.duration + 0.001 }
        
        private func value(_ c: EditingView.Clip, _ type: EditingView.VideoProperties.ValueType?, _ kp: KP) -> Float {
            guard let type, c.keyframes.isAnimated(type) else { return c.videoProperties[keyPath: kp] }
            return c.keyframes.value(for: type, base: c.videoProperties, clipStartTime: c.startTime, at: c.startTime + local(c))
        }
        
        private func row(_ label: String, _ kp: KP, _ range: ClosedRange<Float>, _ applies: @escaping (EditingView.Clip) -> Bool) -> some View {
            let targets = clips.filter(applies)
            let type = EditingView.VideoProperties.channel(for: kp)
            let values = targets.map { value($0, type, kp) }
            let shown: Float? = {
                guard let first = values.first else { return nil }
                return values.allSatisfy({ abs($0 - first) <= 1e-4 }) ? first : nil
            }()
            return HStack(spacing: 4) {
                if advanced {
                    MixedNumberField(label: label, shown: shown) { newValue in apply(label, kp, newValue, to: targets) }
                } else {
                    MixedSliderField(label: label, shown: shown, thumb: values.first ?? range.lowerBound, range: range) { newValue in
                        apply(label, kp, newValue, to: targets)
                    }
                }
                if let type {
                    let types: [EditingView.VideoProperties.ValueType] = uniformScale && (type == .scaleX || type == .scaleY) ? [.scaleX, .scaleY] : [type]
                    ResetButton(enabled: canReset(types, applies)) { reset(label, types, applies) }
                    KeyDiamond(mode: keyMode(type, targets), enabled: targets.contains(where: inside)) { toggleKeys(label, type, targets) }
                }
            }
        }
        
        // MARK: Keyframes
        
        private func hasKey(_ c: EditingView.Clip, _ type: EditingView.VideoProperties.ValueType) -> Bool {
            c.keyframes.keyframeIndex(atLocal: local(c), animating: type) != nil
        }
        
        /// A key on every clip under the playhead, keyed somewhere, or not at all.
        private func keyMode(_ type: EditingView.VideoProperties.ValueType, _ targets: [EditingView.Clip]) -> KeyDiamond.Mode {
            let under = targets.filter(inside)
            if !under.isEmpty, under.allSatisfy({ hasKey($0, type) }) { return .onKey }
            return targets.contains { $0.keyframes.isAnimated(type) } ? .animated : .off
        }
        
        /// The clips under the playhead all lose their key there, or those without get one (X / Y pairs together, like the single-clip panel).
        private func toggleKeys(_ label: String, _ type: EditingView.VideoProperties.ValueType, _ targets: [EditingView.Clip]) {
            let under = targets.filter(inside), remove = under.allSatisfy { hasKey($0, type) }
            let changing = under.filter { hasKey($0, type) == remove }
            let before = changing.map(Snap.init)
            for c in changing {
                if remove {
                    if let removed = c.keyframes.removeKey(type, atLocal: local(c)), !c.keyframes.isAnimated(type) { c.videoProperties.setValue(removed, type) }
                } else {
                    let partner = ClipPropertiesEditor.linkedPartner(type).flatMap { c.keyframes.isAnimated($0) ? nil : $0 }
                    let values = [type] + (partner.map { [$0] } ?? [])
                    let now = values.map { v in
                        c.keyframes.isAnimated(v) ? c.keyframes.value(for: v, base: c.videoProperties, clipStartTime: c.startTime, at: c.startTime + local(c))
                            : c.videoProperties.value(v)
                    }
                    for (v, value) in zip(values, now) {
                        c.keyframes.setKey(v, atLocal: local(c), value: value, base: c.videoProperties, clipStartTime: c.startTime, frameRate: frameRate)
                    }
                }
                if type == .speed { c.refitDuration() }
            }
            commit("Keyframe \(label)", before)
        }
        
        private struct Snap {
            let clip: EditingView.Clip, props: EditingView.VideoProperties, keys: EditingView.AnimatedProperty, duration: Float
            init(_ c: EditingView.Clip) { clip = c; props = c.videoProperties; keys = c.keyframes; duration = c.duration }
            func restore() { clip.videoProperties = props; clip.keyframes = keys; clip.duration = duration }
        }
        
        /// The clips already hold the new values: one undo step from `before` to them.
        private func commit(_ name: String, _ before: [Snap]) {
            let after = before.map { Snap($0.clip) }
            guard zip(before, after).contains(where: { $0.props != $1.props || $0.keys != $1.keys }) else { return }
            commandManager.execute(GenericCommand(
                description: "\(name): \(before.count) clips",
                undo: { before.forEach { $0.restore() }; onChanged() },
                redo: { after.forEach { $0.restore() }; onChanged() }
            ))
            revision += 1
            onChanged()
        }
        
        /// Sets the property on every target as one undo step (a key at the playhead for the ones with keyframes).
        private func apply(_ label: String, _ kp: KP, _ newValue: Float, to targets: [EditingView.Clip]) {
            guard !targets.isEmpty else { return }
            let type = EditingView.VideoProperties.channel(for: kp)
            let before = targets.map(Snap.init)
            for c in targets {
                // Uniform scale: the other axis follows by the same factor, clip by clip (equal when the old value was 0).
                if uniformScale, type == .scaleX || type == .scaleY {
                    let otherType: EditingView.VideoProperties.ValueType = type == .scaleX ? .scaleY : .scaleX
                    let otherKp: KP = type == .scaleX ? \.valueScaleY : \.valueScaleX
                    let old = value(c, type, kp), oldOther = value(c, otherType, otherKp)
                    write(c, otherType, otherKp, abs(old) > 1e-6 ? oldOther * (newValue / old) : newValue)
                }
                write(c, type, kp, newValue)
                if type == .speed, c.type == .video || c.type == .audio { c.refitDuration() }
            }
            commit(label, before)
        }
        
        private func now(_ c: EditingView.Clip, _ type: EditingView.VideoProperties.ValueType) -> Float {
            c.keyframes.isAnimated(type)
                ? c.keyframes.value(for: type, base: c.videoProperties, clipStartTime: c.startTime, at: c.startTime + local(c))
                : c.videoProperties.value(type)
        }
        
        private func canReset(_ types: [EditingView.VideoProperties.ValueType], _ applies: (EditingView.Clip) -> Bool) -> Bool {
            clips.filter(applies).contains { c in
                types.contains { abs(now(c, $0) - EditingView.VideoProperties.defaultValue($0)) > 1e-4 && (!c.keyframes.isAnimated($0) || inside(c)) }
            }
        }
        
        /// Properties back to their defaults on every clip they apply to, one undo step (a key at the playhead for the animated ones).
        private func reset(_ name: String, _ types: [EditingView.VideoProperties.ValueType], _ applies: (EditingView.Clip) -> Bool) {
            let targets = clips.filter(applies), before = targets.map(Snap.init)
            for c in targets {
                for type in types {
                    let value = EditingView.VideoProperties.defaultValue(type)
                    if !c.keyframes.isAnimated(type) {
                        c.videoProperties.setValue(value, type)
                    } else if inside(c) {
                        c.keyframes.setKey(type, atLocal: local(c), value: value, base: c.videoProperties, clipStartTime: c.startTime, frameRate: frameRate)
                    }
                }
                if types.contains(.speed) { c.refitDuration() }
            }
            commit("Reset \(name)", before)
        }
        
        /// One property of one clip: a key at the playhead when it has keyframes (skipped when the playhead is outside the clip), else static.
        private func write(_ c: EditingView.Clip, _ type: EditingView.VideoProperties.ValueType?, _ kp: KP, _ newValue: Float) {
            if let type, c.keyframes.isAnimated(type) {
                guard inside(c) else { return }      // nowhere to put a keyframe
                c.keyframes.setKey(type, atLocal: local(c), value: newValue, base: c.videoProperties,
                                   clipStartTime: c.startTime, frameRate: frameRate)
            } else {
                c.videoProperties[keyPath: kp] = newValue
            }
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
