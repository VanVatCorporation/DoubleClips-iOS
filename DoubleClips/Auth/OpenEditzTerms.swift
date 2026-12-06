import Combine
import SwiftUI

// The Terms of Service of OpenEditz (key `doubleclips.tos`, plus the master Privacy Policy), asked right after the user signs in and
// when a saved session is restored: if the account has not accepted the current terms, a popup shows. Accepting continues;
// declining signs the user out, because the online features (captions, translation, Drive) need the terms. A user who accepted is not
// asked again until new terms are published: then the services answer `403 tos_required` and the app asks again (`ensureAccepted(force:)`).
//
// The signed-out editor needs nothing: it sends no account data. A network failure never blocks anyone: the check is repeated the
// next time (the server enforces the terms on the online services anyway).
//
// Routes: the backend's `/api/v2/legal` on app.vanvatcorp.com, signed with the account JWT (the same one the Drive API takes). The Drive
// app's own terms (drive.tos) are a separate popup, in the Storage tab.

@MainActor
final class OpenEditzTerms: ObservableObject {
    static let shared = OpenEditzTerms()

    static let root = URL(string: "https://app.vanvatcorp.com")!

    /// Non-nil while the popup has to be on screen (see `OpenEditzTermsGate`).
    @Published private(set) var pending: LegalStatus?

    private let client = DriveClient(endpoints: DriveEndpoints(drive: OpenEditzTerms.root),
                                     tokenProvider: { DoubleClipsDrive.sessionToken() })
    /// Who is known to have accepted the current terms in this run of the app.
    private var acceptedFor: String?
    private var inFlight = false
    private var waiting: [CheckedContinuation<Bool, Never>] = []

    private init() {}

    // MARK: - Pages and documents

    /// OpenEditz's pages live under /double-clips: /double-clips/terms and /double-clips/privacy.
    static func pageURL(slug: String, lang: String?) -> URL {
        let base = root.appendingPathComponent("double-clips").appendingPathComponent(slug)
        guard var c = URLComponents(url: base, resolvingAgainstBaseURL: false) else { return base }
        if let lang, !lang.isEmpty { c.queryItems = [URLQueryItem(name: "lang", value: lang)] }
        return c.url ?? base
    }

    func document(key: String, lang: String?) async throws -> LegalDocument {
        try await client.legalDocument(key: key, lang: lang)
    }

    func accept(versions: [String: String], lang: String) async throws -> LegalStatus {
        try await client.acceptLegal(versions: versions, lang: lang)
    }

    // MARK: - The check

    /// Makes sure the signed-in user accepted the current terms. True when they can go on (accepted, nothing to accept, nobody signed in,
    /// or the check could not be made) and false when they declined and were signed out. Calls made while a check runs share its answer.
    /// `force` ignores what was already accepted in this run: for a service that answered `tos_required`, which means new terms were
    /// published since.
    @discardableResult
    func ensureAccepted(force: Bool = false) async -> Bool {
        guard let who = identity() else { return true }
        if force { acceptedFor = nil }
        if who == acceptedFor { return true }
        return await withCheckedContinuation { (cont: CheckedContinuation<Bool, Never>) in
            waiting.append(cont)
            guard !inFlight else { return }
            inFlight = true
            Task { await self.read(for: who) }
        }
    }

    private func read(for who: String) async {
        var status: LegalStatus?
        do { status = try await client.openEditzLegalStatus(lang: AppLanguage.currentCode) }
        catch { status = nil }                      // offline or a server hiccup: let them in, ask next time
        guard let st = status else { finish(true, nil); return }
        if !st.required { finish(true, who); return }
        // A sheet that is closing (the sign-in screen) would refuse a second presentation: give it a moment.
        try? await Task.sleep(nanoseconds: 600_000_000)
        pending = st
    }

    /// The popup's "Continue" worked: read the status again (new terms may have been published meanwhile, then the popup shows those).
    func gateAccepted() async {
        let who = identity()
        var next: LegalStatus?
        do { next = try await client.openEditzLegalStatus(lang: AppLanguage.currentCode) }
        catch { next = nil }
        if let next, next.required { pending = next; return }
        finish(true, who)
    }

    /// The popup's "Decline and sign out".
    func gateDeclined() async {
        await withCheckedContinuation { (done: CheckedContinuation<Void, Never>) in
            AuthRepository.shared.logout { _ in done.resume() }
        }
        finish(false, nil)
    }

    private func finish(_ ok: Bool, _ acceptedUser: String?) {
        if let acceptedUser { acceptedFor = acceptedUser }
        pending = nil
        inFlight = false
        let callbacks = waiting
        waiting = []
        for c in callbacks { c.resume(returning: ok) }
    }

    /// Who is signed in: the account id, or just "a session" while the profile has not been read yet. nil = nobody.
    private func identity() -> String? {
        guard DoubleClipsDrive.sessionToken() != nil else { return nil }
        let user = AuthRepository.shared.currentUser
        return user?.id ?? user?.username ?? "session"
    }
}

extension DriveClient {
    /// What the signed-in user still has to accept for OpenEditz (GET /api/v2/legal/status). nil = there is no valid session (401).
    func openEditzLegalStatus(lang: String?) async throws -> LegalStatus? {
        struct R: Decodable { let status: LegalStatus }
        let req = try makeRequest("GET", "/status", query: ["lang": lang], prefix: "api/v2/legal")
        let (data, response) = try await session.data(for: req)
        if (response as? HTTPURLResponse)?.statusCode == 401 { return nil }
        try check(response, data)
        return try JSONDecoder.drive.decode(R.self, from: data).status
    }
}

// MARK: - The popup

/// Shows the OpenEditz terms popup on top of whatever is on screen while `OpenEditzTerms.pending` is set. Put it on the root and on
/// every screen that presents its own full-screen cover or sheet (the editor, the Captions / Translate sheets): iOS only lets the
/// topmost one present, the others stay quiet.
struct OpenEditzTermsGate: ViewModifier {
    @ObservedObject private var terms = OpenEditzTerms.shared

    func body(content: Content) -> some View {
        content.fullScreenCover(isPresented: Binding(get: { terms.pending != nil }, set: { _ in })) {
            if let status = terms.pending {
                TermsGateView(
                    status: status,
                    loadDocument: { key, lang in try await terms.document(key: key, lang: lang) },
                    accept: { versions, lang in try await terms.accept(versions: versions, lang: lang) },
                    pageURL: { slug, lang in OpenEditzTerms.pageURL(slug: slug, lang: lang) },
                    onAccepted: { await terms.gateAccepted() },
                    subtitle: AppLanguage.currentCode == "vi"
                        ? "Vui lòng đọc và chấp nhận Điều khoản dịch vụ và Chính sách bảo mật để sử dụng tài khoản OpenEditz của bạn."
                        : "Please read and accept the Terms of Service and Privacy Policy to use your OpenEditz account.",
                    onDecline: { await terms.gateDeclined() })
            }
        }
    }
}

extension View {
    func openEditzTerms() -> some View { modifier(OpenEditzTermsGate()) }
}
