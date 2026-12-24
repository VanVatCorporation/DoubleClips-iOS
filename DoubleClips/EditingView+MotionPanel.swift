import SwiftUI
import Combine

// MARK: - Motion panel (toolbar "Motion", ported from the desktop's Motion tab)
//
//  - Smooth slow-mo: frame blending or optical flow, and the frame rate the clip's in-between frames are made at (typed, any positive number). When it is above the
//    project's frame rate the extra frames can't be shown: the panel says so.
//  - Motion blur: Blur and Blend (0...100, each with the keyframe diamond like every other slider: the `motionBlur` / `motionBlend`
//    channels), the streak Direction, and Speed: how many times the blur is applied (typed, 1 or more).
//
// Every change is ONE undo step that puts back the clip's two switches, its plain slider values and its keyframes. While a ruler is
// dragged the preview follows live through `LiveOverrides` (the sliders are ordinary properties, so no rebuild is needed); the
// switches, Direction, Speed and the frame rate rebuild the player item, because they change which footage the composition carries.

extension EditingView {
    
    final class MotionEditState: ObservableObject {
        static let shared = MotionEditState()
        /// Bumped on every live change so the panel's numbers follow.
        @Published var tick = 0
    }
    
    struct MotionPanel: View, DragPanel {
        @ObservedObject var clip: Clip
        var peers: [Clip] = []
        let commandManager: CommandManager
        let playhead: Float
        let frameRate: Int
        let onChanged: () -> Void
        @ObservedObject private var state = MotionEditState.shared
        @State private var dragBefore: Snap?
        @State var moved: ((MotionPanel) -> Void)?
        @State private var fpsText = ""
        @State private var passesText = ""
        @FocusState private var fpsFocused: Bool
        @FocusState private var passesFocused: Bool
        
        /// What one undo step puts back.
        private struct Snap: Equatable {
            var properties: VideoProperties
            var keys: AnimatedProperty
            var flow: ClipOpticalFlow?
            var blur: ClipMotionBlur?
            
            func restore(_ clip: Clip) {
                clip.videoProperties = properties
                clip.keyframes = keys
                clip.opticalFlow = flow
                clip.motionBlur = blur
            }
        }
        
        private var localTime: Float { min(max(playhead - clip.startTime, 0), clip.duration) }
        private var playheadInsideClip: Bool {
            playhead >= clip.startTime - 0.001 && playhead <= clip.startTime + clip.duration + 0.001
        }
        
        var body: some View {
            VStack(alignment: .leading, spacing: 16) {
                opticalFlowBlock
                Divider().background(Color.white.opacity(0.15))
                motionBlurBlock
            }
            .onAppear { syncTexts() }
            .onChange(of: fpsShown) { _, _ in if !fpsFocused { fpsText = fpsShown } }
            .onChange(of: passesShown) { _, _ in if !passesFocused { passesText = passesShown } }
            .onDisappear { commitFPS(); commitPasses(); release("Motion blur") }
            .toolbar {
                // The number pads have no Return key: Done closes the keyboard, which applies the typed number.
                ToolbarItemGroup(placement: .keyboard) {
                    Spacer()
                    Button(L("Done")) { fpsFocused = false; passesFocused = false }
                }
            }
        }
        
        private func syncTexts() {
            fpsText = fpsShown
            passesText = passesShown
        }
        
        private var fpsShown: String {
            mixed { $0.clip.hasOpticalFlow ? $0.clip.opticalFlow?.effectiveFPS : nil } ? "-"
                : ClipOpticalFlow.format(clip.opticalFlow?.effectiveFPS ?? ClipOpticalFlow.defaultFPS)
        }
        
        private var passesShown: String {
            mixed { $0.clip.hasMotionBlur ? $0.clip.motionBlur?.effectivePasses : nil } ? "-" : String(clip.motionBlur?.effectivePasses ?? 1)
        }
        
        // MARK: Optical flow
        
