import Foundation
import Combine

// MARK: - Command Pattern (Undo/Redo)
//
// iOS equivalent of commands/base/CommandUtils.java + commands/CommandManager.java +
// the concrete commands/*.java classes (AddClipCommand, DeleteClipCommand,
// SplitClipCommand, AddTrackCommand, BatchCommand, ClipPropertyCommand).
//
// Every structural edit in EditingView (delete/split/clone/add-track) is wrapped in one
// of these instead of mutating the timeline directly, so it can be undone/redone through
// CommandManager — matching how EditingActivity routes all such edits through
// `executeCommand(...)` rather than touching `timeline` inline.

/// Equivalent of CommandUtils.Command
protocol EditCommand: AnyObject {
    func execute()
    func undo()
    /// Human-readable description — equivalent of each Java command's toString().
    var description: String { get }
}

/// While a project is edited live with others, undo must take back only what the step itself changed, not what others did since: the journal
/// (LiveEditing) knows that and carries undo and redo out instead of the command.
@MainActor protocol CommandJournal: AnyObject {
    func stepDone(_ command: EditCommand)
    /// False when it does not know the step: the command then does it itself.
    func replay(_ command: EditCommand, back: Bool) -> Bool
}

/// Equivalent of CommandManager.java
final class CommandManager: ObservableObject {
    weak var journal: CommandJournal?
    private let maxHistory = 100
    private var undoStack: [EditCommand] = []
    private var redoStack: [EditCommand] = []

    @Published private(set) var canUndo: Bool = false
    @Published private(set) var canRedo: Bool = false

    /// The commands of an edit that is made of several (`asOneStep`), while it runs.
    private var gathered: [EditCommand]?
    /// Held-back refreshes: a step of many clips refreshes once, not once per clip.
    private var holding = 0
    private var held: (() -> Void)?
    
    var isGathering: Bool { gathered != nil }

    /// Execute a command and push it to the undo stack. Clears the redo stack,
    /// matching Android: new actions invalidate any previously-undone redo history.
    func execute(_ command: EditCommand) {
        command.execute()
        if gathered != nil { gathered?.append(command); return }
        push(command)
    }
    
    /// Runs `edits`: every command made inside becomes part of ONE undo step.
    func asOneStep(_ name: String, _ edits: () -> Void) {
        guard gathered == nil else { edits(); return }
        gathered = []
        holdRefresh(edits)
        let steps = gathered ?? []
        gathered = nil
        if !steps.isEmpty { push(StepsCommand(name, steps, manager: self)) }
    }
    
    /// While `work` runs, refreshes asked for through `refresh` wait; the last one is done after it.
    func holdRefresh(_ work: () -> Void) {
        holding += 1
        work()
        holding -= 1
        guard holding == 0, let last = held else { return }
        held = nil
        last()
    }
    
    func refresh(_ work: @escaping () -> Void) {
        if holding > 0 { held = work } else { work() }
    }

    private func push(_ command: EditCommand) {
        undoStack.append(command)
        redoStack.removeAll()
        if undoStack.count > maxHistory {
            undoStack.removeFirst() // prune oldest
        }
        if let journal { MainActor.assumeIsolated { journal.stepDone(command) } }
        updateState()
    }

    func undo() {
        guard let cmd = undoStack.popLast() else { return }
        if !replayed(cmd, back: true) { cmd.undo() }
        redoStack.append(cmd)
        updateState()
    }

    func redo() {
        guard let cmd = redoStack.popLast() else { return }
        if !replayed(cmd, back: false) { cmd.execute() }
        undoStack.append(cmd)
        updateState()
    }

    private func replayed(_ cmd: EditCommand, back: Bool) -> Bool {
        guard let journal else { return false }
        return MainActor.assumeIsolated { journal.replay(cmd, back: back) }
    }

    func clearHistory() {
        undoStack.removeAll()
        redoStack.removeAll()
        updateState()
    }

    var undoCount: Int { undoStack.count }
    var redoCount: Int { redoStack.count }

    private func updateState() {
        canUndo = !undoStack.isEmpty
        canRedo = !redoStack.isEmpty
    }
}

/// Equivalent of CommandUtils.GenericCommand — wraps two closures as a command,
/// for one-off edits that don't warrant their own type.
final class GenericCommand: EditCommand {
    private let undoAction: () -> Void
    private let redoAction: () -> Void
    let description: String

