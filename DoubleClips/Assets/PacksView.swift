import SwiftUI
import Combine

// MARK: - Packs: curated lists of community assets

enum PacksMode: Int, CaseIterable, Identifiable {
    case browse, liked, saved, mine
    var id: Int { rawValue }
    var title: String {
        switch self {
        case .browse: return "Browse"
        case .liked: return "Liked"
        case .saved: return "Saved"
        case .mine: return "Mine"
        }
    }
}

@MainActor
final class PacksModel: ObservableObject {
    @Published var mode: PacksMode = .browse
    @Published var query = ""
    @Published var items: [CommunityPack] = []
    @Published var loading = false
    @Published var errorText: String?
    @Published var hasMore = false
    private var cursor: String?
    private var generation = 0

    func reload() async {
        generation += 1
        items = []
        cursor = nil
        hasMore = false
        errorText = nil
        loading = false
        await loadNext()
    }

    func loadNext() async {
        guard !loading else { return }
        if mode != .browse && DoubleClipsDrive.sessionToken() == nil {
            errorText = L("Sign in to use collections.")
            return
        }
        loading = true
        errorText = nil
        let gen = generation, askedMode = mode, askedCursor = cursor, askedQuery = query
        do {
            let page: AssetsClient.PackPage
            switch askedMode {
            case .browse: page = try await AssetsClient.shared.packs(query: askedQuery, sort: "new", cursor: askedCursor)
            case .liked: page = try await AssetsClient.shared.heartedPacks(cursor: askedCursor)
            case .saved: page = try await AssetsClient.shared.bookmarkedPacks(cursor: askedCursor)
            case .mine: page = AssetsClient.PackPage(items: try await AssetsClient.shared.minePacks(), next: nil)
            }
            guard gen == generation else { return }
            loading = false
            let known = Set(items.map(\.id))
            items += page.items.filter { !known.contains($0.id) }
            cursor = page.next
            hasMore = page.next != nil
        } catch {
            guard gen == generation else { return }
            loading = false
            errorText = (error as? DriveError)?.message ?? error.localizedDescription
        }
    }
}

struct PacksView: View {
    /// Opened from the editor: "Add to project" puts the pack straight into this project.
    var target: ProjectData? = nil
    @Environment(\.dismiss) private var dismiss
    @StateObject private var model = PacksModel()
    @State private var showEditor = false
    @State private var path = NavigationPath()

    /// A pasted link opens its collection instead of searching for the text.
    private func openLink(_ id: String) {
        model.errorText = nil
        Task {
            do {
                let pack = try await AssetsClient.shared.openPack(id: id)
                model.query = ""
                path.append(pack)
            } catch let e as DriveError where e.status == 404 {
                model.errorText = L("This collection is private or no longer there.")
            } catch {
                model.errorText = (error as? DriveError)?.message ?? error.localizedDescription
            }
        }
    }

    var body: some View {
        NavigationStack(path: $path) {
            List {
                Section {
                    Picker("Collections", selection: $model.mode) {
                        ForEach(PacksMode.allCases) { Text(LocalizedStringKey($0.title)).tag($0) }
                    }
                    .pickerStyle(.segmented)
                    if model.mode == .browse {
                        TextField("Search collections, or paste a link", text: $model.query)
                            .submitLabel(.search)
                            .onSubmit {
                                if let id = CommunityPack.id(fromLink: model.query) { openLink(id) } else { Task { await model.reload() } }
                            }
                    }
                    if model.mode == .mine {
                        Button { showEditor = true } label: { Label("New collection", systemImage: "plus") }
                    }
                }
                Section {
                    ForEach(model.items) { pack in
                        NavigationLink(value: pack) { PackRow(pack: pack) }
                    }
                    if model.hasMore {
                        Button("Load more") { Task { await model.loadNext() } }
                    }
                    if model.loading { HStack { Spacer(); ProgressView(); Spacer() } }
                    if let error = model.errorText {
                        Text(error).foregroundColor(.red).font(.footnote)
                    } else if !model.loading && model.items.isEmpty {
                        Text("No collections here yet.").foregroundColor(.secondary)
                    }
                }
            }
            .navigationTitle("Collections")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .cancellationAction) { Button("Done") { dismiss() } } }
            .refreshable { await model.reload() }
            .task(id: model.mode) { await model.reload() }
            .navigationDestination(for: CommunityPack.self) { pack in
                PackDetailView(pack: pack, mine: model.mode == .mine || pack.mine == true, target: target) { Task { await model.reload() } }
            }
            .navigationDestination(for: CommunityAsset.self) { asset in
                AssetDetailView(asset: asset, target: target, onBlocked: {})
            }
            .sheet(isPresented: $showEditor) {
                PackEditorView(existing: nil) { showEditor = false; Task { await model.reload() } }
            }
        }
    }
}

