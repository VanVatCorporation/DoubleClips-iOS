import SwiftUI
import Combine

// MARK: - One asset: preview, details, and what to do with it
//
// "Get" downloads the file (login needed; it counts against YOUR daily download allowance, never the poster's) and then, by kind:
// an effect or an animation pack is installed in the app; a font, video, image or audio is added to a project you pick;
// "Save or share" hands the file to the share sheet instead. Report and "Hide this person's assets" are in the ... menu.

@MainActor
final class AssetDownload: ObservableObject {
    @Published var progress: Double?          // nil = not downloading; -1 = size unknown
    @Published var file: URL?
    var task: Task<Void, Never>?
}

struct AssetDetailView: View {
    let asset: CommunityAsset
    /// Opened from the editor: media and fonts go straight into THIS project (no project picker).
    var target: ProjectData?
    var onBlocked: () -> Void = {}

    @Environment(\.dismiss) private var dismiss
    @Environment(\.horizontalSizeClass) private var sizeClass
    @StateObject private var download = AssetDownload()
    @State private var showSignIn = false
    @State private var showProjects = false
    @State private var showReport = false
    @State private var confirmBlock = false
    @State private var share: ActivityItem?
    @State private var notice: String?
    @State private var errorText: String?
    /// Folder assets: what is inside ("12 files · 340 MB"), and which project it is going into.
    @State private var folderSummary: String?
    @State private var folderProject: ProjectData?
    @State private var folderTree: AssetsClient.FolderTree?
    /// What the preview area plays or shows now (nil = the cover picture).
    @State private var previewing: AssetPreviewTarget?
    @State private var previewingEntryID: String?
    /// Heart, bookmark and comments: my flags and the counts (the counts start from what the list said).
    @State private var hearted = false
    @State private var bookmarked = false
    @State private var showCollections = false
    @State private var heartCount = 0
    @State private var bookmarkCount = 0
    @State private var showComments = false
    @State private var shareCount = 0
    @State private var shared: SharedPost?
    @State private var creator: CreatorRoute?       // the poster was tapped: their page

