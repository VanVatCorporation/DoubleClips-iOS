import SwiftUI
import UIKit

// MARK: - Selection rectangle ("marquee") on the timeline
//
// The touch version of the Desktop click-drag rectangle, same behaviour as Android
// (EditingActivity.armMarquee / beginMarquee / updateMarquee / endMarquee):
//
//   long press on EMPTY timeline space -> a rectangle starts under the finger (a long press on a clip
//                                         still picks the clip up, see EditingView+ClipDrag.swift)
//   drag                               -> every clip the rectangle TOUCHES is selected (like a file
//                                         manager: it does not have to be fully inside); near an edge
//                                         the timeline scrolls and the rectangle grows with it
//   in multi-select mode               -> the marquee ADDS to the current selection; otherwise it
//                                         starts a fresh one right away
//   release                            -> nothing hit: back to how it was; one clip: a normal
//                                         selection (its own toolbar); two or more: multi-select
//
// The start/update/end logic lives in EditingView.swift (it needs the private selection state);
// this file holds the pieces that need nothing private.

extension EditingView {

    /// One marquee gesture. Points are in the timeline scroll view's CONTENT coordinates
    /// (x = centerOffset + time * pps, y = trackIndex * rowHeight), like the clip ghost.
    struct MarqueeState {
        var start: CGPoint
        var current: CGPoint
        /// Selection when the gesture began (only kept in multi-select mode, where the marquee adds to it).
        let baseline: Set<UUID>
        /// Multi-select mode before the gesture: restored when nothing was hit.
        let wasMultiple: Bool
        /// Single clip / track selection before the gesture: a fresh marquee clears it, and it comes back
        /// when the rectangle ends without touching any clip.
        var previousClipID: UUID? = nil
        var previousTrackID: UUID? = nil
        /// Clips hit by the last update: the selection is only rewritten when this changes.
        var lastHits: Set<UUID> = []

        var rect: CGRect {
            CGRect(x: min(start.x, current.x), y: min(start.y, current.y),
                   width: abs(current.x - start.x), height: abs(current.y - start.y))
        }
    }

    enum MarqueeMath {
        /// Same rule as Android's `MarqueeSelection.touches`: touching is enough (edges included).
        static func touches(_ r: CGRect, clipLeft: CGFloat, clipTop: CGFloat, clipRight: CGFloat, clipBottom: CGFloat) -> Bool {
            clipRight >= r.minX && clipLeft <= r.maxX && clipBottom >= r.minY && clipTop <= r.maxY
        }

        /// Ids of the clips the rectangle touches. Clip boxes are derived from exactly the numbers
        /// `ClipGhostMath.hitTest` uses, so what you can pick up and what a marquee can hit agree.
        /// Works from the data (not from views), so clips scrolled out of sight are still found.
        static func hits(in rect: CGRect, timeline: Timeline, centerOffset: CGFloat, pps: CGFloat) -> Set<UUID> {
            var ids = Set<UUID>()
            for (row, track) in timeline.tracks.enumerated() {
                let top = CGFloat(row) * ClipGhostMath.rowHeight + ClipGhostMath.blockInset
                let bottom = top + ClipGhostMath.blockHeight
                for clip in track.clips {
                    let left = centerOffset + CGFloat(clip.startTime) * pps
                    let width = max(20, CGFloat(clip.duration) * pps)   // same minimum as ClipBlockView
                    if touches(rect, clipLeft: left, clipTop: top, clipRight: left + width, clipBottom: bottom) {
                        ids.insert(clip.id)
                    }
                }
            }
            return ids
        }
    }

    /// The rectangle itself (Android: 0x2600D4FF fill, 0xFF00D4FF 1.5 dp stroke). `rect` is in the
    /// coordinates of the track rows' overlay: origin = time 0, i.e. content x minus centerOffset.
    struct MarqueeRectView: View {
        let rect: CGRect

        private static let accent = Color(red: 0, green: 212.0 / 255.0, blue: 1)

        var body: some View {
            Rectangle()
                .fill(Self.accent.opacity(0.15))
                .overlay(Rectangle().stroke(Self.accent, lineWidth: 1.5))
                .frame(width: rect.width, height: rect.height)
                .offset(x: rect.minX, y: rect.minY)
                .allowsHitTesting(false)
        }
    }
}