func packCountText(_ n: Int) -> String { n == 1 ? L("1 asset") : Lf("%lld assets", Int64(n)) }

struct PackRow: View {
    let pack: CommunityPack

    var body: some View {
        HStack(spacing: 12) {
            AsyncImage(url: pack.covers?.first) { image in
                image.resizable().scaledToFill()
            } placeholder: {
                Color.mdSurfaceContainerHigh.overlay(Image(systemName: "square.stack.3d.up").foregroundColor(.secondary))
            }
            .frame(width: 56, height: 56)
            .clipShape(RoundedRectangle(cornerRadius: 8))
            VStack(alignment: .leading, spacing: 3) {
                Text(pack.title).font(.system(size: 16, weight: .semibold)).lineLimit(2)
                HStack(spacing: 4) {
                    if pack.visibilityValue != .everyone { Image(systemName: pack.visibilityValue.icon) }
                    Text(meta)
                }
                .font(.caption).foregroundColor(.secondary)
                if pack.state == "review" {
                    Text("Hidden after reports: under review.").font(.caption).foregroundColor(.orange)
                }
            }
        }
    }

    private var meta: String {
        let by = (pack.ownerName ?? "").isEmpty ? "" : Lf("by %@", pack.ownerName ?? "") + " · "
        let who = pack.visibilityValue == .everyone ? "" : L(pack.visibilityValue.title) + " · "
        return who + by + "♥ \(pack.heartCount ?? 0) · " + packCountText(pack.itemCount ?? 0)
    }
}

// MARK: - One pack

struct PackDetailView: View {
    let pack: CommunityPack
    let mine: Bool
    var target: ProjectData?
    let onChanged: () -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var full: CommunityPack?
    @State private var hearted = false
    @State private var bookmarked = false
    @State private var heartCount = 0
    @State private var bookmarkCount = 0
    @State private var showComments = false
    @State private var showReport = false
    @State private var showEditor = false
    @State private var confirmDelete = false
    @State private var confirmShare = false
    @State private var showProjects = false
    @State private var showSignIn = false
    @State private var progress: Double?
    @State private var addTask: Task<Void, Never>?
    @State private var notice: String?
    @State private var errorText: String?

