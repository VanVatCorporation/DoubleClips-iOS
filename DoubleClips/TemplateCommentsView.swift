import SwiftUI
import PhotosUI
import UniformTypeIdentifiers

/// The comments of one template (opened from the comment button of the template preview), on the real server:
/// newest first and paged, replies grouped under their top-level comment (a reply to a reply stays under the same one),
/// like, reply, delete (your own, its replies go with it), post. When the author turned comments off the list is still
/// readable and the input says so.
///
/// Posting is text only for now; attachments other clients posted show as a line under the text and open on a tap.
struct TemplateCommentsView: View {
    let template: TemplateData

    @Environment(\.dismiss) private var dismiss
    @State private var loaded: [TemplateCommentItem] = []
    @State private var nextPage = 1
    @State private var hasMore = true
    @State private var loading = false
    @State private var commentsEnabled: Bool
    @State private var draft = ""
    @State private var replyTo: TemplateCommentItem?
    @State private var posting = false
    @State private var errorText: String?
    @State private var deleteTarget: TemplateCommentItem?
    @State private var hidePerson: String?
    @State private var creator: CreatorRoute?       // a commenter was tapped: their page
    @State private var hidePersonFrom: String?      // the comment "Hide this person" was chosen on
    @State private var reported: ReportedPost?
    @State private var reportNote: String?
    @ObservedObject private var hidden = HiddenContent.shared
    @State private var firstLoadDone = false
    @State private var attachments: [TemplateCommentAttachment] = []
    @State private var photoItems: [PhotosPickerItem] = []
    @State private var showFilePicker = false
    /// Bumped on every (re)load so an answer for a page that is no longer wanted is dropped.
    @State private var session = 0
    @FocusState private var inputFocused: Bool

    init(template: TemplateData) {
        self.template = template
        _commentsEnabled = State(initialValue: template.commentsEnabled)
    }

    private struct Row: Identifiable {
        let comment: TemplateCommentItem
        let isReply: Bool
        var id: String { comment.id }
    }

