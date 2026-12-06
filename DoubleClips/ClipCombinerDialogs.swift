import SwiftUI

// MARK: - Join: the two questions the editor can ask
//
// 1. "These clips can't be joined" (a hard rule of `ClipCombiner` said no): an alert with the reason, nothing to decide.
// 2. "The two clips look different": ONE question for all the differences: the first clip's look, the second's, hold at the cut,
//    or cancel (dismissing the sheet is cancel too).

extension ClipCombiner {
    
    /// A join waiting for the person's answer.
    struct Request: Identifiable {
        let id = UUID()
        let left: Clip
        let right: Clip
        let plan: Plan
        /// The joined clip would not run into the next clip with the first / second clip's look (a look can change the speed, so the length).
        let firstFits: Bool
        let secondFits: Bool
        
        /// The list of differences, the question, and why an option is greyed out.
        var summary: String {
            var lines = [L("These differ where the two clips meet:")]
            lines.append(contentsOf: plan.differences.map { "• \($0.label)" })
            lines.append("")
            lines.append(L("Which look should the joined clip have?"))
            if !firstFits || !secondFits { lines.append(""); lines.append(L("The joined clip would run into the next clip.")) }
            if !plan.canHold { lines.append(""); lines.append(L("Only things that can be keyframed (position, scale, opacity, volume, speed...) can be held.")) }
            return lines.joined(separator: "\n")
        }
    }
}

struct JoinDialogs: ViewModifier {
    @Binding var request: ClipCombiner.Request?
    @Binding var notice: String?
    var onChoose: (ClipCombiner.Request, ClipCombiner.Policy) -> Void
    
    func body(content: Content) -> some View {
        content
            .alert(L("These clips can't be joined"), isPresented: Binding(get: { notice != nil }, set: { if !$0 { notice = nil } })) {
                Button("OK", role: .cancel) { }
            } message: {
                Text(notice ?? "")
            }
            .confirmationDialog(L("The two clips look different"),
                                isPresented: Binding(get: { request != nil }, set: { if !$0 { request = nil } }),
                                titleVisibility: .visible, presenting: request) { req in
                Button(L("Use the first clip")) { onChoose(req, .first) }
                    .disabled(!req.firstFits)
                Button(L("Use the second clip")) { onChoose(req, .second) }
                    .disabled(!req.secondFits)
                Button(L("Hold at the cut")) { onChoose(req, .hold) }
                    .disabled(!req.plan.canHold)
                Button(L("Cancel"), role: .cancel) { }
            } message: { req in
                Text(req.summary)
            }
    }
}

// MARK: - Accidental home-swipe guard (editor only)

extension View {
    /// Asks iOS to ask twice before taking the bottom-edge swipe (iOS 16+; earlier versions simply keep the normal behaviour).
    @ViewBuilder
    func deferBottomSystemGesture(_ on: Bool) -> some View {
        if #available(iOS 16.0, *), on {
            self.defersSystemGestures(on: .bottom)
        } else {
            self
        }
    }
}