    private var shown: CommunityPack { full ?? pack }
    private var items: [CommunityAsset] { full?.items ?? [] }
    /// Opened from "Mine", or the server says it is mine (a link, the normal asset list).
    private var isMine: Bool { mine || full?.mine == true }
    private var emptyText: LocalizedStringKey {
        if shown.state == "review" { return "Hidden after reports: under review." }
        if isMine && (shown.assetIds ?? []).isEmpty { return "This collection is empty. Open an asset and choose “Save to collection”." }
        return "Nothing in this collection is shown right now."
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 12) {
                Text(shown.title).font(.title2.bold())
                Button { creator = CreatorRoute(shown.ownerName) } label: { Text(infoLine).font(.subheadline).foregroundColor(.secondary) }
                    .buttonStyle(.plain)
                    .navigationDestination(item: $creator) { CreatorView(username: $0.username) }
                if let text = shown.description, !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { Text(text) }
                if let tags = shown.tags, !tags.isEmpty {
                    Text(tags.map { "#" + $0 }.joined(separator: "  ")).font(.footnote).foregroundColor(.secondary)
                }
                // nobody else can see a private collection: nothing to like, save or discuss
                if shown.visibilityValue != .onlyMe { socialRow }
                addSection
                if let notice { Text(notice).font(.footnote).foregroundColor(.green) }
                if let errorText { Text(errorText).font(.footnote).foregroundColor(.red) }
                if let url = full?.shareUrl {
                    ShareLink(item: url, subject: Text(shown.title)) { Label("Share link", systemImage: "square.and.arrow.up") }.buttonStyle(.bordered)
                } else if isMine && full != nil {
                    Button { confirmShare = true } label: { Label("Share link", systemImage: "square.and.arrow.up") }.buttonStyle(.bordered)
                }
                if isMine {
                    HStack {
                        // the editor needs every asset id, or saving would drop the missing ones
                        Button { showEditor = true } label: { Label("Edit", systemImage: "pencil") }.buttonStyle(.bordered).disabled(full == nil)
                        Button(role: .destructive) { confirmDelete = true } label: { Label("Delete", systemImage: "trash") }.buttonStyle(.bordered)
                    }
                } else {
                    Button { if DoubleClipsDrive.sessionToken() == nil { showSignIn = true } else { showReport = true } } label: {
                        Label("Report collection", systemImage: "flag")
                    }
                    .buttonStyle(.bordered)
                }
                Divider()
                if full != nil && items.isEmpty {
                    Text(emptyText).foregroundColor(.secondary)
                }
                ForEach(items) { asset in
                    NavigationLink(value: asset) { assetRow(asset) }.buttonStyle(.plain)
                }
            }
            .padding(16)
        }
        .navigationTitle(shown.title)
        .navigationBarTitleDisplayMode(.inline)
        .task {
            heartCount = pack.heartCount ?? 0
            bookmarkCount = pack.bookmarkCount ?? 0
            do {
                let loaded = try await AssetsClient.shared.openPack(id: pack.id)
                full = loaded
                heartCount = loaded.heartCount ?? heartCount
                bookmarkCount = loaded.bookmarkCount ?? bookmarkCount
            } catch {
                if !Task.isCancelled { errorText = (error as? DriveError)?.message ?? error.localizedDescription }
            }
            if DoubleClipsDrive.sessionToken() != nil, let flags = try? await AssetsClient.shared.states([pack.id])[pack.id] {
                hearted = flags.hearted
                bookmarked = flags.bookmarked
            }
        }
        .sheet(isPresented: $showComments) {
            // The comments of a pack are the template comments of the server under the id "pack-<id>".
            if let target = commentsTarget { TemplateCommentsView(template: target) }
        }
        .sheet(isPresented: $showReport) { ReportPackSheet(pack: pack) }
        .sheet(isPresented: $showEditor) {
            PackEditorView(existing: full ?? pack) { showEditor = false; onChanged(); dismiss() }
        }
        .sheet(isPresented: $showProjects) {
            ProjectPickerSheet { project in
                showProjects = false
                addPack(to: project)
            }
        }
        .confirmationDialog("Delete this collection? Its hearts, saves and comments go with it.", isPresented: $confirmDelete, titleVisibility: .visible) {
            Button("Delete", role: .destructive) { deletePack() }
        }
        .alert("Share link", isPresented: $confirmShare) {
            Button("Cancel", role: .cancel) {}
            Button("Allow") { openToLink() }
        } message: {
            Text("Only you can open this collection. Let anyone with the link open it?")
        }
        .alert("Sign in to use collections", isPresented: $showSignIn) { Button("OK", role: .cancel) {} } message: {
            Text("Sign in from the Profile tab to do this.")
        }
        .onDisappear { addTask?.cancel() }
    }

    private var infoLine: String {
        let by = (shown.ownerName ?? "").isEmpty ? "" : Lf("by %@", shown.ownerName ?? "") + " · "
        let who = isMine ? L(shown.visibilityValue.title) + " · " : ""
        return who + by + "↓ \(shown.downloads ?? 0) · " + packCountText(shown.itemCount ?? 0)
    }

    private func assetRow(_ asset: CommunityAsset) -> some View {
        HStack(spacing: 10) {
            AsyncImage(url: asset.previewUrl) { image in
                image.resizable().scaledToFill()
            } placeholder: {
                Color.mdSurfaceContainerHigh.overlay(Image(systemName: asset.kindValue.icon).foregroundColor(.secondary))
            }
            .frame(width: 48, height: 48)
            .clipShape(RoundedRectangle(cornerRadius: 6))
            VStack(alignment: .leading, spacing: 2) {
                Text(asset.title).lineLimit(1)
                Text(LocalizedStringKey(asset.kindValue.singular)).font(.caption).foregroundColor(.secondary)
            }
            Spacer()
            Image(systemName: "chevron.right").font(.caption).foregroundColor(.secondary)
        }
    }

    // MARK: hearts, bookmarks, comments

    @State private var creator: CreatorRoute?       // the poster was tapped: their page

    private var commentsTarget: TemplateData? {
        guard let json = try? JSONEncoder().encode(["templateId": "pack-" + pack.id, "templateAuthor": pack.ownerName ?? ""]) else { return nil }
        return try? JSONDecoder().decode(TemplateData.self, from: json)
    }

    private var socialRow: some View {
        HStack(spacing: 6) {
            Button { toggle(heart: true) } label: {
                Label("\(heartCount)", systemImage: hearted ? "heart.fill" : "heart").foregroundColor(hearted ? .red : .primary)
            }
            Button { toggle(heart: false) } label: {
                Label("\(bookmarkCount)", systemImage: bookmarked ? "bookmark.fill" : "bookmark")
            }
            Button {
                if shown.commentsEnabled == false { errorText = L("Comments are turned off for this collection.") } else { showComments = true }
            } label: {
                Label("\(shown.commentCount ?? 0)", systemImage: "bubble.left")
            }
            Spacer()
        }
        .buttonStyle(.bordered)
    }

    private func toggle(heart: Bool) {
        guard DoubleClipsDrive.sessionToken() != nil else { showSignIn = true; return }
        let was = heart ? hearted : bookmarked
        let wasCount = heart ? heartCount : bookmarkCount
        let want = !was
        if heart { hearted = want; heartCount = max(0, heartCount + (want ? 1 : -1)) }
        else { bookmarked = want; bookmarkCount = max(0, bookmarkCount + (want ? 1 : -1)) }
        Task {
            do {
                let r = heart ? try await AssetsClient.shared.heartPack(id: pack.id, on: want)
                              : try await AssetsClient.shared.bookmarkPack(id: pack.id, on: want)
                if heart { hearted = r.active; heartCount = r.count } else { bookmarked = r.active; bookmarkCount = r.count }
            } catch {
                if heart { hearted = was; heartCount = wasCount } else { bookmarked = was; bookmarkCount = wasCount }
                errorText = (error as? DriveError)?.message ?? error.localizedDescription
            }
        }
    }

    /// A private collection becomes "anyone with the link"; the Share button then holds the link.
    private func openToLink() {
        Task {
            do {
                try await AssetsClient.shared.setPackVisibility(id: pack.id, .link)
                full = try await AssetsClient.shared.openPack(id: pack.id)
                notice = L("Anyone with the link can open it now. Tap Share link to send it.")
                onChanged()
            } catch {
                errorText = (error as? DriveError)?.message ?? error.localizedDescription
            }
        }
    }

    private func deletePack() {
        Task {
            do {
                try await AssetsClient.shared.deletePack(id: pack.id)
                onChanged()
                dismiss()
            } catch {
                errorText = (error as? DriveError)?.message ?? error.localizedDescription
            }
        }
    }

    // MARK: add to project

    @ViewBuilder private var addSection: some View {
        if let progress {
            VStack(alignment: .leading, spacing: 6) {
                ProgressView(value: progress)
                Button("Cancel", role: .cancel) { addTask?.cancel() }.font(.footnote)
            }
        } else {
            Button {
                guard DoubleClipsDrive.sessionToken() != nil else { showSignIn = true; return }
                if let target { addPack(to: target) } else { showProjects = true }
            } label: {
                Label(target == nil ? "Add to a project…" : "Add to this project", systemImage: "plus.square.on.square")
                    .frame(maxWidth: .infinity)
            }
            .buttonStyle(.borderedProminent)
            .disabled(items.isEmpty)
        }
    }

    /// Downloads every asset, one after the other, into `Clips/<pack name>/<asset name_author>/`.
    private func addPack(to project: ProjectData) {
        guard progress == nil, let pack = full else { return }
        progress = 0
        notice = nil
        errorText = nil
        addTask = Task {
            do {
                let root = try AssetLibrary.beginFolder(named: pack.title, in: project)
                let assets = pack.items ?? []
                var added = 0
                for (index, asset) in assets.enumerated() {
                    try Task.checkCancellation()
                    let dir = Self.cleanName(asset.title, "Asset") + "_" + Self.cleanName(asset.ownerName ?? "", "unknown")
                    if asset.kindValue == .folder {
                        let tree = try await AssetsClient.shared.tree(asset)
                        try AssetLibrary.addFolderEntry(path: dir, root: root, to: project)
                        var first = true
                        for entry in tree.items {
                            try Task.checkCancellation()
                            if entry.isFolder { try AssetLibrary.addFolderEntry(path: dir + "/" + entry.path, root: root, to: project); continue }
                            let file = try await AssetsClient.shared.downloadEntry(asset, entry, countAsDownload: first)
                            first = false
                            try AssetLibrary.addFolderFile(file, path: dir + "/" + entry.path, root: root, to: project)
                            added += 1
                        }
                    } else {
                        let file = try await AssetsClient.shared.download(asset)
                        let leaf = Self.cleanName(asset.fileName ?? file.lastPathComponent, "file")
                        try AssetLibrary.addFolderFile(file, path: dir + "/" + leaf, root: root, to: project)
                        added += 1
                    }
                    progress = Double(index + 1) / Double(max(1, assets.count))
                }
                await AssetsClient.shared.packAdded(id: pack.id)
                progress = nil
                notice = Lf("Added %lld files to Clips/%@ of “%@”.", Int64(added), root, project.projectTitle)
            } catch is CancellationError {
                progress = nil
            } catch {
                progress = nil
                if (error as? URLError)?.code == .cancelled { return }
                errorText = (error as? DriveError)?.message ?? error.localizedDescription
            }
        }
    }

    /// A name that is safe as one folder or file name in the project.
    static func cleanName(_ raw: String, _ fallback: String) -> String {
        let forbidden = CharacterSet(charactersIn: "/\\:*?\"<>|").union(.controlCharacters)
        var s = raw.components(separatedBy: forbidden).joined(separator: "_").trimmingCharacters(in: .whitespacesAndNewlines)
        while s.hasPrefix(".") { s.removeFirst() }
        while s.hasSuffix(".") || s.hasSuffix(" ") { s.removeLast() }
        if s.count > 60 {
            // keep a file's extension when the name is cut
            let ext = (s as NSString).pathExtension
            let stem = (s as NSString).deletingPathExtension
            s = String(stem.prefix(56)) + (ext.isEmpty || ext.count > 8 ? "" : "." + ext)
        }
        return s.isEmpty ? fallback : s
    }
}