        private var opticalFlowBlock: some View {
            VStack(alignment: .leading, spacing: 10) {
                header("Smooth slow-mo", on: everyone.allSatisfy(\.clip.hasOpticalFlow)) { on in each("Smooth slow-mo") { $0.setOpticalFlow(on) } }
                if let flow = clip.opticalFlow, flow.enabled {
                    ChoiceRow(title: "Method", choices: ClipOpticalFlow.Method.allCases, name: \.title,
                              picked: mixed { $0.clip.hasOpticalFlow ? $0.clip.opticalFlow?.method : nil } ? nil : flow.method) { method in
                        each("Smooth slow-mo") { p in if p.clip.hasOpticalFlow { p.change("Change Smooth Slow-mo Method") { $0.flow?.method = method } } }
                    }
                    if flow.method == .glitch {
                        ChoiceRow(title: "Search", choices: ClipOpticalFlow.Search.allCases, name: \.title,
                                  picked: mixed { $0.clip.hasOpticalFlow ? $0.clip.opticalFlow?.searchMethod : nil } ? nil : flow.searchMethod) { search in
                            each("Smooth slow-mo") { p in if p.clip.hasOpticalFlow { p.change("Change Glitch Morph Search") { $0.flow?.searchMethod = search } } }
                        }
                        ChoiceRow(title: "Blocks", choices: ClipOpticalFlow.Blocks.allCases, name: \.title,
                                  picked: mixed { $0.clip.hasOpticalFlow ? $0.clip.opticalFlow?.blocks : nil } ? nil : flow.blocks) { blocks in
                            each("Smooth slow-mo") { p in if p.clip.hasOpticalFlow { p.change("Change Glitch Morph Blocks") { $0.flow?.blocks = blocks } } }
                        }
                        if flow.blocks == .inPlace {
                            ChoiceRow(title: "Block edges", choices: ClipOpticalFlow.Edges.allCases, name: \.title,
                                      picked: mixed { $0.clip.hasOpticalFlow ? $0.clip.opticalFlow?.edges : nil } ? nil : flow.edges) { edges in
                                each("Smooth slow-mo") { p in if p.clip.opticalFlow?.blocks == .inPlace { p.change("Change Glitch Morph Block Edges") { $0.flow?.edges = edges } } }
                            }
                        }
                    }
                    HStack {
                        Text(L("Frame rate (fps)")).font(.system(size: 12)).foregroundColor(.white.opacity(0.8))
                        Spacer()
                        TextField("", text: $fpsText)
                            .focused($fpsFocused)
                            .keyboardType(.decimalPad)
                            .multilineTextAlignment(.trailing)
                            .font(.system(size: 14, design: .monospaced))
                            .foregroundColor(.white)
                            .frame(width: 80)
                            .padding(6)
                            .background(Color.white.opacity(0.1)).cornerRadius(6)
                            .onChange(of: fpsFocused) { _, focused in if !focused { commitFPS() } }
                    }
                    if flow.effectiveFPS > Float(frameRate) + 0.001 {
                        Text(Lf("The project plays at %d fps, so frames above that rate are not shown. Raise the project's frame rate in the project settings.", Int32(frameRate)))
                            .font(.system(size: 11)).foregroundColor(.orange)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    note(L(flow.method == .glitch && flow.blocks == .inPlace ? "Blocks stay in place and fill with what looks alike on opposite sides of them in the two frames, also over a cut. Slow the clip down a lot to see it."
                           : flow.method == .glitch ? "Blocks of one frame are dragged to whatever looks alike in the next, also over a cut, so pictures melt into each other. Slow the clip down a lot to see it."
                           : flow.method == .blend ? "Each new frame is a mix of the two nearest frames: quick to make, a little soft. Slow the clip down to see it."
                           : "Frames are made by following how things move between two source frames. Slow the clip down to see it."))
                } else {
                    note(L("Makes smooth in-between frames when the clip is slowed down."))
                }
            }
        }
        
        private func setOpticalFlow(_ on: Bool) {
            guard on != clip.hasOpticalFlow else { return }
            change(on ? "Switch On Smooth Slow-mo" : "Switch Off Smooth Slow-mo") { s in
                if s.flow == nil { s.flow = ClipOpticalFlow() }
                s.flow?.enabled = on
            }
        }
        
        private func commitFPS() {
            let typed = Float(fpsText.replacingOccurrences(of: ",", with: ".").trimmingCharacters(in: .whitespaces))
            defer { syncTexts() }       // not a usable rate: shows what is kept
            guard let typed, typed.isFinite, typed > 0, fpsText != fpsShown else { return }
            each("Smooth slow-mo") { p in
                guard p.clip.hasOpticalFlow, let live = p.clip.opticalFlow, abs(typed - live.effectiveFPS) > 1e-4 else { return }
                p.change("Change Smooth Slow-mo Frame Rate") { $0.flow?.fps = typed }
            }
        }
        
        // MARK: Motion blur
        
        private var motionBlurBlock: some View {
            VStack(alignment: .leading, spacing: 12) {
                header("Motion blur", on: everyone.allSatisfy(\.clip.hasMotionBlur)) { on in each("Motion blur") { $0.setMotionBlur(on) } }
                if let blur = clip.motionBlur, blur.enabled {
                    sliderRow("Blur", .motionBlur)
                    sliderRow("Blend", .motionBlend)
                    
                    HStack {
                        Text(L("Direction")).font(.system(size: 12)).foregroundColor(.white.opacity(0.8))
                        Spacer()
                        Picker("", selection: Binding<ClipMotionBlur.Direction?>(
                            get: { mixed { $0.clip.hasMotionBlur ? $0.clip.motionBlur?.directionValue : nil } ? nil : blur.directionValue },
                            set: { picked in if let picked { each("Motion blur") { $0.setDirection(picked) } } })) {
                            ForEach(ClipMotionBlur.Direction.allCases, id: \.self) { Text(L($0.title)).tag(Optional($0)) }
                        }
                        .pickerStyle(.segmented)
                        .environment(\.colorScheme, .dark)     // the panel is always dark: light labels
                        .frame(maxWidth: 230)
                    }
                    
                    HStack {
                        Text(L("Speed (times)")).font(.system(size: 12)).foregroundColor(.white.opacity(0.8))
                        Spacer()
                        TextField("", text: $passesText)
                            .focused($passesFocused)
                            .keyboardType(.numberPad)
                            .multilineTextAlignment(.trailing)
                            .font(.system(size: 14, design: .monospaced))
                            .foregroundColor(.white)
                            .frame(width: 70)
                            .padding(6)
                            .background(Color.white.opacity(0.1)).cornerRadius(6)
                            .onChange(of: passesFocused) { _, focused in if !focused { commitPasses() } }
                    }
                    note(L("Speed is how many times the blur is applied: more times, more obvious streaks."))
                } else {
                    note(L("Streaks moving things along their path, using the same flow between frames. It works on this clip only."))
                }
            }
        }
        
        private func setMotionBlur(_ on: Bool) {
            guard on != clip.hasMotionBlur else { return }
            change(on ? "Switch On Motion Blur" : "Switch Off Motion Blur") { s in
                if s.blur == nil { s.blur = ClipMotionBlur() }
                s.blur?.enabled = on
            }
        }
        
        private func setDirection(_ direction: ClipMotionBlur.Direction) {
            guard clip.hasMotionBlur, let live = clip.motionBlur, live.directionValue != direction else { return }
            change("Change Motion Blur Direction") { $0.blur?.directionValue = direction }
        }
        
        private func commitPasses() {
            let typed = Int(passesText.trimmingCharacters(in: .whitespaces))
            defer { syncTexts() }
            guard let typed, typed >= 1 else { return }
            each("Motion blur") { p in
                guard p.clip.hasMotionBlur, typed != p.clip.motionBlur?.effectivePasses else { return }
                p.change("Change Motion Blur Speed") { $0.blur?.passes = typed }
            }
        }
        
        // MARK: Blur / Blend sliders with keyframes
        
        private func sliderRow(_ title: String, _ type: VideoProperties.ValueType) -> some View {
            HStack(spacing: 6) {
                Text(L(title))
                    .font(.system(size: 12)).foregroundColor(.white.opacity(0.8))
                    .frame(width: 64, alignment: .leading)
                RulerSlider(value: Binding(get: { valueNow(type) }, set: { v in move { $0.setLive(type, v) } }),
                            range: 0...ClipMotionBlur.scaleMax, unitsPerTick: 1,
                            onEditingBegan: beginDrag, onEditingEnded: { release("Motion blur") })
                NumberField(label: "", value: Binding(
                    get: { valueNow(type).rounded() },
                    set: { newValue in typed("Motion blur") { $0.setLive(type, newValue) } }
                ), mixed: moved == nil && mixed { $0.clip.hasMotionBlur ? $0.valueNow(type).rounded() : nil }) {}
                .frame(width: 60)
                KeyDiamond(mode: keyMode { $0.keyMode(type) }, enabled: anyInside) {
                    toggleKeys("Motion blur", { $0.keyMode(type) }) { $0.toggleKey(type) }
                }
            }
        }
        
        private func live() -> (properties: VideoProperties, keys: AnimatedProperty) {
            let l = LiveOverrides.shared.state(for: clip.id)
            return (l?.properties ?? clip.videoProperties, l?.keyframes ?? clip.keyframes)
        }
        
        private func valueNow(_ type: VideoProperties.ValueType) -> Float {
            _ = state.tick
            let (props, keys) = live()
            if keys.isAnimated(type) {
                return keys.value(for: type, base: props, clipStartTime: clip.startTime, at: clip.startTime + localTime)
            }
            return props.value(type)
        }
        
        private func keyMode(_ type: VideoProperties.ValueType) -> KeyDiamond.Mode? {
            _ = state.tick
            if several, !clip.hasMotionBlur { return nil }
            let keys = live().keys
            guard keys.isAnimated(type) else { return .off }
            return keys.keyframeIndex(atLocal: localTime, animating: type) != nil ? .onKey : .animated
        }
        
        /// The diamond: animate this slider from here on (a keyframe with its current value), or take the keyframe there away (the
        /// last one leaves the slider where it was).
        private func toggleKey(_ type: VideoProperties.ValueType) {
            guard playheadInsideClip else { return }
            let now = valueNow(type)
            let local = localTime
            let start = clip.startTime, rate = frameRate
            change("Keyframe \(VideoProperties.displayName(for: type))") { s in
                if s.keys.keyframeIndex(atLocal: local, animating: type) != nil {
                    if let removed = s.keys.removeKey(type, atLocal: local), !s.keys.isAnimated(type) {
                        s.properties.setValue(removed, type)
                    }
                } else {
                    s.keys.setKey(type, atLocal: local, value: now, base: s.properties, clipStartTime: start, frameRate: rate)
                }
            }
        }
        
        func beginDrag() {
            if dragBefore == nil { dragBefore = snap() }
        }
        
        /// A ruler step or a typed value: the preview follows live. An animated slider edits the keyframe at the playhead (adding one
        /// there when none is); any other is the clip's plain value.
        private func setLive(_ type: VideoProperties.ValueType, _ value: Float) {
            beginDrag()
            var (props, keys) = live()
            if isRunning, !clip.hasMotionBlur || (keys.isAnimated(type) && !isInside) { return }
            let v = min(max(value.isNaN ? 0 : value.rounded(), 0), ClipMotionBlur.scaleMax)
            if keys.isAnimated(type) {
                keys.setKey(type, atLocal: localTime, value: v, base: clip.videoProperties,
                            clipStartTime: clip.startTime, frameRate: frameRate)
            } else {
                props.setValue(v, type)
            }
            LiveOverrides.shared.set(LiveClipState(properties: props, keyframes: keys), for: clip.id)
            state.tick += 1
            MaskEditState.shared.refresh?()
        }
        
        func endDrag() {
            guard let start = dragBefore else { return }
            dragBefore = nil
            let l = LiveOverrides.shared.state(for: clip.id)
            LiveOverrides.shared.clear(clip.id)
            state.tick += 1
            guard let l else { MaskEditState.shared.refresh?(); return }
            var after = start
            after.properties = l.properties
            after.keys = l.keyframes
            guard after != start else { MaskEditState.shared.refresh?(); return }
            commit("Change Motion Blur", before: start, after: after)
        }
        
        // MARK: Undo
        
        private func snap() -> Snap {
            Snap(properties: clip.videoProperties, keys: clip.keyframes, flow: clip.opticalFlow, blur: clip.motionBlur)
        }
        
        /// One undo step: runs `mutate` on a copy of the clip's motion state and commits it.
        private func change(_ name: String, _ mutate: (inout Snap) -> Void) {
            let before = snap()
            var after = before
            mutate(&after)
            guard after != before else { return }
            commit(name, before: before, after: after)
        }
        
        private func commit(_ name: String, before: Snap, after: Snap) {
            let target = clip
            let changed = onChanged
            after.restore(target)
            commandManager.execute(GenericCommand(
                description: "\(name): \(clip.clipName)",
                undo: { before.restore(target); changed() },
                redo: { after.restore(target); changed() }))
            changed()
        }
        
        // MARK: Small pieces
        
        private func header(_ title: String, on: Bool, _ toggle: @escaping (Bool) -> Void) -> some View {
            HStack {
                Text(L(title)).font(.system(size: 14, weight: .semibold)).foregroundColor(.white)
                Spacer()
                Toggle("", isOn: Binding(get: { on }, set: toggle)).labelsHidden().tint(Color.mdPrimary)
            }
        }
        
        private func note(_ text: String) -> some View {
            Text(text)
                .font(.system(size: 11)).foregroundColor(.white.opacity(0.5))
                .frame(maxWidth: .infinity, alignment: .leading)
        }
    }
    
    /// A title with a drop-down of choices at its right.
    struct ChoiceRow<Choice: Hashable>: View {
        let title: String
        let choices: [Choice]
        let name: (Choice) -> String
        /// nil: the selected clips differ.
        let picked: Choice?
        let onPick: (Choice) -> Void
        var body: some View {
            HStack {
                Text(L(title)).font(.system(size: 12)).foregroundColor(.white.opacity(0.8))
                Spacer()
                Menu {
                    ForEach(choices, id: \.self) { choice in
                        Button { if choice != picked { onPick(choice) } } label: {
                            if choice == picked { Label(L(name(choice)), systemImage: "checkmark") } else { Text(L(name(choice))) }
                        }
                    }
                } label: {
                    HStack(spacing: 6) {
                        Text(picked.map { L(name($0)) } ?? "-").font(.system(size: 13)).lineLimit(1)
                        Image(systemName: "chevron.up.chevron.down").font(.system(size: 10))
                    }
                    .foregroundColor(.white)
                    .padding(.horizontal, 10).padding(.vertical, 7)
                    .background(Color.white.opacity(0.1)).cornerRadius(6)
                }
            }
        }
    }
}
