import SwiftUI

// MARK: - Text animations: In / Out / Loop of a text clip
//
// Under the clip's own In / Out animation, for text clips only. Each row opens a grid whose tiles play the animation on a word
// (StyleLoopTile); once one is chosen it has a length (for a loop: one round) and a strength. Every change is one undo step.

extension EditingView {
    
    struct TextAnimationSection: View, DragPanel {
        @ObservedObject var clip: EditingView.Clip
        var peers: [EditingView.Clip] = []
        let commandManager: CommandManager
        var playhead: Float = 0
        let onChanged: () -> Void
        
        @State private var picking: Picking?
        @State var moved: ((TextAnimationSection) -> Void)?
        /// Snapshot at the start of a slider drag (one undo step for the whole drag).
        @State private var dragStart: EditingView.TextAnimations?
        
        private struct Picking: Identifiable { let direction: ClipAnimation.Direction; var id: String { direction.rawValue } }
        
        var body: some View {
            VStack(alignment: .leading, spacing: 10) {
                Text("TEXT ANIMATIONS").font(.system(size: 11, weight: .bold)).foregroundColor(Color.mdPrimary)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.top, 6)
                row(.in, "In")
                row(.out, "Out")
                row(.loop, "Loop")
            }
            .sheet(item: $picking) { p in
                TextAnimationPickerSheet(direction: p.direction, current: differ(p.direction) ? "-" : clip.textAnimations[p.direction]?.type ?? "none") { id in
                    each("Text animation") { $0.pick(p.direction, id) }
                }
                    .presentationDetents([.medium, .large])
            }
        }
        
        private func differ(_ d: ClipAnimation.Direction) -> Bool { mixed { $0.clip.textAnimations[d]?.type ?? "none" } }
        
        @ViewBuilder private func row(_ d: ClipAnimation.Direction, _ label: String) -> some View {
            let slot = clip.textAnimations[d] ?? peers.compactMap { $0.textAnimations[d] }.first
            HStack {
                Text(LocalizedStringKey(label)).font(.system(size: 12)).foregroundColor(.white.opacity(0.8))
                    .frame(width: 80, alignment: .leading)
                Button { picking = Picking(direction: d) } label: {
                    HStack {
                        Text(differ(d) ? "-" : L(name(slot))).font(.system(size: 13)).foregroundColor(.white).lineLimit(1)
                        Spacer(minLength: 4)
                        Image(systemName: "square.grid.2x2").font(.system(size: 11)).foregroundColor(.white.opacity(0.6))
                    }
                    .padding(.horizontal, 8).padding(.vertical, 7)
                    .background(Color.white.opacity(0.08)).cornerRadius(6)
                }
                .buttonStyle(.plain)
                .accessibilityIdentifier("textAnimation-\(d.rawValue)")
            }
            if let slot {
                let own = SharedPackage.textAnimation(slot.type)?.defaultSeconds(d)
                slider(d == .loop ? "One round" : "Length", d, \.duration, range: 0.1...(d == .loop ? 8 : 4), resetTo: own ?? 1)
                slider("Strength", d, \.strength, range: 0...2, resetTo: 1)
            }
        }
        
        private func slider(_ label: String, _ d: ClipAnimation.Direction, _ kp: WritableKeyPath<EditingView.AnimationClip, Float>,
                            range: ClosedRange<Float>, resetTo: Float) -> some View {
            PropertySlider(label: label,
                           value: Binding(get: { (clip.textAnimations[d] ?? peers.compactMap { $0.textAnimations[d] }.first)?[keyPath: kp] ?? resetTo },
                                          set: { v in move { $0.clip.textAnimations[d]?[keyPath: kp] = v } }),
                           range: range, resetTo: resetTo,
                           mixed: mixed { $0.clip.textAnimations[d]?[keyPath: kp] },
                           onEditingBegan: beginDrag, onEditingEnded: { release("Text animation") })
        }
        
        func beginDrag() { if dragStart == nil { dragStart = clip.textAnimations } }
        
        func endDrag() {
            guard let before = dragStart else { return }
            dragStart = nil
            record(from: before)
        }
        
        private func name(_ slot: EditingView.AnimationClip?) -> String {
            guard let slot else { return "None" }
            return SharedPackage.textAnimation(slot.type)?.title ?? "\(slot.type) (not installed)"
        }
        
        private func pick(_ d: ClipAnimation.Direction, _ id: String) {
            let before = clip.textAnimations
            guard (before[d]?.type ?? "none") != id else { return }
            clip.textAnimations[d] = SharedPackage.textAnimation(id).map { .init(type: id, duration: $0.defaultSeconds(d)) }
            record(from: before)
        }
        
        private func record(from before: EditingView.TextAnimations) {
            let target = clip, after = clip.textAnimations, changed = onChanged
            guard before != after else { return }
            commandManager.execute(GenericCommand(description: "Text animation: \(clip.clipName)",
                undo: { target.textAnimations = before; changed() },
                redo: { target.textAnimations = after; changed() }))
            changed()
        }
    }
    
    struct TextAnimationPickerSheet: View {
        let direction: ClipAnimation.Direction
        let current: String
        let onPick: (String) -> Void
        @Environment(\.dismiss) private var dismiss
        @State private var query = ""
        
        private let columns = Array(repeating: GridItem(.flexible(), spacing: 10, alignment: .top), count: Constants.STYLE_GRID_COLUMNS)
        private var found: [PackageTextAnimation] {
            SharedPackage.textAnimations(direction).filter { StyleSearch.matches(query, $0.title, $0.id) }
        }
        private var kind: StyleLoops.Kind { direction == .in ? .textIn : direction == .out ? .textOut : .textLoop }
        
        var body: some View {
            VStack(spacing: 0) {
                HStack {
                    Text(direction == .in ? "Text in animation" : direction == .out ? "Text out animation" : "Text loop animation")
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
                        if query.isEmpty { tile("none", L("None")) }
                        ForEach(found) { tile($0.id, $0.title) }
                    }
                    .padding()
                    if found.isEmpty { StyleSearchEmpty() }
                }
            }
            .background(Color(hex: "#111111"))
            .onAppear { ClipAnimationStore.loadAll() }
        }
        
        private func tile(_ id: String, _ title: String) -> some View {
            Button { onPick(id); dismiss() } label: {
                VStack(alignment: .leading, spacing: 4) {
                    StyleLoopTile(kind: kind, id: id)
                        .aspectRatio(1, contentMode: .fit)
                        .clipShape(RoundedRectangle(cornerRadius: 10))
                        .overlay(
                            RoundedRectangle(cornerRadius: 10)
                                .stroke(current == id ? Color.mdPrimary : Color.white.opacity(0.12), lineWidth: current == id ? 3 : 1)
                        )
                    Text(L(title))
                        .font(.system(size: 11, weight: .semibold)).foregroundColor(.white)
                        .lineLimit(1).minimumScaleFactor(0.8)
                }
            }
            .buttonStyle(.plain)
        }
    }
}
