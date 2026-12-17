import SwiftUI

// MARK: - In / Out animation: tile picker + strength
//
// The same grid picker as the clip effect (EditingView+ClipEffect.swift): None + every installed animation of the direction as a
// tile that plays it on a sample card. Below it the animation's duration and its strength (0 ... 2x, 1 = as designed) with a keyframe
// diamond (the "animInStrength" / "animOutStrength" channels; not animated, the slider edits `AnimationClip.strength`).

extension EditingView {
    
    /// A sample card driven by an animation's own channels (move, scale, rotate, fade, saturation, brightness, contrast, exposure).
    /// Blur, warp and edge channels are not drawn: those tiles show their motion only.
    struct AnimationTilePreview: View {
        let animation: ClipAnimation?
        /// Fixed start so tiles don't all begin on the same frame of their loop.
        @State private var origin = Date()
        private let loop = 2.4
        
        var body: some View {
            TimelineView(.animation(minimumInterval: 1 / 24)) { context in
                let t = context.date.timeIntervalSince(origin).truncatingRemainder(dividingBy: loop) / loop
                // Runs for the first 75% of the loop, then the card rests.
                let p = Float(min(t / 0.75, 1))
                let f = animation?.evaluate(p) ?? .neutral
                GeometryReader { geo in
                    let side = geo.size.width
                    ZStack {
                        Color(hex: "#26262B")
                        card(side: side)
                            .scaleEffect(CGFloat(max(f.scale, 0.001)))
                            .rotationEffect(.degrees(Double(f.rotationDegrees)))
                            .offset(x: CGFloat(f.offsetX) * side, y: CGFloat(f.offsetY) * side)
                            .opacity(Double(min(max(f.opacity, 0), 1)))
                            .saturation(Double(f.saturation))
                            .contrast(Double(f.contrast))
                            .brightness(Double(f.brightness) * 0.1 + Double(f.exposure - 1) * 0.25)
                    }
                    .frame(width: side, height: side)
                }
            }
        }
        
        private func card(side: CGFloat) -> some View {
            ZStack(alignment: .topTrailing) {
                RoundedRectangle(cornerRadius: 8)
                    .fill(LinearGradient(colors: [Color(hex: "#F2733F"), Color(hex: "#4A6FE8")], startPoint: .top, endPoint: .bottom))
                Circle().fill(Color(hex: "#FFF096")).frame(width: side * 0.12, height: side * 0.12).padding(side * 0.05)
            }
            .frame(width: side * 0.5, height: side * 0.5)
        }
    }
    
    struct AnimationPickerSheet: View {
        let direction: ClipAnimation.Direction
        let current: String
        let onPick: (String) -> Void
        @Environment(\.dismiss) private var dismiss
        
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
                
                ScrollView {
                    LazyVGrid(columns: columns, spacing: 12) {
                        tile(title: L("None"), selected: current.isEmpty || current == "none", animation: nil) { onPick("none"); dismiss() }
                        ForEach(ClipAnimationLoader.list(direction), id: \.id) { animation in
                            tile(title: animation.name, selected: current == animation.id, animation: animation) {
                                onPick(animation.id); dismiss()
                            }
                        }
                    }
                    .padding()
                }
                .background(Color(hex: "#111111"))
            }
            .background(Color(hex: "#111111"))
        }
        
        private func tile(title: String, selected: Bool, animation: ClipAnimation?, action: @escaping () -> Void) -> some View {
            Button(action: action) {
                VStack(alignment: .leading, spacing: 4) {
                    AnimationTilePreview(animation: animation)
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
    struct AnimationRow: View {
        let label: String
        @ObservedObject var clip: EditingView.Clip
        let kp: ReferenceWritableKeyPath<EditingView.Clip, EditingView.AnimationClip>
        let direction: ClipAnimation.Direction
        let commandManager: CommandManager
        let playhead: Float
        let frameRate: Int
        let onChanged: () -> Void
        
        @State private var showPicker = false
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
                            Text(L(currentName)).font(.system(size: 13)).foregroundColor(.white).lineLimit(1)
                            Spacer(minLength: 4)
                            Image(systemName: "square.grid.2x2").font(.system(size: 11)).foregroundColor(.white.opacity(0.6))
                        }
                        .padding(.horizontal, 8).padding(.vertical, 7)
                        .background(Color.white.opacity(0.08)).cornerRadius(6)
                    }
                    .buttonStyle(.plain)
                    NumberField(label: "", value: Binding(
                        get: { clip[keyPath: kp].duration },
                        set: { clip[keyPath: kp].duration = max(0, $0) }
                    )) { onChanged() }
                    .frame(width: 64)
                }
                if !isNone {
                    HStack(spacing: 4) {
                        PropertySlider(
                            label: isIn ? "In strength" : "Out strength",
                            value: Binding(get: { strengthNow }, set: { liveStrength($0) }),
                            range: 0...2,
                            resetTo: 1,
                            onEditingBegan: beginStrength,
                            onEditingEnded: endStrength)
                        KeyDiamond(mode: keyMode, enabled: playheadInsideClip) { toggleKey() }
                    }
                }
            }
            .sheet(isPresented: $showPicker) {
                AnimationPickerSheet(direction: direction, current: animation.type, onPick: { setAnimation($0) })
                    .presentationDetents([.medium, .large])
            }
        }
        
        private var currentName: String {
            if isNone { return "None" }
            return ClipAnimationLoader.list(direction).first(where: { $0.id == animation.type })?.name
                ?? "\(animation.type) (not installed)"
        }
        
        private func setAnimation(_ id: String) {
            guard clip[keyPath: kp].type != id else { return }
            clip[keyPath: kp].type = id
            if let found = ClipAnimationLoader.get(id) {
                clip[keyPath: kp].duration = found.defaultDuration
            }
            onChanged()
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
        
        private var keyMode: KeyDiamond.Mode {
            guard animated else { return .off }
            return clip.keyframes.keyframeIndex(atLocal: localTime, animating: keyType) != nil ? .onKey : .animated
        }
        
        private func beginStrength() {
            if dragStart == nil { dragStart = (clip[keyPath: kp], clip.keyframes) }
        }
        
        /// The slider moves: the clip is edited live (the preview follows); animated, it edits the value at the playhead.
        private func liveStrength(_ value: Float) {
            beginStrength()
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
        
        private func endStrength() {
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
