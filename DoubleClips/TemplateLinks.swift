import SwiftUI
import UIKit
import Combine

// MARK: - Links to a template
//
// openeditz://template/<id> is what the web's "Open in OpenEditz" button opens (the scheme is in Info.plist); the address of the
// template's page on the web is understood too. The same on Android (TemplateLink) and Desktop (AppLinks). Anybody can make such a
// link: it only ever names a template.

@MainActor
final class TemplateLinks {
    static let shared = TemplateLinks()
    private init() {}

    /// The template's id, or nil when it isn't a link to a template.
    static func id(of url: URL) -> String? {
        let parts = url.pathComponents.filter { $0 != "/" }
        let host = url.host()?.lowercased()
        let id: String?
        switch (url.scheme?.lowercased(), host) {
        case ("openeditz", "template"): id = parts.count == 1 ? parts[0] : nil
        case ("https", "app.vanvatcorp.com"): id = parts.count == 3 && parts[0] == "double-clips" && parts[1] == "templates" ? parts[2] : nil
        case ("https", "openeditz.vanvatcorp.com"): id = parts.count == 2 && parts[0] == "templates" ? parts[1] : nil
        default: id = nil
        }
        guard let id, id.range(of: "^[A-Za-z0-9_-]{1,64}$", options: .regularExpression) != nil else { return nil }
        return id
    }

    private weak var open: UIViewController?

    /// Fetches the template and shows its preview over whatever is on screen (an open project stays as it is). False = not such a link.
    func receive(_ url: URL) -> Bool {
        guard let id = Self.id(of: url) else { return false }
        Task {
            do {
                let template = try await TemplateAPI.fetchOne(id)
                let pager = TemplatePager()
                pager.start(with: template)
                await show(UIHostingController(rootView: LinkedTemplateView(pager: pager) { [weak self] in self?.open?.dismiss(animated: true) }))
            } catch {
                let alert = UIAlertController(title: L("Couldn't open the template"), message: error.localizedDescription, preferredStyle: .alert)
                alert.addAction(UIAlertAction(title: L("OK"), style: .default))
                await top()?.present(alert, animated: true)
            }
        }
        return true
    }

    private func show(_ controller: UIViewController) async {
        if let open, open.presentingViewController != nil {          // another link's template: this one takes its place
            await withCheckedContinuation { done in open.presentingViewController?.dismiss(animated: false) { done.resume() } }
        }
        controller.modalPresentationStyle = .fullScreen
        open = controller
        await top()?.present(controller, animated: true)
    }

    /// The controller in front. The app may just be starting, or a popup may be on its way in or out: waits for it (3 s at most).
    private func top() async -> UIViewController? {
        for _ in 0..<30 {
            let window = UIApplication.shared.connectedScenes.compactMap { ($0 as? UIWindowScene)?.keyWindow }.first
            var controller = window?.rootViewController
            while let next = controller?.presentedViewController, !next.isBeingDismissed { controller = next }
            if let controller, controller.viewIfLoaded?.window != nil, controller.presentedViewController == nil, !controller.isBeingPresented { return controller }
            try? await Task.sleep(nanoseconds: 100_000_000)
        }
        return nil
    }
}

/// The preview in a page of its own; after the linked template the feed goes on.
private struct LinkedTemplateView: View {
    @ObservedObject var pager: TemplatePager
    let close: () -> Void
    @AppStorage(AppLanguage.storageKey) private var appLanguage: String = AppLanguage.system

    var body: some View {
        NavigationStack { TemplatePreviewView(pager: pager) }
            .environment(\.locale, AppLanguage.locale(for: appLanguage))
            // "Open as a project": HomeView opens it, below this page.
            .onReceive(AppNotifications.shared.projectOpened) { close() }
    }
}