    /// Top-level comments (newest first), each followed by its replies (oldest first).
    private var rows: [Row] {
        let blocked = Set(hidden.authors.map { $0.lowercased() })       // people the user hid
        let loaded = self.loaded.filter { !blocked.contains($0.username.lowercased()) }
        var byId: [String: TemplateCommentItem] = [:]
        for c in loaded { byId[c.id] = c }
        var roots: [TemplateCommentItem] = []
        var replies: [String: [TemplateCommentItem]] = [:]
        for c in loaded {
            var root = c
            var guardCount = 0
            while let parent = root.replyTo, let next = byId[parent], guardCount < 50 { root = next; guardCount += 1 }
            if root.id == c.id { roots.append(c) } else { replies[root.id, default: []].append(c) }
        }
        var out: [Row] = []
        for root in roots {
            out.append(Row(comment: root, isReply: false))
            let list = (replies[root.id] ?? []).sorted { ($0.createdAt ?? .distantPast) < ($1.createdAt ?? .distantPast) }
            for r in list { out.append(Row(comment: r, isReply: true)) }
        }
        return out
    }

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                list
                Divider()
                inputBar
            }
            .navigationDestination(item: $creator) { CreatorView(username: $0.username) }
            .navigationTitle(Text("Comments"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("Done") { dismiss() }
                }
            }
        }
        .task { await reload() }
        .onChange(of: photoItems) { items in
            guard !items.isEmpty else { return }
            Task { await addPhotos(items) }
        }
        .fileImporter(isPresented: $showFilePicker, allowedContentTypes: [.image, .movie, .audio], allowsMultipleSelection: true) { result in
            guard case .success(let urls) = result else { return }
            for url in urls { add { try TemplateAPI.makeCommentAttachment(from: url) } }
        }
        .hidePersonConfirmation($hidePerson) { HiddenContent.shared.hideAuthor($0, from: hidePersonFrom) }
        .reportSheet($reported, note: $reportNote)
        .reportNote($reportNote)
        .alert("Delete this comment?", isPresented: Binding(get: { deleteTarget != nil }, set: { if !$0 { deleteTarget = nil } })) {
            Button("Delete", role: .destructive) {
                if let target = deleteTarget { Task { await delete(target) } }
                deleteTarget = nil
            }
            Button("Cancel", role: .cancel) { deleteTarget = nil }
        } message: {
            Text("Its replies will be deleted too.")
        }
        .alert("Couldn't update", isPresented: Binding(get: { errorText != nil }, set: { if !$0 { errorText = nil } })) {
            Button("OK", role: .cancel) { }
        } message: {
            Text(errorText ?? "")
        }
    }

    // MARK: List

    private var list: some View {
        let shown = rows
        return ScrollView {
            LazyVStack(alignment: .leading, spacing: 14) {
                if shown.isEmpty && firstLoadDone && !loading {
                    Text("No comments yet")
                        .foregroundColor(.secondary)
                        .frame(maxWidth: .infinity)
                        .padding(.top, 40)
                }
                ForEach(shown) { row in
                    commentRow(row)
                        .onAppear {
                            if row.id == shown.last?.id { Task { await loadMore() } }
                        }
                }
                if loading { ProgressView().frame(maxWidth: .infinity).padding() }
            }
            .padding(16)
        }
    }

    private func commentRow(_ row: Row) -> some View {
        let c = row.comment
        let mine = TemplateAPI.viewer?.lowercased() == c.username.lowercased()
        let isAuthor = !template.templateAuthor.isEmpty && c.username.lowercased() == template.templateAuthor.lowercased()
        return HStack(alignment: .top, spacing: 10) {
            Button { creator = CreatorRoute(c.username) } label: { CreatorAvatar(username: c.username, size: row.isReply ? 26 : 34) }
                .buttonStyle(.plain)
                .accessibilityLabel(Text(Lf("Open the page of %@", c.username)))
            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 6) {
                    Button { creator = CreatorRoute(c.username) } label: { Text(verbatim: "@" + c.username).font(.system(size: 13, weight: .bold)).lineLimit(1) }
                        .buttonStyle(.plain)
                    if isAuthor {
                        Text("Author").font(.system(size: 10, weight: .semibold)).foregroundColor(.mdPrimary)
                            .padding(.horizontal, 6).padding(.vertical, 2)
                            .background(Color.mdPrimary.opacity(0.15), in: Capsule())
                    }
                    if let date = c.createdAt {
                        Text(relative(date)).font(.system(size: 12)).foregroundColor(.secondary)
                    }
                }
                if !c.text.isEmpty { Text(c.text).font(.system(size: 14)) }
                ForEach(Array(c.media.enumerated()), id: \.offset) { _, m in
                    if let url = m.url {
                        Link("\u{1F4CE} " + m.type, destination: url).font(.system(size: 13))
                    }
                }
                HStack(spacing: 16) {
                    if commentsEnabled {
                        Button("Reply") { replyTo = c; inputFocused = true }
                    }
                    if mine {
                        Button("Delete", role: .destructive) { deleteTarget = c }
                    } else {
                        Menu {
                            Button { reported = .comment(c, on: template) } label: { Label("Report", systemImage: "flag") }
                            Button(role: .destructive) { hidePersonFrom = c.id; hidePerson = c.username } label: { Label("Hide this person", systemImage: "person.slash") }
                        } label: { Image(systemName: "ellipsis").frame(width: 32, height: 24).contentShape(Rectangle()) }
                        .accessibilityLabel("More")
                    }
                }
                .font(.system(size: 12, weight: .semibold))
                .foregroundColor(.secondary)
            }
            Spacer(minLength: 8)
            Button { Task { await toggleLike(c) } } label: {
                VStack(spacing: 2) {
                    Image(systemName: c.isLiked ? "heart.fill" : "heart").foregroundColor(c.isLiked ? .red : .secondary)
                    if c.likeCount > 0 { Text("\(c.likeCount)").font(.system(size: 11)).foregroundColor(.secondary) }
                }
            }
            .buttonStyle(.plain)
        }
        .padding(.leading, row.isReply ? 36 : 0)
    }

    private func relative(_ date: Date) -> String {
        let formatter = RelativeDateTimeFormatter()
        formatter.locale = Locale(identifier: AppLanguage.currentCode)
        formatter.unitsStyle = .abbreviated
        return formatter.localizedString(for: date, relativeTo: Date())
    }

    // MARK: Input

    @ViewBuilder
    private var inputBar: some View {
        if commentsEnabled {
            VStack(spacing: 6) {
                if let target = replyTo {
                    HStack {
                        Text(Lf("Replying to @%@", target.username)).font(.system(size: 12)).foregroundColor(.secondary)
                        Spacer()
                        Button { replyTo = nil } label: { Image(systemName: "xmark.circle.fill").foregroundColor(.secondary) }
                            .buttonStyle(.plain)
                    }
                }
                if !attachments.isEmpty {
                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: 8) {
                            ForEach(attachments) { file in
                                HStack(spacing: 4) {
                                    Image(systemName: file.kind == "image" ? "photo" : file.kind == "video" ? "film" : "waveform")
                                    Text(file.name).lineLimit(1).frame(maxWidth: 120)
                                    Button { remove(file) } label: { Image(systemName: "xmark.circle.fill") }
                                        .buttonStyle(.plain)
                                }
                                .font(.system(size: 12))
                                .padding(.horizontal, 8).padding(.vertical, 5)
                                .background(Color.secondary.opacity(0.15))
                                .clipShape(Capsule())
                            }
                        }
                    }
                }
                HStack(alignment: .bottom, spacing: 8) {
                    Menu {
                        PhotosPicker(selection: $photoItems, maxSelectionCount: max(1, TemplateAPI.commentMaxFiles - attachments.count), matching: .any(of: [.images, .videos])) {
                            Label("Photo or video", systemImage: "photo.on.rectangle")
                        }
                        Button { showFilePicker = true } label: { Label("Files", systemImage: "folder") }
                    } label: {
                        Image(systemName: "paperclip").font(.system(size: 20))
                    }
                    .disabled(attachments.count >= TemplateAPI.commentMaxFiles)
                    TextField("Add a comment...", text: $draft, axis: .vertical)
                        .lineLimit(1...4)
                        .focused($inputFocused)
                        .padding(.horizontal, 12).padding(.vertical, 8)
                        .background(Color.secondary.opacity(0.12))
                        .clipShape(RoundedRectangle(cornerRadius: 18))
                        .onChange(of: draft) { value in
                            if value.count > TemplateAPI.commentMaxChars { draft = String(value.prefix(TemplateAPI.commentMaxChars)) }
                        }
                    Button { Task { await post() } } label: {
                        Image(systemName: "paperplane.fill").font(.system(size: 20))
                    }
                    .disabled(posting || (draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && attachments.isEmpty))
                }
            }
            .padding(12)
        } else {
            Text("Comments are turned off")
                .font(.system(size: 14))
                .foregroundColor(.secondary)
                .frame(maxWidth: .infinity)
                .padding(16)
        }
    }

    // MARK: Actions

    private func reload() async {
        session += 1
        loaded = []
        nextPage = 1
        hasMore = true
        loading = false
        firstLoadDone = false
        await loadMore()
    }

    private func loadMore() async {
        guard hasMore, !loading else { return }
        loading = true
        let mine = session
        do {
            let page = try await TemplateAPI.fetchComments(templateId: template.templateId, page: nextPage)
            guard mine == session else { return }
            nextPage += 1
            hasMore = page.hasMore
            commentsEnabled = page.commentsEnabled
            let known = Set(loaded.map { $0.id })
            loaded.append(contentsOf: page.comments.filter { !known.contains($0.id) })
        } catch {
            guard mine == session else { return }
            errorText = error.localizedDescription
        }
        loading = false
        firstLoadDone = true
    }

    private func post() async {
        let text = draft.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !(text.isEmpty && attachments.isEmpty), commentsEnabled else { return }
        guard TemplateAPI.viewer != nil else { errorText = L("Log in to comment"); return }
        posting = true
        defer { posting = false }
        do {
            try await TemplateAPI.postComment(templateId: template.templateId, text: text, replyTo: replyTo?.id, attachments: attachments)
            draft = ""
            attachments = []
            replyTo = nil
            inputFocused = false
            await reload()   // from the newest again: the new comment is on top (or under its parent)
        } catch {
            errorText = error.localizedDescription
        }
    }

    /// Adds one picked file when the server would take it, otherwise tells the user why not.
    private func add(_ make: () throws -> TemplateCommentAttachment) {
        guard attachments.count < TemplateAPI.commentMaxFiles else {
            errorText = Lf("You can attach up to %d files", TemplateAPI.commentMaxFiles)
            return
        }
        do { attachments.append(try make()) } catch { errorText = error.localizedDescription }
    }

    private func remove(_ file: TemplateCommentAttachment) {
        attachments.removeAll { $0.id == file.id }
        try? FileManager.default.removeItem(at: file.fileURL)
    }

    /// Photos and videos from the library: written to a temp file with the right extension, then checked like any file.
    private func addPhotos(_ items: [PhotosPickerItem]) async {
        photoItems = []
        for item in items {
            let type = item.supportedContentTypes.first(where: { $0.conforms(to: .image) || $0.conforms(to: .movie) }) ?? item.supportedContentTypes.first
            let ext = type?.preferredFilenameExtension ?? "jpg"
            guard let data = try? await item.loadTransferable(type: Data.self) else { continue }
            let temp = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + "." + ext)
            do {
                try data.write(to: temp)
                defer { try? FileManager.default.removeItem(at: temp) }
                add { try TemplateAPI.makeCommentAttachment(from: temp, suggestedName: "photo." + ext) }
            } catch { errorText = error.localizedDescription }
        }
    }

    private func toggleLike(_ c: TemplateCommentItem) async {
        guard let index = loaded.firstIndex(where: { $0.id == c.id }) else { return }
        guard TemplateAPI.viewer != nil else { errorText = L("Log in to comment"); return }
        let want = !loaded[index].isLiked
        let before = loaded[index]
        loaded[index].isLiked = want
        loaded[index].likeCount = max(0, before.likeCount + (want ? 1 : -1))
        do {
            let answer = try await TemplateAPI.setCommentLike(commentId: c.id, liked: want)
            if let i = loaded.firstIndex(where: { $0.id == c.id }) {
                loaded[i].isLiked = answer.isLiked
                loaded[i].likeCount = answer.likeCount
            }
        } catch {
            if let i = loaded.firstIndex(where: { $0.id == c.id }) {
                loaded[i].isLiked = before.isLiked
                loaded[i].likeCount = before.likeCount
            }
            errorText = error.localizedDescription
        }
    }

    private func delete(_ c: TemplateCommentItem) async {
        do {
            let gone = Set(try await TemplateAPI.deleteComment(templateId: template.templateId, commentId: c.id))
            loaded.removeAll { gone.contains($0.id) }
            if let target = replyTo, gone.contains(target.id) { replyTo = nil }
        } catch {
            errorText = error.localizedDescription
        }
    }
}