    var body: some View {
        // A folder asset keeps its preview PINNED above (phone) or beside (iPad) the file list, so a file can be tried without swiping
        // back up to the player. Every other asset scrolls as one page.
        Group {
            if asset.kindValue == .folder {
                if sizeClass == .regular {
                    HStack(alignment: .top, spacing: 0) {
                        previewArea(heightCap: 0.6)
                            .padding(16)
                            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
                        ScrollView { detailsColumn.padding(16) }
                            .frame(maxWidth: .infinity)
                    }
                } else {
                    VStack(spacing: 0) {
                        previewArea(heightCap: 0.34)
                            .padding(.horizontal, 16).padding(.top, 8).padding(.bottom, 8)
                        ScrollView { detailsColumn.padding(16) }
                    }
                }
            } else {
                ScrollView {
                    VStack(alignment: .leading, spacing: 14) {
                        previewArea(heightCap: 0.6)
                        detailsColumn
                    }
                    .padding(16)
                }
            }
        }
        .navigationTitle(asset.kindValue.singular)
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Menu {
                    Button { showReport = true } label: { Label("Report", systemImage: "flag") }
                    if let owner = asset.ownerName {
                        Button(role: .destructive) { confirmBlock = true } label: { Label("Hide assets from \(owner)", systemImage: "person.slash") }
                    }
                } label: { Image(systemName: "ellipsis.circle") }
            }
        }
        .navigationDestination(item: $creator) { CreatorView(username: $0.username) }
        .onDisappear { download.task?.cancel() }
        .task {
            // A folder asset shows what it holds before anything is downloaded.
            guard asset.kindValue == .folder, let tree = try? await AssetsClient.shared.tree(asset) else { return }
            folderTree = tree
            let files = Lf(tree.fileCount == 1 ? "%lld file" : "%lld files", tree.fileCount)
            folderSummary = files + " · " + ByteCountFormatter.string(fromByteCount: tree.totalSize, countStyle: .binary)
        }
        .task {
            heartCount = asset.heartCount ?? 0
            bookmarkCount = asset.bookmarkCount ?? 0
            shareCount = max(shareCount, asset.shareCount ?? 0)
            guard DoubleClipsDrive.sessionToken() != nil,
                  let flags = try? await AssetsClient.shared.states([asset.id])[asset.id] else { return }
            hearted = flags.hearted
            bookmarked = flags.bookmarked
        }
        .sheet(isPresented: $showComments) {
            // The comments of an asset are the template comments of the server under the id "asset-<id>".
            if let target = commentsTarget { TemplateCommentsView(template: target) }
        }
        .sheet(item: $shared) { post in
            ShareSheetView(post: post, actions: [ShareAction(title: "Report", icon: "flag") { showReport = true }]) { shareCount = $0 }
        }
        .sheet(isPresented: $showReport) { ReportAssetSheet(asset: asset) }
        .sheet(isPresented: $showProjects) {
            ProjectPickerSheet { project in
                showProjects = false
                if asset.kindValue == .folder { addFolder(to: project) }
                else if let file = download.file { addToProject(file, project) }
            }
        }
        .sheet(item: $share) { ActivitySheet(url: $0.url) }
        .alert("Sign in to get assets", isPresented: $showSignIn) { Button("OK", role: .cancel) {} } message: {
            Text("Sign in from the Profile tab to download assets.")
        }
        .alert("Done", isPresented: Binding(get: { notice != nil }, set: { if !$0 { notice = nil } })) {
            Button("OK", role: .cancel) {}
        } message: { Text(notice ?? "") }
        .alert("Couldn't do that", isPresented: Binding(get: { errorText != nil }, set: { if !$0 { errorText = nil } })) {
            Button("OK", role: .cancel) {}
        } message: { Text(errorText ?? "") }
        .confirmationDialog("Hide assets from \(asset.ownerName ?? "")?", isPresented: $confirmBlock, titleVisibility: .visible) {
            Button("Hide", role: .destructive) {
                if let owner = asset.ownerName { HiddenContent.shared.hideAuthor(owner, from: "asset-" + asset.id) }
                onBlocked()
                dismiss()
            }
        } message: { Text("Their assets, templates and comments won't show on this phone. You can undo it in Settings > Hidden content. If you are signed in, we are told too, so we can check what they post.") }
    }

    // MARK: the two parts of the page

    /// The player or image being previewed, or the cover picture (with a play button for a video or audio asset).
    @ViewBuilder private func previewArea(heightCap: CGFloat) -> some View {
        if let previewing {
            AssetPreviewPane(target: previewing, heightCap: heightCap) { self.previewing = nil; previewingEntryID = nil }
        } else {
            AssetCoverView(url: asset.previewUrl, kind: asset.kindValue, heightCap: heightCap)
                .clipShape(RoundedRectangle(cornerRadius: 16))
                .overlay {
                    // a video or an audio file can be played right here, with controls
                    if asset.kindValue == .video || asset.kindValue == .audio {
                        Button { startPreview { try AssetsClient.shared.previewTarget(for: asset) } } label: {
                            Image(systemName: "play.circle.fill").font(.system(size: 54)).foregroundColor(.white)
                                .shadow(radius: 6)
                        }
                        .buttonStyle(.plain)
                    }
                }
        }
    }

    /// Title, details, the folder's tree and the actions.
    private var detailsColumn: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text(asset.title).font(.system(size: 22, weight: .bold))

            HStack(spacing: 14) {
                Label(asset.kindValue.singular, systemImage: asset.kindValue.icon)
                if asset.kindValue == .folder {
                    Label(folderSummary ?? "…", systemImage: "doc.on.doc")
                } else {
                    Label(ByteCountFormatter.string(fromByteCount: asset.size, countStyle: .binary), systemImage: "doc")
                }
                Label("\(asset.downloads)", systemImage: "arrow.down.circle")
            }
            .font(.system(size: 12)).foregroundColor(.secondary)

            if let owner = asset.ownerName {
                Button { creator = CreatorRoute(owner) } label: {
                    HStack(spacing: 8) {
                        CreatorAvatar(username: owner, size: 28)
                        Text(verbatim: "@" + owner).font(.system(size: 14, weight: .medium))
                        Image(systemName: "chevron.right").font(.system(size: 11)).foregroundColor(.secondary)
                    }
                    .frame(minHeight: 44)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            }
            if !asset.tags.isEmpty {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack { ForEach(asset.tags, id: \.self) { tag in
                        Text("#\(tag)").font(.system(size: 12))
                            .padding(.horizontal, 10).padding(.vertical, 5)
                            .background(Color.mdSurfaceContainerHigh).clipShape(Capsule())
                    } }
                }
            }
            if let text = asset.description, !text.isEmpty {
                Text(text).font(.system(size: 14)).foregroundColor(.secondary)
            }

            if let folderTree {
                FolderTreeView(tree: folderTree, selectedID: previewingEntryID) { entry in
                    startPreview(entryID: entry.id) { try AssetsClient.shared.previewTarget(for: asset, entry: entry) }
                }
            }

            socialRow
            actions
            Text("Posted by a member of the community. Only use what you have the right to use; report anything that shouldn't be here.")
                .font(.system(size: 11)).foregroundColor(.secondary)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    // MARK: hearts, bookmarks, comments

    private var commentsTarget: TemplateData? {
        guard let json = try? JSONEncoder().encode(["templateId": "asset-" + asset.id, "templateAuthor": asset.ownerName ?? ""]) else { return nil }
        return try? JSONDecoder().decode(TemplateData.self, from: json)
    }

    private var socialRow: some View {
        HStack(spacing: 6) {
            Button { toggleSocial(heart: true) } label: {
                Label(socialCount(heartCount), systemImage: hearted ? "heart.fill" : "heart")
                    .foregroundColor(hearted ? .red : .primary)
            }
            Button { toggleSocial(heart: false) } label: {
                Label(socialCount(bookmarkCount), systemImage: bookmarked ? "bookmark.fill" : "bookmark")
            }
            Button { showComments = true } label: {
                Label(socialCount(asset.commentCount ?? 0), systemImage: "bubble.left")
            }
            Button { shared = SharedPost(asset: asset) } label: {
                Label(socialCount(shareCount), systemImage: "arrowshape.turn.up.right")
            }
            .accessibilityLabel(Text("Share"))
            if PackEditorView.fits(asset.kindValue) {
                Button { if DoubleClipsDrive.sessionToken() == nil { showSignIn = true } else { showCollections = true } } label: {
                    Label("Collection", systemImage: "text.badge.plus").lineLimit(1)
                }
                .accessibilityLabel("Save to collection")
                .sheet(isPresented: $showCollections) { SaveToCollectionView(asset: asset) }
            }
            Spacer()
        }
        .font(.system(size: 15, weight: .medium))
        .buttonStyle(.bordered)
        .tint(.primary)
    }

    private func socialCount(_ n: Int) -> String {
        if n < 1000 { return String(n) }
        if n < 1_000_000 { return String(format: "%.1fK", Double(n) / 1000) }
        return String(format: "%.1fM", Double(n) / 1_000_000)
    }

    private func toggleSocial(heart: Bool) {
        guard DoubleClipsDrive.sessionToken() != nil else { showSignIn = true; return }
        let was = heart ? hearted : bookmarked
        let wasCount = heart ? heartCount : bookmarkCount
        let want = !was
        // lit at once; put back when the server says no
        if heart { hearted = want; heartCount = max(0, heartCount + (want ? 1 : -1)) }
        else { bookmarked = want; bookmarkCount = max(0, bookmarkCount + (want ? 1 : -1)) }
        Task {
            do {
                let r = heart ? try await AssetsClient.shared.heart(asset, on: want) : try await AssetsClient.shared.bookmark(asset, on: want)
                if heart { hearted = r.active; heartCount = r.count } else { bookmarked = r.active; bookmarkCount = r.count }
            } catch {
                if heart { hearted = was; heartCount = wasCount } else { bookmarked = was; bookmarkCount = wasCount }
                errorText = (error as? DriveError)?.message ?? error.localizedDescription
            }
        }
    }

    // MARK: actions

    private var primaryTitle: String {
        switch asset.kindValue {
        case .effect: return "Install effect"
        case .pack: return "Install animation pack"
        case .package: return "Install package"
        case .preset: return L("Install")
        case .collection: return "Open"
        case .font, .video, .image, .audio, .folder: return target == nil ? "Add to a project…" : "Add to this project"
        }
    }

    @ViewBuilder private var actions: some View {
        if let progress = download.progress {
            VStack(spacing: 8) {
                if progress >= 0 { ProgressView(value: progress) } else { ProgressView() }
                Button("Cancel", role: .cancel) { download.task?.cancel() }
            }
        } else {
            VStack(spacing: 10) {
                Button { if asset.kindValue == .folder { startFolder() } else { fetch { file in primaryAction(file) } } } label: {
                    Label(LocalizedStringKey(primaryTitle), systemImage: "arrow.down.circle.fill")
                        .font(.system(size: 16, weight: .semibold)).frame(maxWidth: .infinity).padding(.vertical, 12)
                        .foregroundColor(.white).background(Color.mdPrimary).clipShape(RoundedRectangle(cornerRadius: 12))
                }
                if asset.kindValue != .folder {
                    Button { fetch { file in share = ActivityItem(url: file) } } label: {
                        Label("Save or share", systemImage: "square.and.arrow.up")
                            .font(.system(size: 15, weight: .medium)).frame(maxWidth: .infinity).padding(.vertical, 10)
                            .background(Color.mdSurfaceContainerHigh).clipShape(RoundedRectangle(cornerRadius: 12))
                    }
                    .buttonStyle(.plain)
                }
            }
        }
    }

    /// Downloads once (a second tap reuses the file), then runs `then` with it.
    private func fetch(_ then: @escaping (URL) -> Void) {
        guard DoubleClipsDrive.sessionToken() != nil else { showSignIn = true; return }
        if let file = download.file, FileManager.default.fileExists(atPath: file.path) { then(file); return }
        guard download.progress == nil else { return }
        download.progress = -1
        let state = download
        download.task = Task {
            do {
                let url = try await AssetsClient.shared.download(asset) { loaded, total in
                    Task { @MainActor in state.progress = total > 0 ? Double(loaded) / Double(total) : -1 }
                }
                state.file = url
                state.progress = nil
                then(url)
            } catch is CancellationError {
                state.progress = nil
            } catch {
                state.progress = nil
                if (error as? URLError)?.code == .cancelled { return }
                errorText = (error as? DriveError)?.message ?? error.localizedDescription
            }
        }
    }

    private func primaryAction(_ file: URL) {
        do {
            switch asset.kindValue {
            case .effect:
                let name = try AssetLibrary.installEffect(from: file)
                notice = Lf("“%@” is installed. Find it when you add an effect.", "\(name)")
            case .pack:
                let name = try AssetLibrary.installPack(from: file)
                notice = Lf("“%@” is installed. Its animations are in the animation pickers.", "\(name)")
            case .package:
                let name = try AssetLibrary.installPackage(from: file)
                notice = Lf("“%@” is installed. Its animations, effects, transitions and text styles are in their pickers.", "\(name)")
            case .preset:
                let entry = try ClipPresetLibrary.shared.add(ClipPresetLibrary.read(file))
                notice = Lf("Preset “%@” installed. Find it under Presets in the editor.", entry.preset.name)
            case .font, .video, .image, .audio:
                if let target { addToProject(file, target) } else { showProjects = true }
            case .folder, .collection:
                break                                  // folder: handled by startFolder(); a collection opens as a pack, never here
            }
        } catch {
            errorText = error.localizedDescription
        }
    }

    // MARK: preview

    /// Starts the preview (it streams with the login, so signing in comes first).
    private func startPreview(entryID: String? = nil, _ make: () throws -> AssetPreviewTarget?) {
        guard DoubleClipsDrive.sessionToken() != nil else { showSignIn = true; return }
        do {
            if let target = try make() {
                previewing = target
                previewingEntryID = entryID
            }
        } catch {
            errorText = (error as? DriveError)?.message ?? error.localizedDescription
        }
    }

    // MARK: folder assets

    private func startFolder() {
        guard DoubleClipsDrive.sessionToken() != nil else { showSignIn = true; return }
        if let target { addFolder(to: target) } else { showProjects = true }
    }

    /// Downloads the folder file by file into `Clips/<folder name>/...` of the project, keeping its sub-folders.
    private func addFolder(to project: ProjectData) {
        guard download.progress == nil else { return }
        download.progress = 0
        let state = download
        let asset = self.asset
        download.task = Task {
            do {
                let tree = try await AssetsClient.shared.tree(asset)
                let files = tree.items.filter { !$0.isFolder }
                guard !files.isEmpty else { throw AssetInstallError(L("This folder has no video, image or audio files.")) }
                let root = try AssetLibrary.beginFolder(named: tree.root, in: project)
                for entry in tree.items where entry.isFolder { try AssetLibrary.addFolderEntry(path: entry.path, root: root, to: project) }
                for (index, entry) in files.enumerated() {
                    try Task.checkCancellation()
                    let file = try await AssetsClient.shared.downloadEntry(asset, entry, countAsDownload: index == 0)
                    try AssetLibrary.addFolderFile(file, path: entry.path, root: root, to: project)
                    state.progress = Double(index + 1) / Double(files.count)
                }
                state.progress = nil
                var text = Lf("“%@” was added to the files of “%@” (%lld files).", root, project.projectTitle, files.count)
                if tree.truncated { text += " " + L("The folder is bigger than the app takes in one go, so only the first part was added.") }
                notice = text
            } catch is CancellationError {
                state.progress = nil
            } catch {
                state.progress = nil
                if (error as? URLError)?.code == .cancelled { return }
                errorText = (error as? DriveError)?.message ?? error.localizedDescription
            }
        }
    }

    private func addToProject(_ file: URL, _ project: ProjectData) {
        do {
            let name = try AssetLibrary.add(file, kind: asset.kindValue, to: project)
            notice = asset.kindValue == .font
                ? Lf("“%@” was added to “%@”. Pick it in the text editor.", "\(name)", "\(project.projectTitle)")
                : Lf("“%@” was added to the files of “%@”.", "\(name)", "\(project.projectTitle)")
        } catch {
            errorText = error.localizedDescription
        }
    }
}