    init(description: String = "Edit", undo undoAction: @escaping () -> Void, redo redoAction: @escaping () -> Void) {
        self.description = description
        self.undoAction = undoAction
        self.redoAction = redoAction
    }

    func execute() { redoAction() }
    func undo() { undoAction() }
}

/// Several commands that were already executed, as one undo step.
final class StepsCommand: EditCommand {
    private let steps: [EditCommand]
    private weak var manager: CommandManager?
    let description: String
    
    init(_ description: String, _ steps: [EditCommand], manager: CommandManager) {
        self.description = description
        self.steps = steps
        self.manager = manager
    }
    
    private func run(_ work: () -> Void) {
        if let manager { manager.holdRefresh(work) } else { work() }
    }
    
    func execute() { run { steps.forEach { $0.execute() } } }
    func undo() { run { steps.reversed().forEach { $0.undo() } } }
}

/// Equivalent of AddClipCommand.java
final class AddClipCommand: EditCommand {
    let track: EditingView.Track
    let clip: EditingView.Clip
    private var wasAdded = false
    /// Called on undo if this clip was the active selection, so the caller can clear it
    /// — equivalent of Android's `activity.deselectingClip()` inside AddClipCommand.undo().
    var onDeselect: (() -> Void)?

    init(track: EditingView.Track, clip: EditingView.Clip, onDeselect: (() -> Void)? = nil) {
        self.track = track
        self.clip = clip
        self.onDeselect = onDeselect
    }

    var description: String { "Add Clip: \(clip.clipName)" }

    func execute() {
        guard !wasAdded else { return }
        track.addClip(clip)
        wasAdded = true
    }

    func undo() {
        guard wasAdded else { return }
        track.removeClip(clip)
        onDeselect?()
        wasAdded = false
    }
}

/// Equivalent of DeleteClipCommand.java
final class DeleteClipCommand: EditCommand {
    let timeline: EditingView.Timeline
    let track: EditingView.Track
    let clip: EditingView.Clip
    private let clipIndexInTrack: Int
    private var wasDeleted = false
    var onDeselect: (() -> Void)?

    init(timeline: EditingView.Timeline, clip: EditingView.Clip, onDeselect: (() -> Void)? = nil) {
        self.timeline = timeline
        self.clip = clip
        self.track = timeline.tracks[clip.trackIndex]
        self.clipIndexInTrack = track.clips.firstIndex(where: { $0.id == clip.id }) ?? track.clips.count
        self.onDeselect = onDeselect
    }

    var description: String { "Delete Clip: \(clip.clipName)" }

    func execute() {
        guard !wasDeleted else { return }
        onDeselect?()
        track.removeClip(clip)
        wasDeleted = true
    }

    func undo() {
        guard wasDeleted else { return }
        let insertAt = min(clipIndexInTrack, track.clips.count)
        track.clips.insert(clip, at: insertAt)
        // The index was taken before any other clip of a batch delete left the track, so on its own it
        // can put the clip in the wrong slot; neighbour lookups (transitions, snapping) need start order.
        track.sortClips()
        wasDeleted = false
    }
}

/// Equivalent of SplitClipCommand.java. Delegates the actual math to
/// `Clip.splitClip(timeline:currentGlobalTime:)` in EditingView+Operations.swift, which
/// already implements Android's trim-adjustment-on-both-halves logic.
final class SplitClipCommand: EditCommand {
    let timeline: EditingView.Timeline
    let originalClip: EditingView.Clip
    let track: EditingView.Track
    let splitTime: Float

    private var secondaryClip: EditingView.Clip?
    /// Clips Grouping: the group id the RIGHT half must get (set when several clips of one group are cut at once). Applied inside
    /// execute(), so redo, which cuts again, reproduces it. nil = the right half keeps the id it inherits.
    private let rightHalfGroupId: String?
    private let originalStartClipTrim: Float
    private let originalEndClipTrim: Float
    private let originalDuration: Float
    private let originalEndTransition: EditingView.TransitionClip?
    private let originalEndTransitionEnabled: Bool
    private let originalClipEffect: EditingView.EffectTemplate?
    private let originalSourceDuration: Float
    private let originalOutAnimation: EditingView.AnimationClip
    private let originalTextAnimations: EditingView.TextAnimations
    private let originalAudioFadeOut: Float
    private let frameRate: Int
    private var wasSplit = false