// MARK: - Report a pack

struct ReportPackSheet: View {
    let pack: CommunityPack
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
            }
            .navigationTitle("Report collection")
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
        Task {
            do {
                try await AssetsClient.shared.reportPack(id: pack.id, reason: reason, note: note)
                sent = true
            } catch {
                errorText = (error as? DriveError)?.message ?? error.localizedDescription
            }
            sending = false
        }
    }
}

// MARK: - Make or edit a pack

struct PackEditorView: View {
    let existing: CommunityPack?
    let onSaved: () -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var title: String
    @State private var text: String
    @State private var tags: String
    @State private var allowComments: Bool
    @State private var visibility: PackVisibility
    @State private var chosen: [String]
    @State private var pool: [String: String]          // id -> label of every asset that can be picked
    @State private var showPicker = false
    @State private var loadingPool = false
    @State private var saving = false
    @State private var errorText: String?

    init(existing: CommunityPack?, onSaved: @escaping () -> Void) {
        self.existing = existing
        self.onSaved = onSaved
        _title = State(initialValue: existing?.title ?? "")
        _text = State(initialValue: existing?.description ?? "")
        _tags = State(initialValue: (existing?.tags ?? []).joined(separator: ", "))
        _allowComments = State(initialValue: existing?.commentsEnabled ?? true)
        _visibility = State(initialValue: existing?.visibilityValue ?? .onlyMe)
        var ids = existing?.assetIds ?? []
        var labels: [String: String] = [:]
        for asset in existing?.items ?? [] {
            if !ids.contains(asset.id) { ids.append(asset.id) }
            labels[asset.id] = PackEditorView.label(asset.title, asset.kindValue, asset.ownerName)
        }
        _chosen = State(initialValue: ids)
        _pool = State(initialValue: labels)
    }

