import SwiftUI

// MARK: - In / Out animation: tile picker + strength
//
// The same grid picker as the clip effect (EditingView+ClipEffect.swift): None + every installed animation of the direction as a
// tile that plays it on a picture filling the tile (StyleLoopTile). Below it the animation's duration and its strength (0 ... 2x, 1 = as designed) with a keyframe
// diamond (the "animInStrength" / "animOutStrength" channels; not animated, the slider edits `AnimationClip.strength`).

extension EditingView {
    
    struct AnimationPickerSheet: View {
        let direction: ClipAnimation.Direction
        let current: String
        let onPick: (String) -> Void
        @Environment(\.dismiss) private var dismiss
        @State private var query = ""
        
        private let columns = Array(repeating: GridItem(.flexible(), spacing: 10, alignment: .top),
                                    count: Constants.STYLE_GRID_COLUMNS)
        
        var body: some View {
            VStack(spacing: 0) {
                HStack {
                    Text(direction == .in ? "In animation" : "Out animation")
                        .font(.system(size: 15, weight: .bold)).foregroundColor(.white)
                    Spacer()
                    Button { dismiss() } label: {
                        Image(systemName: "checkmark").foregroundColor(Color.mdPrimary).font(.system(size: 18, weight: .bold))
                    }
                }
                .padding()
                .background(Color(hex: "#1A1A1A"))
                
                StyleSearchField(text: $query).padding(.horizontal).padding(.vertical, 8).background(Color(hex: "#1A1A1A"))
                ScrollView {
                    LazyVGrid(columns: columns, spacing: 12) {
                        if query.isEmpty {
                            tile(title: L("None"), selected: current.isEmpty || current == "none", animation: nil) { onPick("none"); dismiss() }
                        }
                        ForEach(found, id: \.id) { animation in
                            tile(title: animation.listName, selected: current == animation.id, animation: animation) {
                                onPick(animation.id); dismiss()
                            }
                        }
                    }
                    .padding()
                    if found.isEmpty { StyleSearchEmpty() }
                }
                .background(Color(hex: "#111111"))
            }
            .background(Color(hex: "#111111"))
        }
        
        private var found: [ClipAnimation] {
            ClipAnimationLoader.listForClips(direction).filter { StyleSearch.matches(query, $0.listName, $0.id) }
        }
        
        private func tile(title: String, selected: Bool, animation: ClipAnimation?, action: @escaping () -> Void) -> some View {
            Button(action: action) {
                VStack(alignment: .leading, spacing: 4) {
                    StyleLoopTile(kind: .animation, id: animation?.id ?? "none")
                        .aspectRatio(1, contentMode: .fit)
                        .clipShape(RoundedRectangle(cornerRadius: 10))
                        .overlay(
                            RoundedRectangle(cornerRadius: 10)
                                .stroke(selected ? Color.mdPrimary : Color.white.opacity(0.12), lineWidth: selected ? 3 : 1)
                        )
                    Text(L(title))
                        .font(.system(size: 11, weight: .semibold)).foregroundColor(.white)
                        .lineLimit(1).minimumScaleFactor(0.8)
                }
            }
            .buttonStyle(.plain)
        }
    }
    
    /// One animation row of the clip editor: the picker button, the duration, and (once an animation is chosen) the strength.
    struct AnimationRow: View, DragPanel {
        let label: String
        @ObservedObject var clip: EditingView.Clip
        var peers: [EditingView.Clip] = []
        let kp: ReferenceWritableKeyPath<EditingView.Clip, EditingView.AnimationClip>
        let direction: ClipAnimation.Direction
        let commandManager: CommandManager
        let playhead: Float
        let frameRate: Int
        let onChanged: () -> Void
        
        @State private var showPicker = false
        @State var moved: ((AnimationRow) -> Void)?
        /// Snapshot at the start of a strength drag (one undo step for the whole drag).
        @State private var dragStart: (animation: EditingView.AnimationClip, keys: AnimatedProperty)?
        
        private var isIn: Bool { direction == .in }
        private var keyType: VideoProperties.ValueType { isIn ? .animInStrength : .animOutStrength }
        private var animation: EditingView.AnimationClip { clip[keyPath: kp] }
        private var isNone: Bool { animation.type.isEmpty || animation.type == "none" }
        
        var body: some View {
            VStack(spacing: 8) {
                HStack {
                    Text("\(label) animation").font(.system(size: 12)).foregroundColor(.white.opacity(0.8))
                        .frame(width: 80, alignment: .leading)
                    Button { showPicker = true } label: {
                        HStack {
                            Text(typesDiffer ? "-" : L(currentName)).font(.system(size: 13)).foregroundColor(.white).lineLimit(1)
                            Spacer(minLength: 4)
                            Image(systemName: "square.grid.2x2").font(.system(size: 11)).foregroundColor(.white.opacity(0.6))
                        }
                        .padding(.horizontal, 8).padding(.vertical, 7)
                        .background(Color.white.opacity(0.08)).cornerRadius(6)
                    }
                    .buttonStyle(.plain)
                    NumberField(label: "", value: Binding(
                        get: { clip[keyPath: kp].duration },
                        set: { v in each("Animation length") { $0.setDuration(max(0, v)) } }
                    ), mixed: mixed { $0.isNone ? nil : $0.animation.duration }) {}
                    .frame(width: 64)
                }
                if !everyone.allSatisfy(\.isNone) {
                    HStack(spacing: 4) {
                        PropertySlider(
                            label: isIn ? "In strength" : "Out strength",
                            value: Binding(get: { strengthNow }, set: { v in move { $0.liveStrength(v) } }),
                            range: 0...2,
                            resetTo: 1,
                            mixed: mixed { $0.isNone ? nil : $0.strengthNow },
                            onEditingBegan: beginDrag,
                            onEditingEnded: { release("Animation strength") })
                        KeyDiamond(mode: keyMode { $0.keyMode }, enabled: anyInside) {
                            toggleKeys("Animation strength", { $0.keyMode }) { $0.toggleKey() }
                        }
                    }
                }
            }
            .sheet(isPresented: $showPicker) {
                AnimationPickerSheet(direction: direction, current: typesDiffer ? "-" : animation.type, onPick: { id in each("Animation") { $0.setAnimation(id) } })
                    .presentationDetents([.medium, .large])
            }
        }
        