    init(timeline: EditingView.Timeline, clip: EditingView.Clip, globalSplitTime: Float, frameRate: Int = 0, rightHalfGroupId: String? = nil) {
        self.timeline = timeline
        self.rightHalfGroupId = rightHalfGroupId
        self.originalClip = clip
        self.track = timeline.tracks[clip.trackIndex]
        self.splitTime = globalSplitTime
        self.frameRate = frameRate
        self.originalStartClipTrim = clip.startClipTrim   // a reversed clip's left half starts later
        self.originalEndClipTrim = clip.endClipTrim
        self.originalDuration = clip.duration
        self.originalEndTransition = clip.endTransition
        self.originalEndTransitionEnabled = clip.endTransitionEnabled
        // splitClip also cuts the clip's effect window, may derive `originalDuration`, and hands the out
        // animation to the right half: all of it has to come back on undo.
        self.originalClipEffect = clip.clipEffect
        self.originalSourceDuration = clip.originalDuration
        self.originalOutAnimation = clip.outAnimation
        self.originalTextAnimations = clip.textAnimations
        self.originalAudioFadeOut = clip.audioFadeOut
    }

    var description: String { "Split Clip: \(originalClip.clipName)" }

    func execute() {
        guard !wasSplit else { return }
        guard let newClip = originalClip.splitClip(timeline: timeline, currentGlobalTime: splitTime, frameRate: frameRate) else { return }
        if let gid = rightHalfGroupId { newClip.groupId = gid }
        secondaryClip = newClip
        wasSplit = true
    }

    func undo() {
        guard wasSplit, let secondaryClip else { return }
        track.removeClip(secondaryClip)
        originalClip.startClipTrim = originalStartClipTrim
        originalClip.endClipTrim = originalEndClipTrim
        originalClip.duration = originalDuration
        originalClip.endTransition = originalEndTransition
        originalClip.endTransitionEnabled = originalEndTransitionEnabled
        originalClip.clipEffect = originalClipEffect
        originalClip.originalDuration = originalSourceDuration
        originalClip.outAnimation = originalOutAnimation
        originalClip.textAnimations = originalTextAnimations
        originalClip.audioFadeOut = originalAudioFadeOut
        wasSplit = false
        self.secondaryClip = nil
    }
}

/// Group / Ungroup as ONE undo step: sets each clip's `groupId` to the planned value (nil = ungrouped) and puts the old values
/// back on undo. Same as Android's GroupClipsCommand.
final class GroupClipsCommand: EditCommand {
    private let name: String
    private let after: [(clip: EditingView.Clip, id: String?)]
    private let before: [(clip: EditingView.Clip, id: String?)]

    init(name: String, plan: [(clip: EditingView.Clip, id: String?)]) {
        self.name = name
        self.after = plan
        self.before = plan.map { (clip: $0.clip, id: $0.clip.groupId) }
    }

    var description: String { name }

    func execute() { for e in after { e.clip.groupId = e.id } }
    func undo() { for e in before { e.clip.groupId = e.id } }
}

/// Equivalent of AddTrackCommand.java
final class AddTrackCommand: EditCommand {
    let timeline: EditingView.Timeline
    let track: EditingView.Track
    private var wasAdded = false

    init(timeline: EditingView.Timeline, track: EditingView.Track) {
        self.timeline = timeline
        self.track = track
    }

    var description: String { "Add Track \(track.timelineIndex)" }

    func execute() {
        guard !wasAdded else { return }
        timeline.addTrack(track)
        wasAdded = true
    }

    func undo() {
        guard wasAdded else { return }
        timeline.removeTrack(track)
        wasAdded = false
    }
}

/// Deleting a whole track, as one undoable step. Undo puts the SAME track object back at its old
/// position (and re-indexes), so earlier commands on the stack that hold this track or its row
/// index (delete / split / add / move clip) still point at the right place when they are undone.
final class DeleteTrackCommand: EditCommand {
    let timeline: EditingView.Timeline
    let track: EditingView.Track
    private var index: Int = 0
    private var wasDeleted = false
    var onDeselect: (() -> Void)?