    /// Whether an asset of this kind can be in a collection.
    static func fits(_ kind: AssetKind) -> Bool { kind == .video || kind == .image || kind == .audio || kind == .folder }

    static func label(_ title: String, _ kind: AssetKind, _ owner: String?) -> String {
        title + " · " + L(kind.singular) + ((owner ?? "").isEmpty ? "" : " · " + (owner ?? ""))
    }

    var body: some View {
        NavigationStack {
            Form {
                Section("Collection name") { TextField("Collection name", text: $title) }
                Section { PackVisibilityPicker(selection: $visibility) }
                Section("Tags (comma separated)") { TextField("beat, smooth, 4k", text: $tags).textInputAutocapitalization(.never) }
                Section("Description") { TextField("What is it, how to use it", text: $text, axis: .vertical).lineLimit(2...6) }
                Section { Toggle("Let people comment on this", isOn: $allowComments) }
                Section {
                    Button { openPicker() } label: {
                        if loadingPool { ProgressView() } else { Text(Lf("Choose assets (%lld)", Int64(chosen.count))) }
                    }
                    .disabled(loadingPool)
                } footer: { Text("Lists the assets you liked, saved or posted.") }
                if let errorText { Text(errorText).foregroundColor(.red).font(.footnote) }
            }
            .navigationTitle(existing == nil ? "New collection" : "Edit collection")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Save") { save() }.disabled(saving || title.trimmingCharacters(in: .whitespaces).count < 2)
                }
            }
            .sheet(isPresented: $showPicker) { PackAssetPicker(pool: pool, chosen: $chosen) }
        }
    }

    private func openPicker() {
        loadingPool = true
        errorText = nil
        Task {
            var found = pool
            if let mine = try? await AssetsClient.shared.mine() {
                for m in mine where m.state == "public" && Self.fits(m.kindValue) { found[m.id] = Self.label(m.title, m.kindValue, nil) }
            }
            for list in 0..<2 {
                var cursor: String?
                for _ in 0..<3 {
                    guard let page = try? await (list == 0 ? AssetsClient.shared.hearted(cursor: cursor) : AssetsClient.shared.bookmarked(cursor: cursor)) else { break }
                    for a in page.items where Self.fits(a.kindValue) { found[a.id] = Self.label(a.title, a.kindValue, a.ownerName) }
                    cursor = page.next
                    if cursor == nil { break }
                }
            }
            for id in chosen where found[id] == nil { found[id] = L("Asset not shown right now") }
            pool = found
            loadingPool = false
            if found.isEmpty { errorText = L("Like, save or post some videos, images, audio or folders first.") } else { showPicker = true }
        }
    }

    private func save() {
        if chosen.count > 30 { errorText = L("A collection holds up to 30 assets."); return }
        saving = true
        errorText = nil
        Task {
            do {
                let name = title.trimmingCharacters(in: .whitespaces)
                let description = text.trimmingCharacters(in: .whitespacesAndNewlines)
                let tagList = PostAssetView.splitTags(tags)
                if let existing {
                    try await AssetsClient.shared.updatePack(id: existing.id, title: name, description: description, tags: tagList,
                                                             assetIds: chosen, commentsEnabled: allowComments, visibility: visibility)
                } else {
                    try await AssetsClient.shared.createPack(title: name, description: description, tags: tagList,
                                                             assetIds: chosen, commentsEnabled: allowComments, visibility: visibility)
                }
                onSaved()
                dismiss()
            } catch {
                errorText = (error as? DriveError)?.message ?? error.localizedDescription
            }
            saving = false
        }
    }
}

