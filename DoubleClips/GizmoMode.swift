import Combine
import SwiftUI

/// What the handles on the preview do for the selected clip: move / scale its box, or pull its corners into a perspective. The pivot's
/// cross is there in both. The clip editor sets it, the preview's gesture layer reads it. It belongs to one clip: any other clip has the plain box.
final class GizmoModeState: ObservableObject {
    enum Mode: Int, CaseIterable { case box, perspective }
    
    static let shared = GizmoModeState()
    @Published private(set) var mode = Mode.box
    @Published private(set) var clipID: UUID?
    
    func set(_ mode: Mode, for id: UUID) {
        self.mode = mode
        clipID = mode == .box ? nil : id
    }
    
    func mode(for id: UUID?) -> Mode { id != nil && id == clipID ? mode : .box }
}
