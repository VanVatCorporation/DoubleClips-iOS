import SwiftUI
import UIKit

/// Where feedback goes: the project's GitHub issues, or an email (Android: FeedbackLinks.java, Desktop: FeedbackLinks).
enum Feedback {
    static let issuesURL = URL(string: "https://github.com/VanVatCorporation/DoubleClips/issues")!
    static let emails = ["contact@vanvatcorp.com", "trollchannel199@gmail.com"]

    /// The app and phone details that go at the bottom of a report (a bug report needs them).
    static var details: String {
        let version = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "?"
        let build = Bundle.main.infoDictionary?["CFBundleVersion"] as? String ?? "?"
        return "DoubleClips \(version) (\(build)), iOS \(UIDevice.current.systemVersion), \(UIDevice.current.model)"
    }

    /// A new email to both addresses, with the details already in the body.
    static var mailURL: URL? {
        var parts = URLComponents()
        parts.scheme = "mailto"
        parts.path = emails.joined(separator: ",")
        parts.queryItems = [
            URLQueryItem(name: "subject", value: L("DoubleClips feedback")),
            URLQueryItem(name: "body", value: "\n\n---\n" + details)
        ]
        return parts.url
    }

    /// Opens the mail app. With no mail account set up the address is copied instead, and `fallback` gets a line that says so.
    static func openMail(_ url: URL?, fallback: @escaping (String) -> Void) {
        guard let url else { return }
        UIApplication.shared.open(url) { opened in
            guard !opened else { return }
            UIPasteboard.general.string = emails.joined(separator: ", ")
            fallback(L("No mail app is set up on this device. The addresses were copied."))
        }
    }

    // MARK: - Reporting what somebody posted
    //
    // Reports go to the server (ReportAssetSheet, ReportPostSheet). These emails are for when it cannot take one: signed out, or a server
    // without the report routes of templates and comments. They carry everything needed to find the post.

    static func reportURL(template: TemplateData) -> URL? {
        report(L("Report a template"), ["Template: \(template.templateTitle)", "ID: \(template.templateId)", "Author: @\(template.templateAuthor)"])
    }

    static func reportURL(comment: TemplateCommentItem, on template: TemplateData) -> URL? {
        report(L("Report a comment"), ["Comment: \(comment.text.prefix(500))", "Comment ID: \(comment.id)", "Author: @\(comment.username)",
                                       "Template ID: \(template.templateId)"])
    }

    private static func report(_ subject: String, _ lines: [String]) -> URL? {
        var parts = URLComponents()
        parts.scheme = "mailto"
        parts.path = emails[0]
        parts.queryItems = [URLQueryItem(name: "subject", value: subject),
                            URLQueryItem(name: "body", value: L("What is wrong with it?") + "\n\n\n---\n" + lines.joined(separator: "\n") + "\n" + details)]
        return parts.url
    }
}
