import SwiftUI
import Network

/// "Join on this network": the projects hosted nearby, or a typed address, and the join code.
struct LanJoinView: View {
    /// Makes a new project with this title.
    let create: (String) -> ProjectData?
    /// The project on this phone to open; the editor then goes live by itself.
    let onJoined: (ProjectData) -> Void

    @Environment(\.dismiss) private var dismiss
    @StateObject private var finder = LanFinder()
    @AppStorage("lan_name") private var savedName = ""
    @State private var picked: LanFinder.Found?
    @State private var address = ""
    @State private var code = ""
    @State private var name = ""
    @State private var problem: String?
    @State private var joining: Task<Void, Never>?
    @State private var lookedLong = false
    @FocusState private var codeFocused: Bool

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    ForEach(finder.found) { f in
                        Button { picked = f; address = ""; codeFocused = true } label: {
                            HStack {
                                VStack(alignment: .leading) {
                                    Text(verbatim: f.project).foregroundColor(.mdOnSurface)
                                    if !f.host.isEmpty { Text(verbatim: f.host).font(.footnote).foregroundColor(.secondary) }
                                }
                                Spacer()
                                if picked?.id == f.id { Image(systemName: "checkmark").foregroundColor(.mdPrimary) }
                            }
                        }
                        .accessibilityAddTraits(picked?.id == f.id ? .isSelected : [])
                    }
                    if finder.found.isEmpty {
                        Text(L(finder.denied ? "DoubleClips is not allowed to reach devices on this network. Allow it in Settings > Privacy & Security > Local Network."
                               : lookedLong ? "No hosted project found yet. You can type the address the host sees." : "Looking for projects hosted on this network…"))
                            .foregroundColor(.secondary)
                    }
                } header: { Text(L("Hosted on this network")) }
                Section {
                    TextField(text: $address, prompt: Text(verbatim: "192.168.1.20:17650")) { Text(L("Address")) }
                        .keyboardType(.URL).textInputAutocapitalization(.never).autocorrectionDisabled()
                        .onChange(of: address) { _, new in if !new.isEmpty { picked = nil } }
                } header: { Text(L("Address")) }
                Section {
                    TextField(text: $code, prompt: Text(verbatim: "XXXX-XXXX")) { Text(L("Join code")) }
                        .textInputAutocapitalization(.characters).autocorrectionDisabled().focused($codeFocused)
                } header: { Text(L("Join code")) } footer: { if let problem { Text(verbatim: problem).font(.callout).foregroundColor(.red) } }
                Section {
                    TextField(text: $name) { Text(L("Your name (others see it)")) }.autocorrectionDisabled()
                } header: { Text(L("Your name (others see it)")) }
            }
            .navigationTitle(Text(L("Join a project")))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button(L("Cancel")) { dismiss() } }
                ToolbarItem(placement: .confirmationAction) { Button(L(joining == nil ? "Join now" : "Joining…")) { join() }.disabled(joining != nil) }
            }
        }
        .onAppear {
            finder.start()
            if name.isEmpty { name = !savedName.isEmpty ? savedName : AuthRepository.shared.currentUser?.username ?? UIDevice.current.name }
        }
        .onDisappear { finder.stop(); joining?.cancel() }
        .task { try? await Task.sleep(for: .seconds(6)); lookedLong = true }
    }

    private func join() {
        guard let endpoint = picked.map({ finder.found.first(of: $0)?.endpoint ?? $0.endpoint }) ?? LanLink.endpoint(address) else {
            problem = L("That is not an address. It looks like 192.168.1.20:17650.")
            return
        }
        let typed = code.trimmingCharacters(in: .whitespacesAndNewlines), me = LanLink.clean(name, 40)
        guard !typed.isEmpty else { problem = L("Type the join code the host sees."); return }
        if !me.isEmpty { savedName = me }
        problem = nil
        joining = Task {
            defer { joining = nil }
            do {
                let link = try await LanLink.join(endpoint, code: typed, name: me.isEmpty ? "iPhone" : me)
                guard !Task.isCancelled else { return }
                guard let project = copy(of: link) else { problem = L("Could not make a project on this phone. Is its storage full?"); return }
                LiveEditing.joined(project.projectPath, link)
                onJoined(project)
            } catch {
                guard !Task.isCancelled else { return }
                switch error {
                case LanError.refused(401): problem = L("That join code is not right. Ask the host for the code they see now.")
                case LanError.refused(429): problem = L("Too many wrong codes. Wait a minute, then try again.")
                default: problem = L("Could not reach the host. Check the address, that both devices are on the same network, and that a firewall does not block DoubleClips on the computer.")
                }
            }
        }
    }

    /// The project on this phone that is a copy of the hosted one, or a new empty one for it.
    private func copy(of link: LanLink) -> ProjectData? {
        for dir in IOHelper.listFiles(Constants.DEFAULT_PROJECT_DIRECTORY, options: .directories) where LiveRoom.linkedId(dir) == link.id {
            if let p = ProjectData.loadProperties(from: dir.path), !p.isCreator { return p }
        }
        guard let p = create(link.project.isEmpty ? "Live" : link.project) else { return nil }
        do { try LiveRoom.link(URL(fileURLWithPath: p.projectPath), to: link) } catch { try? FileManager.default.removeItem(atPath: p.projectPath); return nil }
        return p
    }
}

private extension Array where Element == LanFinder.Found {
    /// The same host as it is seen now (its address may have changed since it was picked).
    func first(of f: LanFinder.Found) -> LanFinder.Found? { first { $0.id == f.id } }
}