    init(timeline: EditingView.Timeline, track: EditingView.Track, onDeselect: (() -> Void)? = nil) {
        self.timeline = timeline
        self.track = track
        self.onDeselect = onDeselect
    }

    var description: String { "Delete Track \(track.timelineIndex)" }

    func execute() {
        guard !wasDeleted, let i = timeline.tracks.firstIndex(where: { $0.id == track.id }) else { return }
        index = i
        onDeselect?()
        timeline.removeTrack(track)
        timeline.recalculateDuration()
        wasDeleted = true
    }

    func undo() {
        guard wasDeleted else { return }
        timeline.tracks.insert(track, at: min(index, timeline.tracks.count))
        timeline.reloadTrackIndex()
        timeline.recalculateDuration()
        wasDeleted = false
    }
}

/// Moves several clips in ONE undo step (group drag, paste after a cut). Each clip goes to its own start time and track; tracks that
/// do not exist yet (a paste may need rows below the timeline) are created, and removed again on undo.
final class MoveClipsCommand: EditCommand {
    struct Entry {
        let clip: EditingView.Clip
        let fromStart: Float
        let toStart: Float
        let fromTrack: Int
        let toTrack: Int
    }
    
    let timeline: EditingView.Timeline
    let entries: [Entry]
    private var createdTracks: [EditingView.Track] = []
    
    init(timeline: EditingView.Timeline, entries: [Entry]) {
        self.timeline = timeline
        self.entries = entries
    }
    
    var description: String { "Move \(entries.count) Clips" }
    
    func execute() {
        let needed = (entries.map { $0.toTrack }.max() ?? -1) + 1
        while timeline.tracks.count < needed {
            let t = EditingView.Track(timelineIndex: timeline.tracks.count)
            timeline.tracks.append(t)
            createdTracks.append(t)
        }
        apply(toEnd: true)
    }
    
    func undo() {
        apply(toEnd: false)
        if !createdTracks.isEmpty {
            let ids = Set(createdTracks.map { $0.id })
            timeline.tracks.removeAll { ids.contains($0.id) && $0.clips.isEmpty }
            createdTracks = []
            timeline.reloadTrackIndex()
        }
    }
    
    private func apply(toEnd: Bool) {
        for e in entries {
            e.clip.startTime = toEnd ? e.toStart : e.fromStart
            timeline.moveClip(e.clip, toTrackIndex: toEnd ? e.toTrack : e.fromTrack)
        }
        for t in timeline.tracks { t.sortClips() }
        timeline.recalculateDuration()
    }
}

/// Adds several clips in ONE undo step (paste). Tracks that do not exist yet are created, and removed again on undo.
final class AddClipsCommand: EditCommand {
    struct Entry {
        let clip: EditingView.Clip
        let trackIndex: Int
    }
    
    let timeline: EditingView.Timeline
    let entries: [Entry]
    /// Called on undo so the caller can drop the removed clips from the selection.
    var onUndo: (() -> Void)?
    private var createdTracks: [EditingView.Track] = []
    private var wasAdded = false
    
    init(timeline: EditingView.Timeline, entries: [Entry], onUndo: (() -> Void)? = nil) {
        self.timeline = timeline
        self.entries = entries
        self.onUndo = onUndo
    }
    
    var description: String { "Paste \(entries.count) Clips" }
    
    func execute() {
        guard !wasAdded else { return }
        let needed = (entries.map { $0.trackIndex }.max() ?? -1) + 1
        while timeline.tracks.count < needed {
            let t = EditingView.Track(timelineIndex: timeline.tracks.count)
            timeline.tracks.append(t)
            createdTracks.append(t)
        }
        for e in entries { timeline.tracks[e.trackIndex].addClip(e.clip) }
        for t in timeline.tracks { t.sortClips() }
        timeline.recalculateDuration()
        wasAdded = true
    }
    
    func undo() {
        guard wasAdded else { return }
        for e in entries {
            if timeline.tracks.indices.contains(e.clip.trackIndex) { timeline.tracks[e.clip.trackIndex].removeClip(e.clip) }
        }
        if !createdTracks.isEmpty {
            let ids = Set(createdTracks.map { $0.id })
            timeline.tracks.removeAll { ids.contains($0.id) && $0.clips.isEmpty }
            createdTracks = []
            timeline.reloadTrackIndex()
        }
        timeline.recalculateDuration()
        onUndo?()
        wasAdded = false
    }
}

