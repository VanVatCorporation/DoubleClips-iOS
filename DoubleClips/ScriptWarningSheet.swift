import SwiftUI
import Combine

/// Every apply of a script from Assets goes through this: a CAUTION and a CRITICAL warning, the formulas it will set, and an Apply
/// button that stays disabled while a countdown (10, 9, 8...) runs (Advanced editing, experimental).
struct ScriptWarningSheet: View {
    static let countdownSeconds = 10

    let script: ScriptAsset
    let clipName: String
    let onApply: () -> Void
    let onCancel: () -> Void

    @State private var left = ScriptWarningSheet.countdownSeconds
    private let tick = Timer.publish(every: 1, on: .main, in: .common).autoconnect()

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    Text(String(format: L("Apply “%@” to “%@”?"), script.name, clipName))
                        .font(.headline)
                    warning(color: .yellow, head: "CAUTION",
                            body: "A script replaces the values of the properties it lists with formulas. Those properties will follow the formulas instead of what you set by hand. You can undo it, or clear the formulas later in the clip's Formulas section.")
                    warning(color: .red, head: "CRITICAL WARNING",
                            body: "This script was written by someone else. Only apply scripts you trust. Scripts are experimental: a script can make a project look wrong or break it. It cannot read your files or use the network, but it can change how the clip looks. Back up your project first.")
                    Text("It will set:").font(.subheadline.bold())
                    ForEach(Array(script.formulas.enumerated()), id: \.offset) { _, f in
                        Text("\(f.key)  =  \(f.source)")
                            .font(.system(size: 12, design: .monospaced))
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                }
                .padding()
            }
            .navigationTitle("Apply script")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel", action: onCancel) }
                ToolbarItem(placement: .confirmationAction) {
                    Button(left > 0 ? "\(L("Apply")) (\(left))" : L("Apply"), action: onApply).disabled(left > 0)
                }
            }
            .onReceive(tick) { _ in if left > 0 { left -= 1 } }
        }
        .interactiveDismissDisabled(true)
    }

    private func warning(color: Color, head: String, body: String) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(LocalizedStringKey(head)).font(.subheadline.bold()).foregroundColor(color)
            Text(LocalizedStringKey(body)).font(.footnote)
        }
        .padding(10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color.gray.opacity(0.15))
        .overlay(Rectangle().fill(color).frame(width: 4), alignment: .leading)
    }
}
