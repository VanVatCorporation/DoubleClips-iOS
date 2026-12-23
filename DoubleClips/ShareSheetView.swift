import SwiftUI
import UIKit

/// What the share sheet is open for: a template or an asset.
struct SharedPost: Identifiable {
    /// What the share is counted for: a template id, or "asset-<id>" (what the server calls an asset where it counts both).
    let id: String
    let title: String
    /// The page anyone can open.
    let link: URL

    init?(template: TemplateData) {
        guard let link = URL(string: "https://app.vanvatcorp.com/double-clips/templates/" + template.templateId) else { return nil }
        id = template.templateId
        title = template.templateTitle
        self.link = link
    }

    init?(asset: CommunityAsset) {
        guard let link = URL(string: "https://app.vanvatcorp.com/double-clips/assets/" + asset.id) else { return nil }
        id = "asset-" + asset.id
        title = asset.title
        self.link = link
    }

    fileprivate var text: String { title.isEmpty ? link.absoluteString : title + "\n" + link.absoluteString }
}

/// Another button of the sheet's second row; it runs once the sheet has closed.
struct ShareAction {
    let title: LocalizedStringKey
    let icon: String
    let run: () -> Void
}

/// "Send to": sends the link of a template or an asset to another app. The apps people use most come first (those on this phone), "More" opens
/// the system's own sheet, and a second row holds what else can be done with the post. A share counts once an app was opened with the link,
/// the system's sheet reports that it was sent, or the link was copied; closing a sheet doesn't.
struct ShareSheetView: View {
    let post: SharedPost
    var actions: [ShareAction] = []
    /// The server's new count.
    var onCounted: (Int) -> Void = { _ in }

    @Environment(\.dismiss) private var dismiss
    @State private var showSystemSheet = false
    @State private var copied = false
    @State private var afterClosing: (() -> Void)?

    private struct Target: Identifiable {
        let name: String, icon: String, color: Color, url: URL
        var id: String { name }
    }

    /// The addresses these apps take a text or a link at. Info.plist lists the schemes, or iOS says none of them is installed.
    private var targets: [Target] {
        var allowed = CharacterSet.urlQueryAllowed
        allowed.remove(charactersIn: "&=+?#/:")
        let text = post.text.addingPercentEncoding(withAllowedCharacters: allowed) ?? ""
        let link = post.link.absoluteString.addingPercentEncoding(withAllowedCharacters: allowed) ?? ""
        let title = post.title.addingPercentEncoding(withAllowedCharacters: allowed) ?? ""
        let all: [(String, String, Color, String)] = [
            ("Instagram", "camera.fill", Color(red: 0.84, green: 0.16, blue: 0.46), "instagram://sharesheet?text=\(text)"),
            ("WhatsApp", "phone.bubble.fill", Color(red: 0.15, green: 0.69, blue: 0.33), "whatsapp://send?text=\(text)"),
            ("Messenger", "bolt.horizontal.circle.fill", Color(red: 0.0, green: 0.47, blue: 1.0), "fb-messenger://share?link=\(link)"),
            ("Telegram", "paperplane.fill", Color(red: 0.13, green: 0.62, blue: 0.85), "tg://msg_url?url=\(link)&text=\(title)"),
            // Facebook has no address of its own for a link: its share page opens (in the app where the app takes it over)
            ("Facebook", "f", Color(red: 0.09, green: 0.47, blue: 0.95), "https://www.facebook.com/sharer/sharer.php?u=\(link)")
        ]
        return all.compactMap { name, icon, color, address in
            guard let url = URL(string: address), url.scheme == "https" || UIApplication.shared.canOpenURL(url) else { return nil }
            return Target(name: name, icon: icon, color: color, url: url)
        }
    }

    var body: some View {
        VStack(spacing: 14) {
            Text("Send to").font(.headline).padding(.top, 22)
            row {
                ForEach(targets) { target in
                    button(Text(verbatim: target.name), icon: target.icon, tint: .white, fill: target.color) { open(target) }
                }
                button(Text("More"), icon: "ellipsis") { showSystemSheet = true }
            }
            row {
                button(copied ? Text("Copied") : Text("Copy link"), icon: copied ? "checkmark" : "link") { copy() }
                ForEach(actions.indices, id: \.self) { i in
                    button(Text(actions[i].title), icon: actions[i].icon) { afterClosing = actions[i].run; dismiss() }
                }
            }
            Button("Cancel") { dismiss() }
                .frame(maxWidth: .infinity, minHeight: 48)
        }
        .padding(.bottom, 8)
        .presentationDetents([.height(330)])
        .presentationDragIndicator(.hidden)
        .sheet(isPresented: $showSystemSheet) {
            SystemShareSheet(items: [post.text]) { sent in
                showSystemSheet = false
                if sent { count(); dismiss() }
            }
            .presentationDetents([.medium, .large])
        }
        .onDisappear { afterClosing?(); afterClosing = nil }
    }

    private func row<Content: View>(@ViewBuilder _ content: () -> Content) -> some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(alignment: .top, spacing: 4) { content() }.padding(.horizontal, 12)
        }
    }

    private func button(_ title: Text, icon: String, tint: Color = .primary, fill: Color = .mdSurfaceContainerHigh, run: @escaping () -> Void) -> some View {
        Button(action: run) {
            VStack(spacing: 6) {
                Group {
                    if icon == "f" { Text(verbatim: "f").font(.system(size: 34, weight: .heavy, design: .rounded)) }   // no symbol looks like Facebook's
                    else { Image(systemName: icon).font(.system(size: 22, weight: .medium)) }
                }
                    .foregroundColor(tint)
                    .frame(width: 54, height: 54)
                    .background(fill, in: Circle())
                title.font(.system(size: 12)).foregroundColor(.secondary).lineLimit(2).multilineTextAlignment(.center)
            }
            .frame(width: 80)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    private func open(_ target: Target) {
        UIApplication.shared.open(target.url) { opened in
            if opened { count(); dismiss() } else { showSystemSheet = true }
        }
    }

    private func copy() {
        UIPasteboard.general.url = post.link
        guard !copied else { return }
        copied = true
        count()
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.9) { dismiss() }
    }

    private func count() {
        let id = post.id, tell = onCounted
        Task { if let n = await TemplateAPI.postShare(id) { tell(n) } }
    }
}

/// The system's sheet, which says whether something was sent.
private struct SystemShareSheet: UIViewControllerRepresentable {
    let items: [Any]
    let done: (Bool) -> Void

    func makeUIViewController(context: Context) -> UIActivityViewController {
        let controller = UIActivityViewController(activityItems: items, applicationActivities: nil)
        controller.completionWithItemsHandler = { _, sent, _, _ in done(sent) }
        return controller
    }

    func updateUIViewController(_ controller: UIActivityViewController, context: Context) {}
}