/// Puts a whole track (duplicate / paste track) into the timeline at `index`, as one undo step. Undo takes the SAME track object
/// out again; redo puts it back, so later commands that hold its clips still point at the right objects.
final class InsertTrackCommand: EditCommand {
    let timeline: EditingView.Timeline
    let track: EditingView.Track
    let index: Int
    var onUndo: (() -> Void)?
    private var wasInserted = false
    
    init(timeline: EditingView.Timeline, track: EditingView.Track, at index: Int, onUndo: (() -> Void)? = nil) {
        self.timeline = timeline
        self.track = track
        self.index = index
        self.onUndo = onUndo
    }
    
    var description: String { "Insert Track \(index + 1)" }
    
    func execute() {
        guard !wasInserted else { return }
        timeline.tracks.insert(track, at: max(0, min(index, timeline.tracks.count)))
        timeline.reloadTrackIndex()
        timeline.recalculateDuration()
        wasInserted = true
    }
    
    func undo() {
        guard wasInserted else { return }
        onUndo?()
        timeline.tracks.removeAll { $0.id == track.id }
        timeline.reloadTrackIndex()
        timeline.recalculateDuration()
        wasInserted = false
    }
}

/// Equivalent of BatchCommand.java — groups several commands so multi-select
/// delete/clone undoes and redoes as one user-visible action.
final class BatchCommand: EditCommand {
    private var commands: [EditCommand] = []
    let batchDescription: String

    init(_ description: String) {
        self.batchDescription = description
    }

    func add(_ command: EditCommand) {
        commands.append(command)
    }

    var isEmpty: Bool { commands.isEmpty }
    var commandCount: Int { commands.count }

    var description: String { "\(batchDescription) (\(commands.count) operations)" }

    func execute() {
        for cmd in commands { cmd.execute() }
    }

    func undo() {
        for cmd in commands.reversed() { cmd.undo() }
    }
}

/// Equivalent of ClipPropertyCommand.java — generic single-property change with a
/// caller-supplied setter, for wiring up property editors (sliders, pickers, etc.)
/// to undo/redo without a bespoke command type each time.
final class ClipPropertyCommand<T>: EditCommand {
    let clip: EditingView.Clip
    let propertyName: String
    let oldValue: T
    let newValue: T
    let setter: (EditingView.Clip, T) -> Void

    init(clip: EditingView.Clip, propertyName: String, oldValue: T, newValue: T, setter: @escaping (EditingView.Clip, T) -> Void) {
        self.clip = clip
        self.propertyName = propertyName
        self.oldValue = oldValue
        self.newValue = newValue
        self.setter = setter
    }

    var description: String { "Change \(propertyName): \(clip.clipName)" }

    func execute() { setter(clip, newValue) }
    func undo() { setter(clip, oldValue) }
}

/// Drop step of Android's clip drag (EditingActivity.handleClipInteraction, ACTION_UP):
/// new start time + new track, then re-sort and recompute the timeline end. Android has no undo
/// for it; here a drag is a single undoable step.
final class MoveClipCommand: EditCommand {
    private let timeline: EditingView.Timeline
    private let clip: EditingView.Clip
    private let fromStart: Float
    private let fromTrack: Int
    private let toStart: Float
    private let toTrack: Int
    
    init(timeline: EditingView.Timeline, clip: EditingView.Clip,
         fromStart: Float, fromTrack: Int, toStart: Float, toTrack: Int) {
        self.timeline = timeline
        self.clip = clip
        self.fromStart = fromStart
        self.fromTrack = fromTrack
        self.toStart = toStart
        self.toTrack = toTrack
    }
    
    var description: String { "Move Clip: \(clip.clipName)" }
    
    func execute() { apply(start: toStart, track: toTrack) }
    func undo() { apply(start: fromStart, track: fromTrack) }
    
    private func apply(start: Float, track: Int) {
        clip.startTime = start
        timeline.moveClip(clip, toTrackIndex: track)     // no-op when the track doesn't change
        if timeline.tracks.indices.contains(clip.trackIndex) {
            timeline.tracks[clip.trackIndex].sortClips()
        }
        timeline.recalculateDuration()
    }
}
