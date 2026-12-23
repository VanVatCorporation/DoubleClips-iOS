import SwiftUI
import Combine

// MARK: - One panel, several clips
//
// With several clips selected an edit panel shows ONE of them (one that already uses the feature, if any) and every edit is made on each
// selected clip the panel suits, as ONE undo step. Same idea as Desktop's ClipPeers and Android's PanelClips: an edit is written for "the
// panel's clip" and simply run again on a copy of the panel that holds the next clip. A drag previews on the shown clip only; the others
// follow when it ends. A value the clips don't share reads "-".

extension EditingView {
    
    @MainActor protocol PeerPanel {
        var clip: Clip { get set }
        /// The other selected clips the panel suits.
        var peers: [Clip] { get }
        var commandManager: CommandManager { get }
        var playhead: Float { get }
    }
    
    /// A panel with rulers or sliders: `moved` puts the drag's last value on a clip.
    @MainActor protocol DragPanel: PeerPanel {
        var moved: ((Self) -> Void)? { get nonmutating set }
        func beginDrag()
        func endDrag()
    }
}

extension EditingView.PeerPanel {
    var several: Bool { !peers.isEmpty }
    /// An edit is running on the clips one after another: `clip` may be any of them.
    var isRunning: Bool { several && commandManager.isGathering }
    var isInside: Bool { playhead >= clip.startTime - 0.001 && playhead <= clip.startTime + clip.duration + 0.001 }
    /// The panel once per clip, the shown clip first.
    var everyone: [Self] { [self] + peers.map(on) }
    var anyInside: Bool { everyone.contains(where: \.isInside) }
    
    func on(_ other: EditingView.Clip) -> Self {
        var panel = self
        panel.clip = other
        return panel
    }
    
    /// Runs the edit for every clip as one undo step.
    func each(_ name: String, _ edit: (Self) -> Void) { each(name, of: everyone, edit) }
    
    func each(_ name: String, of panels: [Self], _ edit: (Self) -> Void) {
        guard several else { edit(self); return }
        commandManager.asOneStep("\(L(name)): \(panels.count) clips") { panels.forEach(edit) }
        clip.objectWillChange.send()        // the shown clip may be the one that did not change
    }
    
    /// Do the clips differ? One without the value (nil) has no say.
    func mixed<V: Equatable>(_ value: (Self) -> V?) -> Bool {
        guard several else { return false }
        let all = everyone.compactMap(value)
        return all.contains { v in
            if let a = v as? Float, let b = all[0] as? Float { return abs(a - b) > 1e-3 }
            return v != all[0]
        }
    }
    
    /// The diamond to draw: a key on every clip under the playhead, keyed somewhere, or not at all.
    func keyMode(_ mode: (Self) -> EditingView.KeyDiamond.Mode?) -> EditingView.KeyDiamond.Mode {
        guard several else { return mode(self) ?? .off }
        let all = everyone.compactMap { p in mode(p).map { (inside: p.isInside, mode: $0) } }
        let under = all.filter(\.inside)
        if !under.isEmpty, under.allSatisfy({ $0.mode == .onKey }) { return .onKey }
        return all.contains { $0.mode != .off } ? .animated : .off
    }
    
    /// A diamond: only clips under the playhead take part. All of them have a key there: it is taken off. Else those without get one.
    func toggleKeys(_ name: String, _ mode: (Self) -> EditingView.KeyDiamond.Mode?, _ toggle: (Self) -> Void) {
        guard several else { toggle(self); return }
        let under = everyone.filter { $0.isInside && mode($0) != nil }
        let all = under.allSatisfy { mode($0) == .onKey }
        each(name, of: under.filter { (mode($0) == .onKey) == all }, toggle)
    }
}

extension EditingView.DragPanel {
    /// A step of a drag: shown on the panel's clip only.
    func move(_ set: @escaping (Self) -> Void) {
        moved = set
        set(self)
    }
    
