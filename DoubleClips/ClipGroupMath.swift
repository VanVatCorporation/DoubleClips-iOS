import Foundation

/// Pure maths for moving a GROUP of selected clips and for pasting one — the Swift twin of Desktop's `ClipGroupMath`.
///
/// Group-move rules:
///  - The whole group shifts by the same time delta and the same track delta, so every clip keeps its place relative to
///    the others (clip A on track 1 + clip B on track 2 stay one track apart wherever they go).
///  - Upward the group stops when its TOPMOST clip reaches track 0; downward when its lowest clip reaches the last track
///    (`maxNewRows` lets a caller allow rows below the timeline, Desktop creates the tracks on drop).
///  - Time never goes below 0: the EARLIEST clip stops at 0 and the others follow.
enum ClipGroupMath {
    /// - Parameters:
    ///   - requestedDelta: pointer track - anchor track
    ///   - minTrack / maxTrack: topmost / bottommost track index in the group
    ///   - trackCount: tracks that exist right now
    ///   - maxNewRows: rows below the last track the group may reach (0 = stay on existing tracks)
    static func clampTrackDelta(_ requestedDelta: Int, minTrack: Int, maxTrack: Int, trackCount: Int, maxNewRows: Int = 0) -> Int {
        let lo = -minTrack
        let hi = max(0, (trackCount - 1 + maxNewRows) - maxTrack)
        return max(lo, min(hi, requestedDelta))
    }
    
    /// Keep the group's earliest clip at or after 0 s.
    static func clampTimeDelta(_ requested: Float, groupMinStart: Float) -> Float {
        max(requested, -groupMinStart)
    }
    
    /// Where to put a pasted group: how far to shift its times and tracks.
    /// - Parameters:
    ///   - groupMinStart: earliest start among the copied clips
    ///   - groupMinTrack: topmost track among the copied clips
    ///   - anchorStart: where the earliest pasted clip should start
    ///   - baseTrack: where the topmost pasted clip should land
    static func planPaste(groupMinStart: Float, groupMinTrack: Int, anchorStart: Float, baseTrack: Int) -> (timeShift: Float, trackShift: Int) {
        (timeShift: anchorStart - groupMinStart, trackShift: max(0, baseTrack) - groupMinTrack)
    }
}
