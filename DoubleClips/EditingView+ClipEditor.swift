import SwiftUI
import Combine

// MARK: - Clip editor panels
//
// iOS counterpart of ClipEditSpecificAreaScreen (+ TextEditSpecificAreaScreen).
// Every change goes through CommandManager so it is undoable, and calls `onChanged`
// so the preview can refresh.

extension EditingView {
    
    // MARK: Number field
    
    struct NumberField: View {
        let label: String
        @Binding var value: Float
        /// Several clips with different values: shows "-", and any typed number counts.
        var mixed = false
        var onCommit: () -> Void = {}
        @State private var text: String = ""
        @FocusState private var focused: Bool
        
        var body: some View {
            HStack {
                // An empty label takes no space (the In / Out animation rows use the field on its own beside a menu);
                // before, it still reserved the 80 pt label column and pushed the box off the panel's right edge.
                if !label.isEmpty {
                    Text(LocalizedStringKey(label))
                        .font(.system(size: 12))
                        .foregroundColor(.white.opacity(0.8))
                        .frame(width: 80, alignment: .leading)
                }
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
            .onAppear { text = shown }
            .onChange(of: shown) { newValue in if !focused { text = newValue } }
        }
        
        private var shown: String { mixed ? "-" : Self.format(value) }
        
        private func commit() {
            if let parsed = Float(text.trimmingCharacters(in: .whitespaces)), parsed != value || mixed, text != shown {
                value = parsed
                onCommit()
            }
            text = shown
        }
        
        static func format(_ v: Float) -> String {
            let s = String(format: "%.2f", v)
            return s.contains(".") ? s.replacingOccurrences(of: #"\.?0+$"#, with: "", options: .regularExpression) : s
        }
    }
    
    // MARK: Slider with reset + undo registration
    
    struct PropertySlider: View {
        let label: String
        @Binding var value: Float
        let range: ClosedRange<Float>
        var resetTo: Float? = nil
        /// Several clips with different values: reads "-" until it is dragged.
        var mixed = false
        var onEditingBegan: () -> Void = {}
        var onEditingEnded: () -> Void = {}
        @State private var editing = false
        
        var body: some View {
            HStack {
                Text(LocalizedStringKey(label))
                    .font(.system(size: 12))
                    .foregroundColor(.white.opacity(0.8))
                    .frame(width: 80, alignment: .leading)
                
                Slider(
                    value: Binding(get: { Double(value) }, set: {
                        // An edit begins with its first change: after a drag iOS 26 reports one more "began", with the same value and
                        // without an end, and the state kept for undo then would be put back by a much later edit.
                        guard editing || abs(Float($0) - value) > (range.upperBound - range.lowerBound) * 1e-5 else { return }
                        if !editing { editing = true; onEditingBegan() }
                        value = Float($0)
                    }),
                    in: Double(range.lowerBound)...Double(range.upperBound),
                    onEditingChanged: { now in if !now, editing { editing = false; onEditingEnded() } }
                )
                .accentColor(Color.mdPrimary)
                
                Text(mixed && !editing ? "-" : String(format: "%.2f", value))
                    .font(.system(size: 12, design: .monospaced))
                    .foregroundColor(.white)
                    .frame(width: 48, alignment: .trailing)
                
                if let resetTo {
                    Button {
                        onEditingBegan()
                        value = resetTo
                        onEditingEnded()
                    } label: {
                        Image(systemName: "arrow.counterclockwise")
                            .font(.system(size: 12))
                            .foregroundColor(.white.opacity(0.7))
                    }
                }
            }
        }
    }
    
    // MARK: Collapsible sections
    
    /// Which sections of the property panels are open: only "Clip" at first; what is opened stays open until the app closes
    /// (the same on every clip, as on desktop).
    final class PanelSections: ObservableObject {
        static let shared = PanelSections()
        @Published var open: Set<String> = ["Clip"]
        func toggle(_ name: String) { if open.contains(name) { open.remove(name) } else { open.insert(name) } }
    }
    
    /// A title that opens and closes what is under it, with a reset and a keyframe diamond for everything in it where it has them.
    struct PanelSection<Content: View>: View {
        let name: String
        /// Shown in place of the name ("Keyframes (3)").
        var title: String? = nil
        /// nil = no reset; `canReset` false = everything is at its default already.
        var canReset = true
        var onReset: (() -> Void)? = nil
        var diamond: KeyDiamond? = nil
        @ViewBuilder let content: () -> Content
        @ObservedObject private var sections = PanelSections.shared
        
        var body: some View {
            let isOpen = sections.open.contains(name)
            VStack(spacing: 12) {
                HStack(spacing: 4) {
                    Button { withAnimation(.easeInOut(duration: 0.2)) { sections.toggle(name) } } label: {
                        HStack(spacing: 6) {
                            Image(systemName: "chevron.right")
                                .font(.system(size: 10, weight: .bold))
                                .rotationEffect(.degrees(isOpen ? 90 : 0))
                            Text((title ?? L(name)).uppercased())
                                .font(.system(size: 11, weight: .bold))
                            Spacer(minLength: 0)
                        }
                        .foregroundColor(Color.mdPrimary)
                        .frame(minHeight: 30)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityValue(L(isOpen ? "Expanded" : "Collapsed"))
                    if let onReset { ResetButton(label: "Reset everything in this section", enabled: canReset, action: onReset) }
                    if let diamond { diamond }
                }
                if isOpen { content() }
            }
        }
    }
    
    /// The round arrow that puts a property (or a whole section) back to its default.
    struct ResetButton: View {
        var label = "Reset to default"
        var enabled = true
        let action: () -> Void
        var body: some View {
            Button(action: action) {
                Image(systemName: "arrow.counterclockwise")
                    .font(.system(size: 12))
                    .foregroundColor(.white.opacity(0.7))
                    .frame(width: 26, height: 30)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .disabled(!enabled)
            .opacity(enabled ? 1 : 0.3)
            .accessibilityLabel(L(label))
        }
    }
    
    // MARK: - Clip properties editor
    
    struct ClipPropertiesEditor: View {
        @ObservedObject var clip: EditingView.Clip
        @ObservedObject private var gizmo = GizmoModeState.shared
        let commandManager: CommandManager
        let playhead: Float
        let frameRate: Int
        let onChanged: () -> Void
        
        /// Snapshot taken when a slider drag / field edit begins, so the whole gesture is one undo step.
        @State private var propertiesBefore: EditingView.VideoProperties?
        @State private var keysBefore: EditingView.AnimatedProperty?
        @State private var durationBefore: Float?
        
        /// Animation packs sheet; `registryVersion` bumps when a pack is imported / removed so the
        /// pickers below re-read the animation registry.
        @State private var showAnimationPacks = false
        @State private var registryVersion = 0
        
        /// Keyframe whose easing grid is open.
        @State private var easingSheet: EditingView.EasingSheetTarget?
        
        /// Simple: sliders for almost every property. Advanced: text boxes for all of them (the same switch as the desktop's pane).
        @AppStorage("properties_advanced") private var advanced = false
        /// Scale X / Y: while on, typing or dragging one of them moves the other by the same factor (their ratio is kept).
        @AppStorage("properties_uniform_scale") private var uniformScale = true
        
        private var isVisual: Bool { clip.type == .video || clip.type == .image || clip.type == .text }
        private var hasAudio: Bool { clip.type == .video || clip.type == .audio }
        
        var body: some View {
            VStack(spacing: 12) {
                
                Picker("", selection: $advanced) {
                    Text("Simple").tag(false)
                    Text("Advanced").tag(true)
                }
                .pickerStyle(.segmented)
                
                PanelSection(name: "Clip") {
                // Trim — only meaningful for media with a source duration.
                if clip.type == .video || clip.type == .audio {
                    NumberField(label: "Start trim", value: trimBinding(start: true)) { onChanged() }
                    NumberField(label: "End trim", value: trimBinding(start: false)) { onChanged() }
                }
                HStack {
                    Text("Duration").font(.system(size: 12)).foregroundColor(.white.opacity(0.8)).frame(width: 80, alignment: .leading)
                    Text(String(format: "%.2fs", clip.duration)).font(.system(size: 12, design: .monospaced)).foregroundColor(.white)
                    Spacer()
                    Text(String(format: "of %.2fs", clip.originalDuration)).font(.system(size: 11)).foregroundColor(.white.opacity(0.5))
                }
                }
                
                if isVisual {
                    PanelSection(name: "Transform", canReset: canReset(Self.transformTypes), onReset: { reset(Self.transformTypes) },
                                 diamond: KeyDiamond(mode: sectionKeyMode(Self.transformTypes), enabled: playheadInsideClip) { toggleSectionKeys(Self.transformTypes, name: "Transform") }) {
                    prop("Position X", \.valuePosX, -4000...4000)
                    prop("Position Y", \.valuePosY, -4000...4000)
                    prop("Rotation", \.valueRot, -360...360)
                    prop("Scale X", \.valueScaleX, 0...5)
                    prop("Scale Y", \.valueScaleY, 0...5)
                    Toggle("Uniform scale", isOn: $uniformScale)
                        .font(.system(size: 13)).foregroundColor(.white).tint(Color.mdPrimary)
                    prop("Pivot X", \.valuePivotX, 0...1)
                    prop("Pivot Y", \.valuePivotY, 0...1)
                    Text(L("Handles on the preview"))
                        .font(.system(size: 12)).foregroundColor(.white.opacity(0.7)).frame(maxWidth: .infinity, alignment: .leading)
                    Picker("", selection: Binding(get: { gizmo.mode(for: clip.id) }, set: { gizmo.set($0, for: clip.id) })) {
                        Text(L("Box")).tag(GizmoModeState.Mode.box)
                        Text(L("Perspective")).tag(GizmoModeState.Mode.perspective)
                    }
                    .pickerStyle(.segmented)
                    Text(L("Drag the cross on the preview: scaling and rotation happen around it"))
                        .font(.system(size: 11)).foregroundColor(.white.opacity(0.5)).frame(maxWidth: .infinity, alignment: .leading)
                    }
                    PanelSection(name: "Perspective", canReset: canReset(EditingView.VideoProperties.ValueType.perspective), onReset: { reset(EditingView.VideoProperties.ValueType.perspective) },
                                 diamond: KeyDiamond(mode: sectionKeyMode(EditingView.VideoProperties.ValueType.perspective), enabled: playheadInsideClip) { toggleSectionKeys(EditingView.VideoProperties.ValueType.perspective, name: "Perspective") }) {
                    prop("Top left X", \.valuePerspX0, -1...1)
                    prop("Top left Y", \.valuePerspY0, -1...1)
                    prop("Top right X", \.valuePerspX1, -1...1)
                    prop("Top right Y", \.valuePerspY1, -1...1)
                    prop("Bottom right X", \.valuePerspX2, -1...1)
                    prop("Bottom right Y", \.valuePerspY2, -1...1)
                    prop("Bottom left X", \.valuePerspX3, -1...1)
                    prop("Bottom left Y", \.valuePerspY3, -1...1)
                    
                    }
                    PanelSection(name: "Look", canReset: canReset(Self.lookTypes), onReset: { reset(Self.lookTypes) },
                                 diamond: KeyDiamond(mode: sectionKeyMode(Self.lookTypes), enabled: playheadInsideClip) { toggleSectionKeys(Self.lookTypes, name: "Look") }) {
                    prop("Opacity", \.valueOpacity, 0...1)
                    prop("Saturation", \.valueSaturation, 0...3)
                    prop("Brightness", \.valueBrightness, -10...10)
                    prop("Temperature", \.valueTemperature, 1000...12000)
                    prop("Hue", \.valueHue, -180...180)
                    
                    }
                    PanelSection(name: "Effect") {
                    EditingView.ClipEffectSection(clip: clip, commandManager: commandManager,
                                                  playhead: playhead, frameRate: frameRate, onChanged: onChanged)
                    }
                }
                
                if clip.type == .video || clip.type == .audio {
                    PanelSection(name: "Playback", canReset: canReset([.speed, .volume]), onReset: { reset([.speed, .volume]) }) {
                    prop("Speed", \.valueSpeed, 0.1...5)
                    prop("Volume", \.valueVolume, 0...2)
                    toggle("Mute audio", clip.isMute) { $0.isMute = $1 }
                    if clip.type == .video {
                        // pre-processes a reversed copy of the footage (EditingView+Reverse.swift); shows "Processing 52.6%"
                        EditingView.ReverseRow(clip: clip)
                    }
                    }
                }
                
                PanelSection(name: "Template") {
                    toggle("Lock media for template", clip.isLockedForTemplate) { $0.isLockedForTemplate = $1 }
                }
                
                if isVisual {
                    PanelSection(name: "Animation") {
                    AnimationRow(label: "In", clip: clip, kp: \.inAnimation, direction: .in, commandManager: commandManager,
                                 playhead: playhead, frameRate: frameRate, onChanged: onChanged)
                    AnimationRow(label: "Out", clip: clip, kp: \.outAnimation, direction: .out, commandManager: commandManager,
                                 playhead: playhead, frameRate: frameRate, onChanged: onChanged)
                    Button { showAnimationPacks = true } label: {
                        Label("Animation packs…", systemImage: "square.stack.3d.up")
                            .font(.system(size: 12, weight: .semibold))
                            .foregroundColor(Color.mdPrimary)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    .buttonStyle(.plain)
                    }
                }
                
                // Audio clips animate their volume, so they get the same list: every key with its easing chip.
                if isVisual || clip.type == .audio {
                    PanelSection(name: "Keyframes", title: "\(L("Keyframes")) (\(clip.keyframes.keyframes.count))") {
                        keyframeList
                    }
                }
            }
            .sheet(isPresented: $showAnimationPacks) {
                AnimationPackSheet {
                    registryVersion += 1     // pickers re-read the registry
                    onChanged()              // the preview re-renders with what is installed now
                }
            }
            .background(Color.clear.sheet(item: $easingSheet) { target in
                EditingView.EasingPickerSheet(
                    current: clip.keyframes.keyframes[safe: target.index]?.easing ?? .none,
                    onPick: { setEasing(target.index, $0) }
                )
                .presentationDetents([.medium, .large])
            })
        }
        
        // MARK: Property helpers
        
        private func beginEdit() {
            if propertiesBefore == nil {
                propertiesBefore = clip.videoProperties
                keysBefore = clip.keyframes
                durationBefore = clip.duration
            }
        }
        
        // Speed decides how long the footage is on the timeline: after any edit of the speed (the static value or its keyframes)
        // the clip's length is re-derived (Clip.refitDuration), and undo restores the old length with the old speed.
        private func speedSignature(_ keys: EditingView.AnimatedProperty) -> [String] {
            keys.keyframes.filter { $0.animates(.speed) }.map { "\($0.time)|\($0.value.valueSpeed)|\($0.easing)" }
        }
        
        private func speedChanged(from props: EditingView.VideoProperties, _ keys: EditingView.AnimatedProperty) -> Bool {
            props.valueSpeed != clip.videoProperties.valueSpeed || speedSignature(keys) != speedSignature(clip.keyframes)
        }
        
        /// One undo step for a whole slider drag / field edit: the static values and the keyframes together.
        private func endEdit() {
            guard let beforeProps = propertiesBefore, let beforeKeys = keysBefore else { return }
            let beforeDuration = durationBefore ?? clip.duration
            propertiesBefore = nil
            keysBefore = nil
            durationBefore = nil
            if speedChanged(from: beforeProps, beforeKeys) { clip.refitDuration() }
            let afterProps = clip.videoProperties, afterKeys = clip.keyframes, afterDuration = clip.duration
            guard beforeProps != afterProps || beforeKeys != afterKeys else { return }
            let target = clip
            commandManager.execute(GenericCommand(
                description: "Change properties: \(clip.clipName)",
                undo: { target.videoProperties = beforeProps; target.keyframes = beforeKeys; target.duration = beforeDuration; onChanged() },
                redo: { target.videoProperties = afterProps; target.keyframes = afterKeys; target.duration = afterDuration; onChanged() }
            ))
            onChanged()
        }
        
        // MARK: Per-property keyframes
        //
        // A property with keyframes shows (and edits) its value AT THE PLAYHEAD: typing or dragging adds a
        // keyframe for that property there, or changes the one that is there. A property without keyframes
        // is edited as before. The diamond beside each row turns the property's animation on at the
        // playhead, or takes its keyframe there off (when it was the last one, the property stays at that value).
        
        /// Seconds into the clip the playhead is at, kept inside the clip.
        private var localTime: Float { min(max(playhead - clip.startTime, 0), clip.duration) }
        private var playheadInsideClip: Bool {
            playhead >= clip.startTime - 0.001 && playhead <= clip.startTime + clip.duration + 0.001
        }
        
        private func currentValue(_ type: EditingView.VideoProperties.ValueType,
                                  _ kp: WritableKeyPath<EditingView.VideoProperties, Float>) -> Float {
            clip.keyframes.isAnimated(type)
                ? clip.keyframes.value(for: type, base: clip.videoProperties, clipStartTime: clip.startTime,
                                       at: clip.startTime + localTime)
                : clip.videoProperties[keyPath: kp]
        }
        
        /// A Scale X / Y edit with Uniform scale on: the other axis follows by the same factor (equal when the old value was 0).
        private func writeValue(_ type: EditingView.VideoProperties.ValueType,
                                _ kp: WritableKeyPath<EditingView.VideoProperties, Float>, _ newValue: Float) {
            if uniformScale, type == .scaleX || type == .scaleY {
                let other: EditingView.VideoProperties.ValueType = type == .scaleX ? .scaleY : .scaleX
                let otherKp: WritableKeyPath<EditingView.VideoProperties, Float> = type == .scaleX ? \.valueScaleY : \.valueScaleX
                let oldValue = currentValue(type, kp), oldOther = currentValue(other, otherKp)
                let followed = abs(oldValue) > 1e-6 ? oldOther * (newValue / oldValue) : newValue
                writeSingle(type, kp, newValue)
                writeSingle(other, otherKp, followed)
                return
            }
            // A corner stops where the picture couldn't be drawn any more.
            let corners = EditingView.VideoProperties.ValueType.perspective
            if let i = corners.firstIndex(of: type) {
                let from = corners.map { CGFloat(valueNow($0, keys: clip.keyframes)) }
                var to = from
                to[i] = CGFloat(newValue)
                writeSingle(type, kp, Float(Perspective.limit(from: from, to: to)[i]))
                return
            }
            writeSingle(type, kp, newValue)
        }
        
        private func writeSingle(_ type: EditingView.VideoProperties.ValueType,
                                 _ kp: WritableKeyPath<EditingView.VideoProperties, Float>, _ newValue: Float) {
            if clip.keyframes.isAnimated(type) {
                clip.keyframes.setKey(type, atLocal: localTime, value: newValue, base: clip.videoProperties,
                                      clipStartTime: clip.startTime, frameRate: frameRate)
            } else {
                clip.videoProperties[keyPath: kp] = newValue
            }
        }
        
        private func keyMode(_ type: EditingView.VideoProperties.ValueType) -> KeyDiamond.Mode {
            guard clip.keyframes.isAnimated(type) else { return .off }
            return clip.keyframes.keyframeIndex(atLocal: localTime, animating: type) != nil ? .onKey : .animated
        }
        
        private func toggleKey(_ type: EditingView.VideoProperties.ValueType,
                               _ kp: WritableKeyPath<EditingView.VideoProperties, Float>) {
            guard playheadInsideClip else { return }
            let beforeProps = clip.videoProperties, beforeKeys = clip.keyframes, beforeDuration = clip.duration
            var props = beforeProps, keys = beforeKeys
            if keys.keyframeIndex(atLocal: localTime, animating: type) != nil {
                if let removed = keys.removeKey(type, atLocal: localTime), !keys.isAnimated(type) {
                    props.setValue(removed, type)     // no longer animated: stays where it was
                }
            } else {
                // X / Y pairs (position, scale, pivot) are keyed together while neither of them has any keyframe yet.
                let partner = Self.linkedPartner(type)
                let keyPartner = partner.map { !keys.isAnimated($0) } ?? false
                let partnerValue = partner.map { valueNow($0, keys: keys) }
                keys.setKey(type, atLocal: localTime, value: currentValue(type, kp), base: beforeProps,
                            clipStartTime: clip.startTime, frameRate: frameRate)
                if keyPartner, let partner, let partnerValue {
                    keys.setKey(partner, atLocal: localTime, value: partnerValue, base: beforeProps,
                                clipStartTime: clip.startTime, frameRate: frameRate)
                }
            }
            guard props != beforeProps || keys != beforeKeys else { return }
            clip.videoProperties = props
            clip.keyframes = keys
            if type == .speed { clip.refitDuration() }
            let afterDuration = clip.duration
            let target = clip
            commandManager.execute(GenericCommand(
                description: "Keyframe \(EditingView.VideoProperties.displayName(for: type)): \(clip.clipName)",
                undo: { target.videoProperties = beforeProps; target.keyframes = beforeKeys; target.duration = beforeDuration; onChanged() },
                redo: { target.videoProperties = props; target.keyframes = keys; target.duration = afterDuration; onChanged() }
            ))
            onChanged()
        }
        
        /// Properties back to their defaults, one undo step: a key at the playhead for the animated ones, else the plain value.
        private func reset(_ types: [EditingView.VideoProperties.ValueType]) {
            beginEdit()
            for type in types {
                let value = EditingView.VideoProperties.defaultValue(type)
                if clip.keyframes.isAnimated(type) {
                    // outside the clip there is no place for a key
                    if playheadInsideClip {
                        clip.keyframes.setKey(type, atLocal: localTime, value: value, base: clip.videoProperties,
                                              clipStartTime: clip.startTime, frameRate: frameRate)
                    }
                } else {
                    clip.videoProperties.setValue(value, type)
                }
            }
            endEdit()
        }
        
        private func canReset(_ types: [EditingView.VideoProperties.ValueType]) -> Bool {
            types.contains { type in
                abs(valueNow(type, keys: clip.keyframes) - EditingView.VideoProperties.defaultValue(type)) > 1e-4
                    && (!clip.keyframes.isAnimated(type) || playheadInsideClip)
            }
        }
        
        /// The reset beside one property. With Uniform scale on, both axes go back together.
        @ViewBuilder
        private func resetButton(_ type: EditingView.VideoProperties.ValueType?) -> some View {
            if let type {
                let types: [EditingView.VideoProperties.ValueType] = uniformScale && (type == .scaleX || type == .scaleY) ? [.scaleX, .scaleY] : [type]
                ResetButton(enabled: canReset(types)) { reset(types) }
            }
        }
        
        // MARK: Linked pairs and sections
        
        /// The other half of a linked X / Y pair, or nil (the same pairs on every platform).
        static func linkedPartner(_ type: EditingView.VideoProperties.ValueType) -> EditingView.VideoProperties.ValueType? {
            switch type {
            case .posX: return .posY
            case .posY: return .posX
            case .scaleX: return .scaleY
            case .scaleY: return .scaleX
            case .pivotX: return .pivotY
            case .pivotY: return .pivotX
            case .perspX0: return .perspY0
            case .perspY0: return .perspX0
            case .perspX1: return .perspY1
            case .perspY1: return .perspX1
            case .perspX2: return .perspY2
            case .perspY2: return .perspX2
            case .perspX3: return .perspY3
            case .perspY3: return .perspX3
            default: return nil
            }
        }
        
        static let transformTypes: [EditingView.VideoProperties.ValueType] = [.posX, .posY, .rot, .scaleX, .scaleY, .pivotX, .pivotY]
        static let lookTypes: [EditingView.VideoProperties.ValueType] = [.opacity, .saturation, .brightness, .temperature, .hue]
        
        /// A property's value at the playhead, through `keys`.
        private func valueNow(_ type: EditingView.VideoProperties.ValueType, keys: EditingView.AnimatedProperty) -> Float {
            keys.isAnimated(type)
                ? keys.value(for: type, base: clip.videoProperties, clipStartTime: clip.startTime, at: clip.startTime + localTime)
                : clip.videoProperties.value(type)
        }
        
        /// Filled = every property of the section has a key at the playhead, half = some are animated.
        private func sectionKeyMode(_ types: [EditingView.VideoProperties.ValueType]) -> KeyDiamond.Mode {
            var any = false, all = true
            for t in types {
                if clip.keyframes.isAnimated(t) { any = true }
                if clip.keyframes.keyframeIndex(atLocal: localTime, animating: t) == nil { all = false }
            }
            if all { return .onKey }
            return any ? .animated : .off
        }
        
        /// The section diamond: every property has a key at the playhead -> take them all off; otherwise key the ones that lack one.
        private func toggleSectionKeys(_ types: [EditingView.VideoProperties.ValueType], name: String) {
            guard playheadInsideClip else { return }
            let beforeProps = clip.videoProperties, beforeKeys = clip.keyframes, beforeDuration = clip.duration
            var props = beforeProps, keys = beforeKeys
            let all = types.allSatisfy { keys.keyframeIndex(atLocal: localTime, animating: $0) != nil }
            if all {
                for t in types {
                    if let removed = keys.removeKey(t, atLocal: localTime), !keys.isAnimated(t) { props.setValue(removed, t) }
                }
            } else {
                let values = types.map { valueNow($0, keys: beforeKeys) }
                for (t, v) in zip(types, values) where keys.keyframeIndex(atLocal: localTime, animating: t) == nil {
                    keys.setKey(t, atLocal: localTime, value: v, base: beforeProps, clipStartTime: clip.startTime, frameRate: frameRate)
                }
            }
            guard props != beforeProps || keys != beforeKeys else { return }
            clip.videoProperties = props
            clip.keyframes = keys
            let afterDuration = clip.duration
            let target = clip
            commandManager.execute(GenericCommand(
                description: "Keyframe \(name): \(clip.clipName)",
                undo: { target.videoProperties = beforeProps; target.keyframes = beforeKeys; target.duration = beforeDuration; onChanged() },
                redo: { target.videoProperties = props; target.keyframes = keys; target.duration = afterDuration; onChanged() }
            ))
            onChanged()
        }
        
        /// A property row with its keyframe diamond.
        @ViewBuilder
        private func keyedRow<Content: View>(_ type: EditingView.VideoProperties.ValueType?,
                                             _ kp: WritableKeyPath<EditingView.VideoProperties, Float>,
                                             @ViewBuilder _ content: () -> Content) -> some View {
            HStack(spacing: 4) {
                content()
                resetButton(type)
                if let type {
                    KeyDiamond(mode: keyMode(type), enabled: playheadInsideClip) { toggleKey(type, kp) }
                }
            }
        }
        
        private func binding(_ type: EditingView.VideoProperties.ValueType,
                              _ kp: WritableKeyPath<EditingView.VideoProperties, Float>) -> Binding<Float> {
            Binding(get: { currentValue(type, kp) }, set: { writeValue(type, kp, $0) })
        }
        
        /// Simple mode: a slider over `range`. Advanced mode: a text box.
        @ViewBuilder
        private func prop(_ label: String, _ kp: WritableKeyPath<EditingView.VideoProperties, Float>,
                          _ range: ClosedRange<Float>) -> some View {
            if advanced { field(label, kp) } else { slider(label, kp, range) }
        }
        
        private func field(_ label: String, _ kp: WritableKeyPath<EditingView.VideoProperties, Float>) -> some View {
            let type = EditingView.VideoProperties.channel(for: kp)
            return keyedRow(type, kp) {
                NumberField(label: label, value: Binding(
                    get: { type.map { currentValue($0, kp) } ?? clip.videoProperties[keyPath: kp] },
                    set: { newValue in
                        beginEdit()
                        if let type { writeValue(type, kp, newValue) } else { clip.videoProperties[keyPath: kp] = newValue }
                    }
                )) { endEdit() }
            }
        }
        
        private func slider(_ label: String, _ kp: WritableKeyPath<EditingView.VideoProperties, Float>,
                            _ range: ClosedRange<Float>) -> some View {
            let type = EditingView.VideoProperties.channel(for: kp)
            return keyedRow(type, kp) {
                PropertySlider(
                    label: label,
                    value: Binding(
                        get: { type.map { currentValue($0, kp) } ?? clip.videoProperties[keyPath: kp] },
                        set: { newValue in
                            if let type { writeValue(type, kp, newValue) } else { clip.videoProperties[keyPath: kp] = newValue }
                        }),
                    range: range,
                    onEditingBegan: beginEdit, onEditingEnded: endEdit)
            }
        }
        
        private func trimBinding(start: Bool) -> Binding<Float> {
            Binding(
                get: { start ? clip.startClipTrim : clip.endClipTrim },
                set: { newValue in
                    let maxTrim = max(0, clip.originalDuration - (start ? clip.endClipTrim : clip.startClipTrim) - EditingView.minimumKeyframeSpacing)
                    let clamped = min(max(0, newValue), maxTrim)
                    let oldStart = clip.startClipTrim, oldEnd = clip.endClipTrim, oldDur = clip.duration
                    if start { clip.setStartClipTrim(clamped) } else { clip.setEndClipTrim(clamped) }
                    let newStart = clip.startClipTrim, newEnd = clip.endClipTrim, newDur = clip.duration
                    let target = clip
                    // Execute pushes onto the undo stack; state is already applied so redo just re-applies it.
                    commandManager.execute(GenericCommand(
                        description: "Trim: \(clip.clipName)",
                        undo: { target.startClipTrim = oldStart; target.endClipTrim = oldEnd; target.duration = oldDur; onChanged() },
                        redo: { target.startClipTrim = newStart; target.endClipTrim = newEnd; target.duration = newDur; onChanged() }
                    ))
                }
            )
        }
        
        private func toggle(_ label: String, _ current: Bool, _ apply: @escaping (EditingView.Clip, Bool) -> Void) -> some View {
            Toggle(LocalizedStringKey(label), isOn: Binding(
                get: { current },
                set: { newValue in
                    let target = clip
                    commandManager.execute(GenericCommand(
                        description: "\(label): \(clip.clipName)",
                        undo: { apply(target, current); onChanged() },
                        redo: { apply(target, newValue); onChanged() }
                    ))
                }
            ))
            .font(.system(size: 13))
            .foregroundColor(.white)
            .tint(Color.mdPrimary)
        }
        
        /// One animation row (Android: AnimationPicker): a type menu + a duration field for one direction.
        /// The choices come from the ClipAnimationLoader registry ("None" plus every installed animation
        /// of this direction) and show each animation's display name while storing its id in
        /// `AnimationClip.type`. Picking a real animation by hand also fills the duration with that
        /// animation's own default; showing a clip never does. A saved id that isn't installed stays
        /// selectable (and is kept) as "<id> (not installed)".
        private func animationRow(_ label: String,
                                  _ kp: ReferenceWritableKeyPath<EditingView.Clip, EditingView.AnimationClip>,
                                  _ direction: ClipAnimation.Direction) -> some View {
            _ = registryVersion      // re-read the registry after packs change
            ClipAnimationStore.loadAll()
            let current = clip[keyPath: kp].type
            let installed = ClipAnimationLoader.list(direction)
            let isNone = current.isEmpty || current == "none"
            let currentName = isNone ? "None"
                : (installed.first(where: { $0.id == current })?.name ?? "\(current) (not installed)")
            
            return HStack {
                Text("\(label) animation").font(.system(size: 12)).foregroundColor(.white.opacity(0.8))
                    .frame(width: 80, alignment: .leading)
                Menu {
                    Button("None") { setAnimation(kp, id: "none") }
                    ForEach(installed, id: \.id) { animation in
                        Button(animation.name) { setAnimation(kp, id: animation.id) }
                    }
                    if !isNone, !installed.contains(where: { $0.id == current }) {
                        Button("\(current) (not installed)") { setAnimation(kp, id: current) }
                    }
                } label: {
                    HStack {
                        Text(L(currentName))
                            .font(.system(size: 13))
                            .foregroundColor(.white)
                            .lineLimit(1)
                        Spacer(minLength: 4)
                        Image(systemName: "chevron.up.chevron.down")
                            .font(.system(size: 10))
                            .foregroundColor(.white.opacity(0.6))
                    }
                    .padding(.horizontal, 8)
                    .padding(.vertical, 7)
                    .background(Color.white.opacity(0.08))
                    .cornerRadius(6)
                }
                NumberField(label: "", value: Binding(
                    get: { clip[keyPath: kp].duration },
                    set: { clip[keyPath: kp].duration = max(0, $0) }
                )) { onChanged() }
                .frame(width: 64)
            }
        }
        
        private func setAnimation(_ kp: ReferenceWritableKeyPath<EditingView.Clip, EditingView.AnimationClip>, id: String) {
            guard clip[keyPath: kp].type != id else { return }
            clip[keyPath: kp].type = id
            if let animation = ClipAnimationLoader.get(id) {
                clip[keyPath: kp].duration = animation.defaultDuration
            }
            onChanged()
        }
        
        // MARK: Keyframes
        
        @ViewBuilder private var keyframeList: some View {
            if clip.keyframes.keyframes.isEmpty {
                Text("No keyframes. Tap the diamond beside a property to animate just that property, or use the Keyframe button in the toolbar to key everything at the playhead.")
                    .font(.system(size: 11)).foregroundColor(.white.opacity(0.5))
                    .frame(maxWidth: .infinity, alignment: .leading)
            } else {
                // One outside the clip (trimmed, or pasted from a longer clip) isn't listed.
                ForEach(clip.keyframes.keyframes.enumerated().filter { KeyframeCut.inside($0.element.time, clip) }, id: \.offset) { index, key in
                    HStack {
                        Image(systemName: "diamond.fill").font(.system(size: 9)).foregroundColor(.white)
                        Text(String(format: "%.2fs", key.time))
                            .font(.system(size: 12, design: .monospaced)).foregroundColor(.white)
                            .frame(width: 60, alignment: .leading)
                        Text(key.channelSummary)
                            .font(.system(size: 10)).foregroundColor(.white.opacity(0.55))
                            .lineLimit(2)
                            .frame(maxWidth: 84, alignment: .leading)
                        EditingView.EasingChip(easing: key.easing) {
                            easingSheet = EditingView.EasingSheetTarget(index: index)
                        }
                        Spacer()
                        Button(role: .destructive) { deleteKeyframe(index) } label: {
                            Image(systemName: "trash").font(.system(size: 13))
                        }
                    }
                }
                Button("Clear all keyframes", role: .destructive) { clearAll() }
                    .font(.system(size: 12))
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
        
        private func setEasing(_ index: Int, _ easing: EditingView.EasingType) {
            guard clip.keyframes.keyframes.indices.contains(index) else { return }
            let old = clip.keyframes.keyframes[index].easing
            guard old != easing else { return }
            let target = clip
            let beforeDuration = clip.duration
            let isSpeedKey = clip.keyframes.keyframes[index].animates(.speed)
            clip.keyframes.keyframes[index].easing = easing
            if isSpeedKey { clip.refitDuration() }
            let afterDuration = clip.duration
            commandManager.execute(GenericCommand(
                description: "Easing: \(clip.clipName)",
                undo: { if target.keyframes.keyframes.indices.contains(index) { target.keyframes.keyframes[index].easing = old }; target.duration = beforeDuration; onChanged() },
                redo: { if target.keyframes.keyframes.indices.contains(index) { target.keyframes.keyframes[index].easing = easing }; target.duration = afterDuration; onChanged() }
            ))
            onChanged()
        }
        
        private func deleteKeyframe(_ index: Int) {
            guard clip.keyframes.keyframes.indices.contains(index) else { return }
            let beforeKeys = clip.keyframes, beforeProps = clip.videoProperties, beforeDuration = clip.duration
            var afterKeys = beforeKeys
            let removed = afterKeys.keyframes.remove(at: index)
            // A property that loses its last keyframe stays at the value that keyframe gave it.
            var afterProps = beforeProps
            // A chroma slider's plain value lives in the clip's chroma key (EditingView+ChromaKey.swift), not in the properties.
            let beforeChroma = clip.chromaKeys
            var afterChroma = beforeChroma
            for type in removed.channelList where !afterKeys.isAnimated(type) {
                if let key = type.chromaKey, let param = type.chromaParam, afterChroma.indices.contains(key) {
                    afterChroma[key].set(param, removed.value.value(type))
                } else {
                    afterProps.setValue(removed.value.value(type), type)
                }
            }
            clip.keyframes = afterKeys
            clip.videoProperties = afterProps
            clip.chromaKeys = afterChroma
            if removed.animates(.speed) { clip.refitDuration() }
            let afterDuration = clip.duration
            let target = clip
            commandManager.execute(GenericCommand(description: "Remove keyframe: \(clip.clipName)",
                undo: { target.keyframes = beforeKeys; target.videoProperties = beforeProps; target.chromaKeys = beforeChroma; target.duration = beforeDuration; onChanged() },
                redo: { target.keyframes = afterKeys; target.videoProperties = afterProps; target.chromaKeys = afterChroma; target.duration = afterDuration; onChanged() }))
            onChanged()
        }
        
        private func clearAll() {
            let before = clip.keyframes, beforeDuration = clip.duration
            let hadSpeed = before.isAnimated(.speed)
            clip.keyframes = EditingView.AnimatedProperty()
            if hadSpeed { clip.refitDuration() }
            let afterDuration = clip.duration
            let target = clip
            commandManager.execute(GenericCommand(description: "Clear keyframes: \(clip.clipName)",
                undo: { target.keyframes = before; target.duration = beforeDuration; onChanged() },
                redo: { target.keyframes = EditingView.AnimatedProperty(); target.duration = afterDuration; onChanged() }))
        }
    }
}

// MARK: - Keyframe diamond

extension EditingView {
    /// The button beside a property: hollow = not animated, half = animated but no keyframe at the
    /// playhead, filled = a keyframe of this property sits at the playhead.
    struct KeyDiamond: View {
        enum Mode { case off, animated, onKey }
        let mode: Mode
        let enabled: Bool
        let action: () -> Void
        
        var body: some View {
            Button(action: action) {
                Image(systemName: mode == .onKey ? "diamond.fill" : (mode == .animated ? "diamond.lefthalf.filled" : "diamond"))
                    .font(.system(size: 13))
                    .foregroundColor(mode == .off ? Color.white.opacity(0.5) : Color.mdPrimary)
                    .frame(width: 30, height: 30)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .disabled(!enabled)
            .opacity(enabled ? 1 : 0.3)
        }
    }
}

// MARK: - Small helpers

extension EditingView.EasingType {
    /// "EASE_IN_OUT_SINE" -> "Ease In Out Sine"
    var displayName: String {
        rawValue.split(separator: "_").map { $0.prefix(1).uppercased() + $0.dropFirst().lowercased() }.joined(separator: " ")
    }
}

extension Array {
    subscript(safe index: Int) -> Element? { indices.contains(index) ? self[index] : nil }
}