        private var typesDiffer: Bool { mixed { $0.isNone ? "none" : $0.animation.type } }
        
        private var currentName: String {
            if isNone { return "None" }
            return ClipAnimationLoader.get(animation.type, direction: direction)?.listName
                ?? "\(animation.type) (not installed)"
        }
        
        private func setAnimation(_ id: String) {
            var next = animation
            guard next.type != id, !(isNone && id == "none") else { return }
            next.type = id
            if let found = ClipAnimationLoader.get(id) { next.duration = found.defaultDuration }
            record(from: (animation, clip.keyframes), to: (next, clip.keyframes), name: "Animation")
        }
        
        private func setDuration(_ seconds: Float) {
            var next = animation
            guard next.duration != seconds, !(several && isNone) else { return }
            next.duration = seconds
            record(from: (animation, clip.keyframes), to: (next, clip.keyframes), name: "Animation length")
        }
        
        // MARK: Strength and its keyframes
        
        private var localTime: Float { min(max(playhead - clip.startTime, 0), clip.duration) }
        private var playheadInsideClip: Bool {
            playhead >= clip.startTime - 0.001 && playhead <= clip.startTime + clip.duration + 0.001
        }
        private var animated: Bool { clip.keyframes.isAnimated(keyType) }
        
        private var strengthBase: VideoProperties {
            var properties = clip.videoProperties
            properties.setValue(animation.strength, keyType)
            return properties
        }
        
        private var strengthNow: Float {
            animated
                ? clip.keyframes.value(for: keyType, base: strengthBase, clipStartTime: clip.startTime, at: clip.startTime + localTime)
                : animation.strength
        }
        
        private var keyMode: KeyDiamond.Mode? {
            if isNone { return nil }
            guard animated else { return .off }
            return clip.keyframes.keyframeIndex(atLocal: localTime, animating: keyType) != nil ? .onKey : .animated
        }
        
        func beginDrag() {
            if dragStart == nil { dragStart = (clip[keyPath: kp], clip.keyframes) }
        }
        
        /// The slider moves: the clip is edited live (the preview follows); animated, it edits the value at the playhead.
        private func liveStrength(_ value: Float) {
            beginDrag()
            if isNone { return }
            if animated {
                guard playheadInsideClip else { return }
                var keys = clip.keyframes
                keys.setKey(keyType, atLocal: localTime, value: value, base: strengthBase,
                            clipStartTime: clip.startTime, frameRate: frameRate)
                clip.keyframes = keys
            } else {
                clip[keyPath: kp].strength = value
            }
            onChanged()
        }
        
        func endDrag() {
            guard let start = dragStart else { return }
            dragStart = nil
            let after = (clip[keyPath: kp], clip.keyframes)
            guard abs(after.0.strength - start.animation.strength) > 0.0005 || after.1 != start.keys else { return }
            record(from: start, to: after, name: "Animation strength")
        }
        
        /// The diamond: animate the strength from here on, or take the keyframe at the playhead off (the last one leaves the
        /// strength where it was).
        private func toggleKey() {
            guard playheadInsideClip else { return }
            let before = (clip[keyPath: kp], clip.keyframes)
            var keys = before.1
            var next = before.0
            if keys.keyframeIndex(atLocal: localTime, animating: keyType) != nil {
                if let removed = keys.removeKey(keyType, atLocal: localTime), !keys.isAnimated(keyType) { next.strength = removed }
            } else {
                keys.setKey(keyType, atLocal: localTime, value: strengthNow, base: strengthBase,
                            clipStartTime: clip.startTime, frameRate: frameRate)
            }
            guard keys != before.1 || abs(next.strength - before.0.strength) > 0.0005 else { return }
            clip[keyPath: kp] = next
            clip.keyframes = keys
            record(from: before, to: (next, keys), name: "Keyframe animation strength")
        }
        
        private func record(from before: (animation: EditingView.AnimationClip, keys: AnimatedProperty),
                            to after: (EditingView.AnimationClip, AnimatedProperty), name: String) {
            let target = clip
            let path = kp
            let changed = onChanged
            commandManager.execute(GenericCommand(description: "\(name): \(clip.clipName)",
                undo: { target[keyPath: path] = before.animation; target.keyframes = before.keys; changed() },
                redo: { target[keyPath: path] = after.0; target.keyframes = after.1; changed() }))
            changed()
        }
    }
}
