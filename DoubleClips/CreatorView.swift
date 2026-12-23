import SwiftUI

/// A creator's page (Android: CreatorActivity, desktop: CreatorWindow): picture, name, bio, links, numbers, Follow, and below their
/// templates and their assets. Opened from the picture on a template, a swipe to the left on it, a comment, an asset, or a list of
/// followers. On my own page the Follow button is "Edit page". With an older server the page still lists the templates and the assets.
struct CreatorView: View {
    let username: String

    @Environment(\.dismiss) private var dismiss
    @Environment(\.openURL) private var openURL
    @ObservedObject private var follows = CreatorFollows.shared
    @ObservedObject private var states = TemplateStateStore.shared
    @ObservedObject private var hidden = HiddenContent.shared
    @StateObject private var pager = TemplatePager()
    @State private var creator: Creator?
    @State private var tab = 0
    @State private var fullBio = false
    @State private var bioIsCut = false
    @State private var assets: [CommunityAsset] = []
    @State private var assetsCursor: String?
    @State private var assetsState = AssetsState.idle
    @State private var openTemplate: TemplateData?
    @State private var openAsset: CommunityAsset?
    @State private var people: PeopleRoute?
    @State private var askLink: URL?
    @State private var hidePerson: String?
    @State private var editing = false
    @State private var errorText: String?

    private enum AssetsState: Equatable { case idle, loading, more, done, failed(String) }