struct PackVisibilityPicker: View {
    @Binding var selection: PackVisibility

    var body: some View {
        Picker("Who can see it", selection: $selection) {
            ForEach(PackVisibility.allCases) { v in Label(LocalizedStringKey(v.detail), systemImage: v.icon).tag(v) }
        }
    }
}

/// Ticks the assets that go into the pack; the order the pack already had is kept, new ones go to the end.
struct PackAssetPicker: View {
    let pool: [String: String]
    @Binding var chosen: [String]
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            List {
                ForEach(pool.keys.sorted { (pool[$0] ?? "") < (pool[$1] ?? "") }, id: \.self) { id in
                    Button {
                        if let at = chosen.firstIndex(of: id) { chosen.remove(at: at) } else { chosen.append(id) }
                    } label: {
                        HStack {
                            Image(systemName: chosen.contains(id) ? "checkmark.circle.fill" : "circle")
                                .foregroundColor(chosen.contains(id) ? .accentColor : .secondary)
                            Text(pool[id] ?? id).foregroundColor(.primary).lineLimit(2)
                        }
                    }
                }
            }
            .navigationTitle(Lf("Choose assets (%lld)", Int64(chosen.count)))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } } }
        }
    }
}


// MARK: - A collection card in the normal asset list

/// What a tapped asset card opens: the asset's own page, or (for a collection, the playlist-like card) the pack.
struct AssetDestination: View {
    let asset: CommunityAsset
    var target: ProjectData?
    let onBlocked: () -> Void

    var body: some View {
        if asset.kindValue == .collection {
            CollectionDestination(asset: asset, target: target)
        } else {
            AssetDetailView(asset: asset, target: target, onBlocked: onBlocked)
        }
    }
}

private struct CollectionDestination: View {
    let asset: CommunityAsset
    var target: ProjectData?
    @State private var pack: CommunityPack?
    @State private var errorText: String?

    var body: some View {
        Group {
            if let pack {
                PackDetailView(pack: pack, mine: false, target: target) { }
            } else if let errorText {
                ContentUnavailableView("Couldn't open this collection", systemImage: "exclamationmark.triangle", description: Text(errorText))
            } else {
                ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .task {
            guard pack == nil else { return }
            do { pack = try await AssetsClient.shared.openPack(id: asset.id) }
            catch { errorText = (error as? DriveError)?.message ?? error.localizedDescription }
        }
    }
}