    /// The drag ended: the shown clip keeps what it shows, the others get the same value.
    func release(_ name: String) {
        let last = moved
        moved = nil
        guard several else { endDrag(); return }
        guard let last else { endDrag(); return }
        let shown = clip
        each(name) { p in
            if p.clip !== shown { p.beginDrag(); last(p) }
            p.endDrag()
        }
    }
    
    /// A typed value.
    func typed(_ name: String, _ set: (Self) -> Void) {
        each(name) { p in p.beginDrag(); set(p); p.endDrag() }
    }
}

extension EditingView {
    /// Over something that can't show "-", such as a curve.
    struct SeveralDifferNote: View {
        var body: some View {
            Text(L("The selected clips differ here, so this shows one of them. What you change is set on all of them."))
                .font(.system(size: 11)).foregroundColor(.white.opacity(0.5))
                .frame(maxWidth: .infinity, alignment: .leading)
        }
    }
}

// MARK: - Which clips a panel edits

extension EditingView.OverlayType {
    /// Does the panel suit this clip?
    func suits(_ c: EditingView.Clip) -> Bool {
        switch self {
        case .mask: return c.isVisualClip || c.type == .effect
        case .blend, .animation, .clipEffect: return c.isVisualClip
        case .background, .adjust: return c.type == .video || c.type == .image
        case .motion: return c.type == .video
        case .speed: return c.hasSource && c.originalDuration > 0
        case .audio: return c.type == .audio || (c.type == .video && c.isClipHasAudio)
        case .textEdit: return c.type == .text
        default: return true
        }
    }
    
    /// Does the clip already use what the panel edits? Such a clip is the one to show.
    func uses(_ c: EditingView.Clip) -> Bool {
        func some(_ a: EditingView.AnimationClip) -> Bool { !a.type.isEmpty && a.type != "none" }
        switch self {
        case .mask: return !c.masks.isEmpty
        case .background: return c.removeBackground || !c.chromaKeys.isEmpty
        case .motion: return c.hasOpticalFlow || c.hasMotionBlur
        case .speed: return c.speedCurve != nil
        case .adjust: return c.colorGrade != nil
        case .audio: return c.audioDuck || c.audioDenoise
        case .textEdit: return c.textStyle != nil
        case .animation: return some(c.inAnimation) || some(c.outAnimation)
        case .clipEffect: return c.ownEffect != nil
        default: return false
        }
    }
    
    /// What to say when none of the selected clips suits the panel.
    var suitsNone: String {
        switch self {
        case .audio: return "None of the selected clips has sound, so there is nothing to change here."
        case .speed: return "Speed curves are for video and audio clips. None is selected."
        case .motion: return "Smooth slow-mo and motion blur follow the movement inside a video. No video clip is selected."
        case .background, .adjust: return "This works on video and picture clips. None is selected."
        case .textEdit: return "Select at least one text clip to change its style"
        default: return "This works on video, picture and text clips. None is selected."
        }
    }
}

// MARK: - Animation / Effect of several clips

extension EditingView {
    
    /// The toolbar's "Animation" for several clips: In / Out, and the text's own In / Out / Loop when texts are among them.
    struct AnimationPanel: View {
        @ObservedObject var clip: Clip
        var peers: [Clip] = []
        let commandManager: CommandManager
        let playhead: Float
        let frameRate: Int
        let onChanged: () -> Void
        
        var body: some View {
            VStack(spacing: 12) {
                AnimationRow(label: "In", clip: clip, peers: peers, kp: \.inAnimation, direction: .in, commandManager: commandManager,
                             playhead: playhead, frameRate: frameRate, onChanged: onChanged)
                AnimationRow(label: "Out", clip: clip, peers: peers, kp: \.outAnimation, direction: .out, commandManager: commandManager,
                             playhead: playhead, frameRate: frameRate, onChanged: onChanged)
                let texts = ([clip] + peers).filter { $0.type == .text }
                if let first = texts.first {
                    TextAnimationSection(clip: first, peers: Array(texts.dropFirst()), commandManager: commandManager,
                                         playhead: playhead, onChanged: onChanged)
                        .id(first.id)
                }
            }
            .onAppear { ClipAnimationStore.loadAll() }
        }
    }
}