    var body: some View {
        GeometryReader { screen in
            ScrollView {
                LazyVStack(spacing: 0, pinnedViews: [.sectionHeaders]) {
                    header.padding(.horizontal, 20).padding(.bottom, 12)
                    Section {
                        if tab == 0 { templates(width: screen.size.width) } else { assetGrid }
                    } header: {
                        Picker("", selection: $tab) {
                            Text("Templates").tag(0)
                            Text("Assets").tag(1)
                        }
                        .pickerStyle(.segmented)
                        .padding(.horizontal, 16).padding(.vertical, 8)
                        .background(Color.mdBackground)
                    }
                }
            }
            .refreshable { await reload() }
        }
        .background(Color.mdBackground.ignoresSafeArea())
        .navigationTitle(Text(verbatim: "@" + username))
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            if creator?.isMe != true, username.lowercased() != TemplateAPI.currentOwner {
                ToolbarItem(placement: .topBarTrailing) {
                    Menu {
                        Button(role: .destructive) { hidePerson = username } label: { Label("Hide this person", systemImage: "person.slash") }
                    } label: { Image(systemName: "ellipsis.circle") }
                    .accessibilityLabel("More")
                }
            }
        }
        .task {
            if !pager.didStart { await reload() } else { await loadCreator() }     // also after coming back: the numbers may have changed
        }
        .onChange(of: tab) { if tab == 1, assetsState == .idle { Task { await loadAssets() } } }
        .navigationDestination(item: $openTemplate) { template in
            TemplatePreviewView(pager: pager, initialScrollIndex: pager.items.firstIndex(where: { $0.id == template.id }) ?? 0, fromCreator: username)
        }
        .navigationDestination(item: $openAsset) { AssetDestination(asset: $0, target: nil, onBlocked: { }) }
        .navigationDestination(item: $people) { CreatorPeopleView(route: $0) }
        .sheet(isPresented: $editing) {
            if let creator { CreatorEditView(creator: creator) { Task { await loadCreator() } } }
        }
        .hidePersonConfirmation($hidePerson) { HiddenContent.shared.hideAuthor($0, from: nil); dismiss() }
        // The address comes from a stranger: show where it goes before opening it.
        .alert("Open this link?", isPresented: Binding(get: { askLink != nil }, set: { if !$0 { askLink = nil } }), presenting: askLink) { url in
            Button("Cancel", role: .cancel) { }
            Button("Open") { openURL(url) }
        } message: { Text(verbatim: $0.absoluteString) }
        .alert("Couldn't update", isPresented: Binding(get: { errorText != nil }, set: { if !$0 { errorText = nil } })) {
            Button("OK", role: .cancel) { }
        } message: { Text(errorText ?? "") }
    }

    // MARK: Who they are

    private var header: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 16) {
                CreatorAvatar(username: username, size: 80)
                VStack(alignment: .leading, spacing: 2) {
                    Text(verbatim: creator?.title ?? username).font(.system(size: 22, weight: .bold)).lineLimit(2)
                    Text(verbatim: "@" + username).font(.system(size: 14)).foregroundColor(.secondary).textSelection(.enabled)
                }
                Spacer(minLength: 0)
            }
            if let creator {
                HStack(spacing: 0) {
                    count(creator.followingCount, "Following") { people = PeopleRoute(creator: creator, followers: false) }
                    count(creator.followerCount, "Followers") { people = PeopleRoute(creator: creator, followers: true) }
                    count(creator.likeCount, "Likes", action: nil)
                }
                if let bio = creator.bio, !bio.isEmpty {
                    Text(verbatim: bio).font(.system(size: 14)).lineLimit(fullBio ? nil : 3)
                        .background(cutProbe(bio))
                    if bioIsCut && !fullBio {
                        Button("See more") { fullBio = true }.font(.system(size: 14)).frame(minHeight: 32)
                    }
                }
                ForEach(creator.links ?? [], id: \.self) { link in
                    if let url = URL(string: link), ["https", "http"].contains(url.scheme?.lowercased() ?? "") {
                        Button { askLink = url } label: {
                            Label { Text(verbatim: Self.short(link)).lineLimit(1).truncationMode(.middle) } icon: { Image(systemName: "link") }
                                .font(.system(size: 14)).frame(minHeight: 32)
                        }
                    }
                }
                if creator.isMe == true {
                    Button { editing = true } label: { Text("Edit page").frame(maxWidth: .infinity) }
                        .buttonStyle(.bordered).controlSize(.large)
                } else if follows.canFollow(username) {
                    FollowButton(username: username, wide: true, onCount: { self.creator?.followerCount = $0 }, onError: { errorText = $0 })
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func count(_ n: Int?, _ label: LocalizedStringKey, action: (() -> Void)?) -> some View {
        Button { action?() } label: {
            VStack(spacing: 2) {
                Text(verbatim: AssetCard.compact(Int64(n ?? 0))).font(.system(size: 17, weight: .bold)).foregroundColor(.primary)
                Text(label).font(.system(size: 12)).foregroundColor(.secondary)
            }
            .frame(maxWidth: .infinity, minHeight: 44)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .allowsHitTesting(action != nil)
    }

    /// Knows whether three lines cut the bio off: the whole text, measured unseen at the same width, is taller.
    private func cutProbe(_ bio: String) -> some View {
        GeometryReader { shown in
            Text(verbatim: bio).font(.system(size: 14)).fixedSize(horizontal: false, vertical: true).hidden()
                .background(GeometryReader { whole in
                    Color.clear.onAppear { bioIsCut = whole.size.height > shown.size.height + 1 }
                        .onChange(of: whole.size.height) { bioIsCut = whole.size.height > shown.size.height + 1 }
                })
        }
    }

    private static func short(_ link: String) -> String {
        var s = link.replacingOccurrences(of: "^https?://(www\\.)?", with: "", options: .regularExpression)
        if s.hasSuffix("/") { s.removeLast() }
        return s
    }

    // MARK: Their templates

    @ViewBuilder private func templates(width: CGFloat) -> some View {
        let spacing: CGFloat = 4, item = max(0, (width - spacing * 3) / 2)
        if pager.items.isEmpty {
            note(pager.didStart ? L("No templates yet") : pager.errorMessage ?? L("Loading…"))
        } else {
            HStack(alignment: .top, spacing: spacing) {
                ForEach(0..<2, id: \.self) { side in
                    LazyVStack(spacing: spacing) {
                        ForEach(pager.items.enumerated().filter { $0.offset % 2 == side }.map(\.element)) { template in
                            TemplateElementView(template: states.applied(template), itemWidth: item, onOpen: { openTemplate = template })
                                .onTapGesture { openTemplate = template }
                                .onAppear { pager.loadNextIfNeeded(near: template) }
                        }
                    }
                }
            }
            .padding(spacing)
            if pager.isLoading { ProgressView().padding() }
        }
    }

    // MARK: Their assets

    @ViewBuilder private var assetGrid: some View {
        if BlockedAuthors.contains(username) {
            note(L("You hid this person. Settings > Hidden content shows their posts again."))
        } else if assets.isEmpty {
            if case .failed(let message) = assetsState {
                note(message)
                Button("Try again") { Task { await loadAssets() } }.buttonStyle(.bordered)
            } else {
                note(assetsState == .done ? L("No assets yet") : L("Loading…"))
            }
        } else {
            LazyVGrid(columns: [GridItem(.adaptive(minimum: 150), spacing: 12)], spacing: 14) {
                ForEach(assets) { asset in
                    Button { openAsset = asset } label: { AssetCard(asset: asset) }
                        .buttonStyle(.plain)
                        .onAppear { if asset.id == assets.last?.id, assetsState == .more { Task { await loadAssets() } } }
                }
            }
            .padding(16)
            if assetsState == .loading { ProgressView().padding() }
        }
    }

    private func note(_ text: String) -> some View {
        Text(text).font(.system(size: 15)).foregroundColor(.secondary).multilineTextAlignment(.center)
            .frame(maxWidth: .infinity).padding(40)
    }

    // MARK: Loading

    private func reload() async {
        await loadCreator()
        assets = []
        assetsCursor = nil
        assetsState = .idle
        if tab == 1 { Task { await loadAssets() } }
        await pager.start(.author(username))
    }

    private func loadCreator() async {
        // An older server has no pages (404) and without a connection the lists say so: the name and the lists stay.
        if let c = try? await CreatorAPI.fetch(username) { creator = c }
    }

    /// An older server ignores the owner filter: look through a few of its pages for this person's assets, then stop.
    private func loadAssets() async {
        guard assetsState != .loading, assetsState != .done else { return }
        assetsState = .loading
        do {
            for _ in 0..<5 {
                let page = try await AssetsClient.shared.list(owner: username, cursor: assetsCursor)
                assetsCursor = page.next
                let known = Set(assets.map(\.id))
                let fresh = page.items.filter { $0.ownerName?.lowercased() == username.lowercased() && !known.contains($0.id) }
                assets += fresh
                if page.next == nil { assetsState = .done; return }
                if !fresh.isEmpty { assetsState = .more; return }
            }
            assetsState = .done
        } catch {
            assetsState = .failed((error as? DriveError)?.message ?? error.localizedDescription)
        }
    }
}

/// Follow / Following.
struct FollowButton: View {
    let username: String
    var wide = false
    var onCount: (Int) -> Void = { _ in }
    let onError: (String) -> Void
    @ObservedObject private var follows = CreatorFollows.shared

    var body: some View {
        let following = follows.isFollowing(username) ?? false
        Button {
            Task {
                do { onCount(try await follows.set(username, !following)) } catch { onError(error.localizedDescription) }
            }
        } label: {
            Text(following ? "Following" : "Follow")
                .font(.system(size: wide ? 16 : 13, weight: .semibold))
                .foregroundColor(following ? .primary : .white)
                .padding(.horizontal, 14)
                .frame(maxWidth: wide ? .infinity : nil, minHeight: wide ? 48 : 34)
                .background(following ? Color.mdSurfaceContainerHigh : Color.mdPrimary, in: RoundedRectangle(cornerRadius: 12))
                .frame(minHeight: 44)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }
}

// MARK: - Followers / Following

struct PeopleRoute: Identifiable, Hashable {
    let creator: Creator
    let followers: Bool
    var id: String { creator.id + (followers ? "/followers" : "/following") }
}

/// A row opens that person's page; its button follows them.
struct CreatorPeopleView: View {
    let route: PeopleRoute
    @ObservedObject private var follows = CreatorFollows.shared
    @State private var followers: Bool
    @State private var people: [Creator] = []
    @State private var cursor: String?
    @State private var hasMore = true
    @State private var loading = false
    @State private var failed: String?
    @State private var generation = 0
    @State private var open: CreatorRoute?
    @State private var errorText: String?

    init(route: PeopleRoute) {
        self.route = route
        _followers = State(initialValue: route.followers)
    }

    var body: some View {
        VStack(spacing: 0) {
            Picker("", selection: $followers) {
                Text(verbatim: L("Following") + " " + AssetCard.compact(Int64(route.creator.followingCount ?? 0))).tag(false)
                Text(verbatim: L("Followers") + " " + AssetCard.compact(Int64(route.creator.followerCount ?? 0))).tag(true)
            }
            .pickerStyle(.segmented)
            .padding(16)
            ScrollView {
                LazyVStack(spacing: 0) {
                    ForEach(people) { person in
                        row(person).onAppear { if person.id == people.last?.id { Task { await load() } } }
                    }
                    if loading { ProgressView().padding() }
                    if people.isEmpty, !loading {
                        Text(failed ?? L(followers ? "No followers yet" : "Not following anyone yet"))
                            .foregroundColor(.secondary).multilineTextAlignment(.center).padding(40)
                        if failed != nil { Button("Try again") { Task { await load() } }.buttonStyle(.bordered) }
                    }
                }
            }
        }
        .background(Color.mdBackground.ignoresSafeArea())
        .navigationTitle(Text(verbatim: route.creator.title))
        .navigationBarTitleDisplayMode(.inline)
        .task { if people.isEmpty { await load() } }
        .onChange(of: followers) {
            generation += 1
            people = []; cursor = nil; hasMore = true; loading = false
            Task { await load() }
        }
        .navigationDestination(item: $open) { CreatorView(username: $0.username) }
        .alert("Couldn't update", isPresented: Binding(get: { errorText != nil }, set: { if !$0 { errorText = nil } })) {
            Button("OK", role: .cancel) { }
        } message: { Text(errorText ?? "") }
    }

    private func row(_ person: Creator) -> some View {
        HStack(spacing: 12) {
            Button { open = CreatorRoute(person.username) } label: {
                HStack(spacing: 12) {
                    CreatorAvatar(username: person.username, size: 44)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(verbatim: person.title).font(.system(size: 15, weight: .semibold)).lineLimit(1)
                        Text(verbatim: "@" + person.username).font(.system(size: 13)).foregroundColor(.secondary).lineLimit(1)
                    }
                    Spacer(minLength: 0)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            if follows.canFollow(person.username) { FollowButton(username: person.username, onError: { errorText = $0 }) }
        }
        .padding(.horizontal, 20)
        .frame(minHeight: 64)
    }

    private func load() async {
        guard hasMore, !loading else { return }
        loading = true
        failed = nil
        let mine = generation
        do {
            let page = try await CreatorAPI.people(route.creator.username, followers: followers, cursor: cursor)
            guard mine == generation else { return }
            let known = Set(people.map(\.id))
            people += page.items.filter { !known.contains($0.id) }
            cursor = page.nextCursor
            hasMore = page.hasMore && cursor != nil
            loading = false
            if page.items.isEmpty { await load() }       // a page of deleted accounts
        } catch {
            guard mine == generation else { return }
            loading = false
            failed = error.localizedDescription
        }
    }
}

// MARK: - My page

struct CreatorEditView: View {
    let onSaved: () -> Void
    private let username: String
    @Environment(\.dismiss) private var dismiss
    @State private var name: String
    @State private var bio: String
    @State private var links: String
    @State private var saving = false
    @State private var errorText: String?

    init(creator: Creator, onSaved: @escaping () -> Void) {
        self.onSaved = onSaved
        username = creator.username
        _name = State(initialValue: creator.displayName ?? "")
        _bio = State(initialValue: creator.bio ?? "")
        _links = State(initialValue: (creator.links ?? []).joined(separator: "\n"))
    }

    var body: some View {
        NavigationStack {
            Form {
                Section("Name") {
                    TextField(username, text: $name)
                        .onChange(of: name) { if name.utf16.count > CreatorAPI.maxName { name = Self.cut(name, CreatorAPI.maxName) } }
                }
                Section("Bio") {
                    TextField("Bio", text: $bio, axis: .vertical).lineLimit(3...8)
                        .onChange(of: bio) { if bio.utf16.count > CreatorAPI.maxBio { bio = Self.cut(bio, CreatorAPI.maxBio) } }
                }
                Section {
                    TextField("Links, one per line", text: $links, axis: .vertical).lineLimit(2...6)
                        .keyboardType(.URL).textInputAutocapitalization(.never).autocorrectionDisabled()
                } header: { Text("Links, one per line") } footer: {
                    Text("Everyone can see this. Your picture comes from your Van Vat account.")
                }
            }
            .navigationTitle("Edit page")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) { Button("Save") { Task { await save() } }.disabled(saving) }
            }
            .alert("Couldn't update", isPresented: Binding(get: { errorText != nil }, set: { if !$0 { errorText = nil } })) {
                Button("OK", role: .cancel) { }
            } message: { Text(errorText ?? "") }
        }
        .interactiveDismissDisabled(saving)
    }

    /// The server counts UTF-16 units: whole characters (an emoji is several units) that fit.
    private static func cut(_ s: String, _ units: Int) -> String {
        var out = s
        while out.utf16.count > units { out.removeLast() }
        return out
    }

    private func save() async {
        let list = links.split(whereSeparator: \.isNewline).map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
        guard list.count <= CreatorAPI.maxLinks else { errorText = Lf("At most %d links", CreatorAPI.maxLinks); return }
        saving = true
        defer { saving = false }
        do {
            try await CreatorAPI.saveMine(name: name, bio: bio, links: list)
            onSaved()
            dismiss()
        } catch { errorText = error.localizedDescription }        // the text stays in the form
    }
}
