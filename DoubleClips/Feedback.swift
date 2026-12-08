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
}
