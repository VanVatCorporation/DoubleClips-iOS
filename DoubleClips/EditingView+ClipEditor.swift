import SwiftUI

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
            .onAppear { text = Self.format(value) }
            .onChange(of: value) { newValue in if !focused { text = Self.format(newValue) } }
        }
        
        private func commit() {
            if let parsed = Float(text.trimmingCharacters(in: .whitespaces)), parsed != value {
                value = parsed
                onCommit()
            }
            text = Self.format(value)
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
        var onEditingBegan: () -> Void = {}
        var onEditingEnded: () -> Void = {}
        
        var body: some View {
            HStack {
                Text(LocalizedStringKey(label))
                    .font(.system(size: 12))
                    .foregroundColor(.white.opacity(0.8))
                    .frame(width: 80, alignment: .leading)
                
                Slider(
                    value: Binding(get: { Double(value) }, set: { value = Float($0) }),
                    in: Double(range.lowerBound)...Double(range.upperBound),
                    onEditingChanged: { editing in editing ? onEditingBegan() : onEditingEnded() }
                )
                .accentColor(Color.mdPrimary)
                
                Text(String(format: "%.2f", value))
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
    
    // MARK: Formulas (Advanced editing, experimental)
    
    /// One f(x) line per property. A formula replaces the property's value; empty = none. While Advanced editing is off the lines are
    /// read-only and marked "script disabled": the formulas stay stored but unused.
    struct FormulasSection: View {
        @ObservedObject var clip: EditingView.Clip
        let commandManager: CommandManager
        let onChanged: () -> Void
        
        @State private var drafts: [String: String] = [:]
        @State private var errors: [String: String] = [:]
        
        private static let baseRows: [(key: String, label: String)] = [
            ("PosX", "Position X"), ("PosY", "Position Y"), ("ScaleX", "Scale X"),
            ("ScaleY", "Scale Y"), ("Rot", "Rotation"), ("Opacity", "Opacity")]
        /// A text clip also has a formula for its text.
        private var rows: [(key: String, label: String)] {
            clip.type == .text ? Self.baseRows + [(Formulas.text, "Text")] : Self.baseRows
        }
        @State private var shareScript: ScriptShareItem?
        private struct ScriptShareItem: Identifiable { let id = UUID(); let url: URL }
        
        var body: some View {
            let on = Formulas.enabled
            VStack(alignment: .leading, spacing: 6) {
                Text(L(on ? "A formula replaces the property's value. Variables: time, frame, duration, progress, fps, value. Example: 100 * sin(time * 3)"
                          : "script disabled: Advanced editing is off in Settings, so these formulas are not used and each property keeps its plain value."))
                    .font(.system(size: 11)).foregroundColor(.white.opacity(0.6))
                ForEach(rows, id: \.key) { row in
                    VStack(alignment: .leading, spacing: 2) {
                        HStack {
                            Text("f(x)").font(.system(size: 11, weight: .bold)).foregroundColor(Color.mdPrimary).frame(width: 34, alignment: .leading)
                            Text(L(row.label)).font(.system(size: 12)).foregroundColor(.white.opacity(0.8))
                        }
                        TextField(L("formula, e.g. 100 * sin(time * 3)"), text: binding(row.key))
                            .textFieldStyle(.roundedBorder)
                            .font(.system(size: 13, design: .monospaced))
                            .autocorrectionDisabled(true)
                            .textInputAutocapitalization(.never)
                            .disabled(!on)
                            .onSubmit { commit(row.key) }
                        if let e = errors[row.key] {
                            Text(e).font(.system(size: 10)).foregroundColor(.red)
                        }
                    }
                }
                if on && Formulas.hasAny(clip.formulas) {
                    Button { exportScript() } label: {
                        Label(L("Save formulas as a script…"), systemImage: "square.and.arrow.up")
                            .font(.system(size: 12, weight: .semibold)).foregroundColor(Color.mdPrimary)
                    }.buttonStyle(.plain)
                }
            }
            .sheet(item: $shareScript) { ActivitySheet(url: $0.url) }
            .onAppear {
                for r in rows { drafts[r.key] = Formulas.get(clip.formulas, r.key) ?? "" }
            }
        }
        
        /// Saves the clip's formulas as a script file and opens the share sheet (post it as a Script from Assets).
        private func exportScript() {
            guard let data = ScriptAsset.json(name: clip.clipName, formulas: clip.formulas) else { return }
            let url = FileManager.default.temporaryDirectory.appendingPathComponent("script.json")
            do { try data.write(to: url, options: .atomic); shareScript = ScriptShareItem(url: url) } catch { }
        }
        
        private func binding(_ key: String) -> Binding<String> {
            Binding(get: { drafts[key] ?? "" }, set: { drafts[key] = $0 })
        }
        
        private func commit(_ key: String) {
            let text = (drafts[key] ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            let before = Formulas.get(clip.formulas, key)
            if text == (before ?? "") { errors[key] = nil; return }
            if let problem = Formulas.check(key: key, source: text, startTime: clip.startTime, duration: clip.duration) {
                errors[key] = problem            // an invalid formula is not stored
                return
            }
            errors[key] = nil
            let oldMap = clip.formulas
            var newMap = clip.formulas
            Formulas.set(&newMap, key, text)
            commandManager.execute(ClipPropertyCommand<[String: String]?>(
                clip: clip, propertyName: "\(key) formula", oldValue: oldMap, newValue: newMap,
                setter: { c, v in c.formulas = v }))
            onChanged()
        }
    }
    
    // MARK: Section header
    
    private struct SectionTitle: View {
        let text: String
        var body: some View {
            Text(L(text).uppercased())
                .font(.system(size: 11, weight: .bold))
                .foregroundColor(Color.mdPrimary)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.top, 6)
        }
    }
    
    // MARK: - Clip properties editor
    
    struct ClipPropertiesEditor: View {
        @ObservedObject var clip: EditingView.Clip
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
        
        private var isVisual: Bool { clip.type == .video || clip.type == .image || clip.type == .text }
        private var hasAudio: Bool { clip.type == .video || clip.type == .audio }
        
        var body: some View {
            VStack(spacing: 12) {
                
                SectionTitle(text: "Clip")
                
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
                
                if isVisual {
                    SectionTitle(text: "Transform")
                    field("Position X", \.valuePosX)
                    field("Position Y", \.valuePosY)
                    field("Rotation", \.valueRot)
                    field("Scale X", \.valueScaleX)
                    field("Scale Y", \.valueScaleY)
                    field("Pivot X", \.valuePivotX)
                    field("Pivot Y", \.valuePivotY)
                    
                    SectionTitle(text: "Look")
                    slider("Opacity", \.valueOpacity, 0...1, reset: 1)
                    slider("Saturation", \.valueSaturation, 0...3, reset: 1)
                    slider("Brightness", \.valueBrightness, -10...10, reset: 0)
                    slider("Temperature", \.valueTemperature, 1000...12000, reset: 6500)
                    field("Hue", \.valueHue)
                    
                    SectionTitle(text: "Effect")
                    EditingView.ClipEffectSection(clip: clip, commandManager: commandManager,
                                                  playhead: playhead, frameRate: frameRate, onChanged: onChanged)
                }
                
                // Advanced editing (experimental): formulas for the main properties. Hidden unless the setting is on (or the clip has some).
                if isVisual && (Formulas.enabled || Formulas.hasAny(clip.formulas)) {
                    SectionTitle(text: "Formulas (Experimental)")
                    EditingView.FormulasSection(clip: clip, commandManager: commandManager, onChanged: onChanged)
                }
                
                if clip.type == .video || clip.type == .audio {
                    SectionTitle(text: "Playback")
                    slider("Speed", \.valueSpeed, 0.1...4, reset: 1)
                    slider("Volume", \.valueVolume, 0...2, reset: 1)
                    toggle("Mute audio", clip.isMute) { $0.isMute = $1 }
                    if clip.type == .video {
                        // pre-processes a reversed copy of the footage (EditingView+Reverse.swift); shows "Processing 52.6%"
                        EditingView.ReverseRow(clip: clip)
                    }
                }
                
                SectionTitle(text: "Template")
                toggle("Lock media for template", clip.isLockedForTemplate) { $0.isLockedForTemplate = $1 }
                
                if isVisual {
                    SectionTitle(text: "Animation")
                    animationRow("In", \.inAnimation, .in)
                    animationRow("Out", \.outAnimation, .out)
                    Button { showAnimationPacks = true } label: {
                        Label("Animation packs…", systemImage: "square.stack.3d.up")
                            .font(.system(size: 12, weight: .semibold))
                            .foregroundColor(Color.mdPrimary)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    .buttonStyle(.plain)
                }
                
                // Audio clips animate their volume, so they get the same list: every key with its easing chip.
                if isVisual || clip.type == .audio {
                    SectionTitle(text: "Keyframes (\(clip.keyframes.keyframes.count))")
                    keyframeList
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
        
        private func writeValue(_ type: EditingView.VideoProperties.ValueType,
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
                keys.setKey(type, atLocal: localTime, value: currentValue(type, kp), base: beforeProps,
                            clipStartTime: clip.startTime, frameRate: frameRate)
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
        
        /// A property row with its keyframe diamond.
        @ViewBuilder
        private func keyedRow<Content: View>(_ type: EditingView.VideoProperties.ValueType?,
                                             _ kp: WritableKeyPath<EditingView.VideoProperties, Float>,
                                             @ViewBuilder _ content: () -> Content) -> some View {
            HStack(spacing: 4) {
                content()
                if let type {
                    KeyDiamond(mode: keyMode(type), enabled: playheadInsideClip) { toggleKey(type, kp) }
                }
            }
        }
        
        private func binding(_ type: EditingView.VideoProperties.ValueType,
                              _ kp: WritableKeyPath<EditingView.VideoProperties, Float>) -> Binding<Float> {
            Binding(get: { currentValue(type, kp) }, set: { writeValue(type, kp, $0) })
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
                            _ range: ClosedRange<Float>, reset: Float) -> some View {
            let type = EditingView.VideoProperties.channel(for: kp)
            return keyedRow(type, kp) {
                PropertySlider(
                    label: label,
                    value: Binding(
                        get: { type.map { currentValue($0, kp) } ?? clip.videoProperties[keyPath: kp] },
                        set: { newValue in
                            if let type { writeValue(type, kp, newValue) } else { clip.videoProperties[keyPath: kp] = newValue }
                        }),
                    range: range, resetTo: reset,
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
                ForEach(Array(clip.keyframes.keyframes.enumerated()), id: \.offset) { index, key in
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