// MARK: - Pick one of my projects

struct ProjectPickerSheet: View {
    let onPick: (ProjectData) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var projects: [ProjectData] = []

    var body: some View {
        NavigationStack {
            Group {
                if projects.isEmpty {
                    ContentUnavailableView("No projects yet", systemImage: "film.stack",
                                           description: Text("Create a project in the Home tab first."))
                } else {
                    List(projects) { project in
                        Button { onPick(project) } label: {
                            HStack {
                                Text(project.projectTitle).foregroundColor(.primary)
                                Spacer()
                                Image(systemName: "chevron.right").font(.footnote).foregroundColor(.secondary)
                            }
                        }
                    }
                }
            }
            .navigationTitle("Add to a project")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } } }
            .task { projects = AssetLibrary.projects() }
        }
        .presentationDetents([.medium, .large])
    }
}

// MARK: - Report

struct ReportAssetSheet: View {
    let asset: CommunityAsset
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
                Section { Text("Enough reports hide an asset until it is reviewed.").font(.footnote).foregroundColor(.secondary) }
            }
            .navigationTitle("Report")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Send") { send() }.disabled(sending || sent)
                }
            }
            .alert("Thank you", isPresented: $sent) { Button("OK") { dismiss() } } message: { Text("Your report was sent.") }
        }
    }

    private func send() {
        guard DoubleClipsDrive.sessionToken() != nil else { errorText = L("Sign in from the Profile tab to report."); return }
        sending = true
        Task {
            do {
                try await AssetsClient.shared.report(asset, reason: reason, note: note)
                sent = true
            } catch {
                errorText = (error as? DriveError)?.message ?? error.localizedDescription
            }
            sending = false
        }
    }
}
