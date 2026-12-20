import SwiftUI

/// The account pages of the website. An account is made and deleted there; the app links straight to each page (5.1.1(v)).
enum AccountLinks {
    static let register = URL(string: "https://account.vanvatcorp.com/register?from=app")!   // the page then leaves out what the app has no use for
    static let delete = URL(string: "https://account.vanvatcorp.com/request-deletion/")!
}

/// Profile > Legal information.
struct LegalInfoView: View {
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            Form {
                Section("OpenEditz") {
                    Link(destination: OpenEditzTerms.pageURL(slug: "terms", lang: AppLanguage.currentCode)) { Label("Terms of Service", systemImage: "doc.text") }
                    Link(destination: OpenEditzTerms.pageURL(slug: "privacy", lang: AppLanguage.currentCode)) { Label("Privacy Policy", systemImage: "hand.raised") }
                }
                Section("VanVatDrive") {
                    Link(destination: DoubleClipsDrive.client.legalPageURL(slug: "terms", lang: nil)) { Label("Terms of Service", systemImage: "doc.text") }
                    Link(destination: DoubleClipsDrive.client.legalPageURL(slug: "privacy", lang: nil)) { Label("Privacy Policy", systemImage: "hand.raised") }
                }
                Section { NavigationLink { OpenSourceLicensesView() } label: { Text("Open-source licences") } }
            }
            .navigationTitle("Legal information")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .cancellationAction) { Button("Close") { dismiss() } } }
        }
    }
}
