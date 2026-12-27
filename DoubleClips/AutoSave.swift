import SwiftUI
import UIKit

/// Settings > "Auto-save": the project is written once nothing was done in the editor for the chosen time.
enum AutoSave {
    static let key = "auto_save"
    static let secondsKey = "auto_save_seconds"
    static let defaultSeconds = 3.0
    static let range = 1.0...600.0
    
    static var isOn: Bool { UserDefaults.standard.object(forKey: key) as? Bool ?? true }
    static var seconds: Double {
        guard let v = UserDefaults.standard.object(forKey: secondsKey) as? Double, v.isFinite else { return defaultSeconds }
        return min(max(v, range.lowerBound), range.upperBound)
    }
}

/// Knows when the screen was last touched while the editor is open, without taking part in any gesture. Sheets and full-screen covers
/// (crop, motion tracking...) are in the same window, so touches there count too.
final class EditorActivity {
    static let shared = EditorActivity()
    private(set) var last = Date()
    var isTouching: Bool { recognizer.touching }
    private let recognizer = TouchWatcher()
    
    /// An edit or a touch: auto-save's wait starts over.
    func note() { last = Date() }
    
    func start() {
        let windows = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.flatMap(\.windows)
        guard recognizer.view == nil, let window = windows.first(where: \.isKeyWindow) ?? windows.first else { return }
        window.addGestureRecognizer(recognizer)
    }
    
    func stop() { recognizer.view?.removeGestureRecognizer(recognizer) }
    
    private final class TouchWatcher: UIGestureRecognizer, UIGestureRecognizerDelegate {
        private(set) var touching = false
        
        init() {
            super.init(target: nil, action: nil)
            cancelsTouchesInView = false
            delaysTouchesBegan = false
            delaysTouchesEnded = false
            delegate = self
        }
        
        private func seen(_ held: Bool) {
            touching = held
            EditorActivity.shared.note()
        }
        
        override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent) { seen(true) }
        override func touchesMoved(_ touches: Set<UITouch>, with event: UIEvent) { seen(true) }
        override func touchesEnded(_ touches: Set<UITouch>, with event: UIEvent) { if numberOfTouches <= touches.count { seen(false); state = .failed } }
        override func touchesCancelled(_ touches: Set<UITouch>, with event: UIEvent) { seen(false); state = .failed }
        override func reset() { touching = false }
        override func canPrevent(_ other: UIGestureRecognizer) -> Bool { false }
        override func canBePrevented(by other: UIGestureRecognizer) -> Bool { false }
        func gestureRecognizer(_ g: UIGestureRecognizer, shouldRecognizeSimultaneouslyWith other: UIGestureRecognizer) -> Bool { true }
    }
}
