import SwiftUI
import UIKit
import Combine

// MARK: - Scrolling at the timeline's edges while something is dragged
//
// A clip held at the left or right edge of the timeline scrolls it: ClipLongPressHandler (EditingView+ClipDrag.swift) for a clip
// that is moved, `TimelineTrimScroller` here for a trim handle. Android: EditingActivity.trimHandleMoved, Desktop:
// EditorWindow.scrollForTrim.

/// The track area ends with the last clip. While a clip or a trim handle is dragged past that, the area grows by this.
final class TimelineEdgeRoom: ObservableObject {
    static let shared = TimelineEdgeRoom()
    /// The track area reaches at least this far (seconds); 0 = as long as the project.
    @Published private(set) var seconds: Double = 0
    
    /// Room for something that ends at `end`, in big steps: every change lays the timeline out again.
    func need(_ end: Double, project: Double, screen: Double) {
        guard end + screen > max(seconds, project) else { return }
        seconds = end + screen * 3
    }
    
    func giveBack() {
        if seconds > 0 { seconds = 0 }
        // The area may be shorter now, also because the last clip went left: UIKit doesn't pull the offset back by itself.
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) {
            guard let scroll = TimelineScrollRegistry.scrollView else { return }
            let end = max(0, scroll.contentSize.width - scroll.bounds.width)
            if scroll.contentOffset.x > end { scroll.contentOffset.x = end }
        }
    }
}

enum TimelineEdge {
    static let zone: CGFloat = 56
    /// Points a second at the very edge, for a clip or a trim handle (Android: 6 dp every 16 ms).
    static var dragSpeed: CGFloat { 375 * chosenSpeed }
    
    /// Settings > "Edge scroll speed", in percent of the normal speed.
    static let speedKey = "edge_scroll_speed"
    static let speedRange = 25.0...300.0
    static var chosenSpeed: CGFloat {
        guard let percent = UserDefaults.standard.object(forKey: speedKey) as? Double, percent.isFinite else { return 1 }
        return min(max(percent, speedRange.lowerBound), speedRange.upperBound) / 100
    }
    
    /// The time this frame stands for: screens run at 60 or 120 Hz. A hitch doesn't make the timeline jump.
    static func seconds(_ link: CADisplayLink) -> CGFloat { CGFloat(min(max(link.targetTimestamp - link.timestamp, 0), 1.0 / 30)) }
    
    /// -1 ... 1 for a finger in the left / right edge zone (or past the edge), 0 elsewhere.
    static func push(visible: CGFloat, length: CGFloat) -> CGFloat {
        if visible < zone { return -min(1, (zone - visible) / zone) }
        if visible > length - zone { return min(1, (visible - (length - zone)) / zone) }
        return 0
    }
}

/// Scrolls the timeline while a trim handle is held near its left or right edge, and keeps trimming meanwhile.
final class TimelineTrimScroller: NSObject {
    static let shared = TimelineTrimScroller()
    
    private var link: CADisplayLink?
    private var fingerX: CGFloat = 0
    /// Trims to where the finger is now and returns the edge, in points along the scroll view's content.
    private var step: (() -> CGFloat)?
    /// The offset is driven from here right now (see `TrackingHScrollView.updateUIView`).
    var isScrolling: Bool { link != nil }
    
    /// How far the timeline is scrolled: what a drag has to add to the finger's own way.
    static var offset: CGFloat { TimelineScrollRegistry.scrollView?.contentOffset.x ?? 0 }
    
    /// - Parameter fingerX: in the window.
    func moved(fingerX: CGFloat, step: @escaping () -> CGFloat) {
        self.fingerX = fingerX
        self.step = step
        _ = step()
        if push() == 0 { stop(); return }
        guard link == nil else { return }
        let link = CADisplayLink(target: self, selector: #selector(tick(_:)))
        link.add(to: .main, forMode: .common)
        self.link = link
    }
    
    func ended() {
        stop()
        step = nil
        TimelineEdgeRoom.shared.giveBack()
    }
    
    private func stop() {
        link?.invalidate()
        link = nil
    }
    
    private func visibleX(_ scroll: UIScrollView) -> CGFloat {
        scroll.convert(CGPoint(x: fingerX, y: 0), from: nil).x - scroll.contentOffset.x
    }
    
    private func push() -> CGFloat {
        guard let scroll = TimelineScrollRegistry.scrollView, scroll.window != nil else { return 0 }
        return TimelineEdge.push(visible: visibleX(scroll), length: scroll.bounds.width)
    }
    
    @objc private func tick(_ link: CADisplayLink) {
        guard let scroll = TimelineScrollRegistry.scrollView, let step else { stop(); return }
        let push = push()
        guard push != 0 else { stop(); return }
        let edge = step()
        let finger = scroll.contentOffset.x + visibleX(scroll)
        // Where the clip can't be trimmed further the edge stays behind the finger: no use scrolling on.
        guard (push > 0 ? finger - edge : edge - finger) < 40 else { return }
        let end = max(0, scroll.contentSize.width - scroll.bounds.width)
        let x = min(max(scroll.contentOffset.x + TimelineEdge.dragSpeed * TimelineEdge.seconds(link) * push, 0), end)
        guard x != scroll.contentOffset.x else { return }
        scroll.contentOffset.x = x
        _ = step()
    }
}
