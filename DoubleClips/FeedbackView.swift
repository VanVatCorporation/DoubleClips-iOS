import SwiftUI

/// Profile > Feedback: the project's GitHub issues, or an email. (Android shows its "early access" notice here and at start-up; the App Store
/// doesn't take apps that call themselves unfinished, so iOS has only the two ways to reach us.)
struct FeedbackView: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(\.openURL) private var openURL
    @State private var note: String?

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    Button { Feedback.openMail(Feedback.mailURL) { note = $0 } } label: { Label("Send an email", systemImage: "envelope") }
                    Button { openURL(Feedback.issuesURL) } label: { Label("Report on GitHub", systemImage: "arrow.up.right.square") }
                } footer: { Text(note ?? L("Tell us what went wrong or what you would like to see.")) }
            }
            .navigationTitle("Feedback")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .cancellationAction) { Button("Close") { dismiss() } } }
        }
        .presentationDetents([.medium])
    }
}
