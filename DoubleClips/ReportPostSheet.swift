import SwiftUI

/// A template or a comment that somebody wants to report.
enum ReportedPost: Identifiable {
    case template(TemplateData)
    case comment(TemplateCommentItem, on: TemplateData)

    var id: String {
        switch self {
        case .template(let t): return "template:" + t.templateId
        case .comment(let c, _): return "comment:" + c.id
        }
    }

    /// The email that says the same, for when the server cannot take the report.
    @MainActor var mailURL: URL? {
        switch self {
        case .template(let t): return Feedback.reportURL(template: t)
        case .comment(let c, let t): return Feedback.reportURL(comment: c, on: t)
        }
    }

    fileprivate var title: LocalizedStringKey {
        switch self {
        case .template: return "Report a template"
        case .comment: return "Report a comment"
        }
    }
}

extension View {
    /// Set `post` to report it: the form when signed in, an email otherwise (the server only takes reports from an account).
    func reportSheet(_ post: Binding<ReportedPost?>, note: Binding<String?>) -> some View {
        modifier(ReportPostModifier(post: post, note: note))
    }
}

private struct ReportPostModifier: ViewModifier {
    @Binding var post: ReportedPost?
    @Binding var note: String?
    @State private var asking: ReportedPost?
    @State private var mailAfterClosing: ReportedPost?

    func body(content: Content) -> some View {
        content
            .onChange(of: post?.id) { _ in
                guard let asked = post else { return }
                post = nil
                if DoubleClipsDrive.sessionToken() == nil { mail(asked) } else { asking = asked }
            }
            .sheet(item: $asking, onDismiss: {
                if let waiting = mailAfterClosing { mailAfterClosing = nil; mail(waiting) }
            }) { asked in
                ReportPostSheet(post: asked) { mailAfterClosing = asked }
            }
    }

    private func mail(_ post: ReportedPost) { Feedback.openMail(post.mailURL) { note = $0 } }
}

private struct ReportPostSheet: View {
    let post: ReportedPost
    /// The server cannot take it (it has no such route yet, or the session ended): send the email once this form is closed.
    let useMail: () -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var reason = "inappropriate"
    @State private var note = ""
    @State private var sending = false
    @State private var errorText: String?
    @State private var sent = false

    private let reasons: [(String, String)] = [
        ("inappropriate", "Inappropriate or offensive"), ("copyright", "Copyright: not theirs to share"),
        ("spam", "Spam or misleading"), ("malware", "Harmful or broken file"), ("other", "Something else")
    ]

    var body: some View {
        NavigationStack {
            Form {
                Section("Why are you reporting this?") {
                    Picker("Reason", selection: $reason) {
                        ForEach(reasons, id: \.0) { Text(LocalizedStringKey($0.1)).tag($0.0) }
                    }
                    .pickerStyle(.inline).labelsHidden()
                }
                Section("Details (optional)") {
                    TextField("What is wrong?", text: $note, axis: .vertical).lineLimit(3...6)
                }
                if let errorText { Text(errorText).foregroundColor(.red).font(.footnote) }
                Section { Text("Enough reports hide a post until it is reviewed.").font(.footnote).foregroundColor(.secondary) }
            }
            .navigationTitle(post.title)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) { Button("Send") { send() }.disabled(sending || sent) }
            }
            .alert("Thank you", isPresented: $sent) { Button("OK") { dismiss() } } message: { Text("Your report was sent.") }
        }
    }

    private func send() {
        sending = true
        errorText = nil
        Task {
            do {
                switch post {
                case .template(let t): try await ReportAPI.report(template: t.templateId, reason: reason, note: note)
                case .comment(let c, _): try await ReportAPI.report(comment: c.id, reason: reason, note: note)
                }
                sent = true
            } catch ReportAPI.Failure.unavailable {
                useMail()
                dismiss()
            } catch {
                errorText = error.localizedDescription
            }
            sending = false
        }
    }
}

/// The server's report routes (backend v2, DoubleClipsReports.cs). They need an account: the token says who reports.
@MainActor
enum ReportAPI {
    enum Failure: Error { case unavailable }

    /// Not `TemplateAPI.base`: the web server forwards only a fixed list of the old paths, and everything under this one.
    private static let base = "https://app.vanvatcorp.com/api/v2/doubleclips"

    static func report(template id: String, reason: String, note: String) async throws {
        try await post("/templates/\(id)/report", ["reason": reason, "note": note])
    }

    static func report(comment id: String, reason: String, note: String) async throws {
        try await post("/comments/\(id)/report", ["reason": reason, "note": note])
    }

    /// Tells the developers that this account hid somebody. Best effort: hiding works on the phone whatever happens here.
    static func noticeHidden(_ username: String, context: String?) {
        guard DoubleClipsDrive.sessionToken() != nil else { return }
        var body = ["username": username]
        body["context"] = context
        Task { try? await post("/people/hidden", body) }
    }

    private static func post(_ path: String, _ body: [String: String]) async throws {
        guard let url = URL(string: base + path) else { throw TemplateAPIError.badResponse }
        var request = URLRequest(url: url)
        request.addAccountToken()
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try JSONSerialization.data(withJSONObject: body)
        let (data, response) = try await TemplateAPI.session.data(for: request)
        if isUnavailable(status: (response as? HTTPURLResponse)?.statusCode ?? 0, data) { throw Failure.unavailable }
        try TemplateAPI.check(response, data)
    }

    /// 401 = the session ended. A 404 or 405 without the route's own `code` = a server that does not have the route.
    static func isUnavailable(status: Int, _ data: Data) -> Bool {
        if status == 401 { return true }
        guard status == 404 || status == 405 else { return false }
        return ((try? JSONSerialization.jsonObject(with: data)) as? [String: Any])?["code"] == nil
    }
}
