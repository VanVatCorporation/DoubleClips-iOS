import SwiftUI
import PhotosUI
import UniformTypeIdentifiers
import Combine

// MARK: - Post an asset
//
// 1. Pick the file: one already in my OpenEditz folder, or one from Files (it is uploaded to OpenEditz/Assets first).
// 2. Describe it: kind (guessed from the file), title, tags, description. A preview picture is made from the file when it can be (image,
//    a frame of a video, a font sample), or picked from Photos.
// 3. Confirm: posting shares the file with "anyone with the link" (view only) and lists it here. Restrict it later from My assets,
//    Drive or OpenEditz and it leaves the tab.

struct PostAssetView: View {
    var onPosted: () -> Void = {}
    /// A file the caller already has (a package exported from a package project): chosen when the sheet opens.
    var presetFile: URL? = nil
    var presetTitle: String? = nil

    @Environment(\.dismiss) private var dismiss
    @State private var node: DriveNode?                 // a file already in OpenEditz
    @State private var local: URL?                      // a file picked from Files (uploaded on Post)
    @State private var localFolder: URL?                // a folder picked from Files (its pictures, videos and sounds are uploaded on Post)
    @State private var folderScoped = false             // the security scope of `localFolder` is open (needed until the upload ends)
    @State private var createdFolder: DriveNode?        // the OpenEditz folder made for it: a second try fills it instead of making another
    @State private var importFolder = false             // the importer picks a folder (true) or a file (false)
    @State private var kind: AssetKind = .image
    @State private var title = ""
    @State private var tags = ""
    @State private var text = ""
    @State private var preview: Data?
    @State private var photo: PhotosPickerItem?
    @State private var rights = false
    @State private var allowComments = true
    @State private var showPicker = false
    @State private var showImporter = false
    @StateObject private var transfer = PostTransfer()
    @State private var postTask: Task<Void, Never>?
    @State private var errorText: String?
    /// The upload failed for a quota / plan reason: the form offers "Get more resources" (like the backup sheet).
    @State private var quotaFailure = false

    private var fileName: String? { node?.name ?? local?.lastPathComponent ?? localFolder?.lastPathComponent }
    private var folderChosen: Bool { node?.isFolder == true || localFolder != nil }
    private var canPost: Bool { fileName != nil && rights && title.trimmingCharacters(in: .whitespaces).count >= 2 && !transfer.running }

    static func splitTags(_ raw: String) -> [String] {
        raw.split(whereSeparator: { $0 == "," || $0 == "\n" }).map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
    }

    var body: some View {
        NavigationStack {
            Form {
                Section("File") {
                    if let fileName {
                        Label(fileName, systemImage: "doc").lineLimit(1)
                    }
                    Button { showPicker = true } label: { Label("Choose from OpenEditz", systemImage: "externaldrive") }
                    Button { importFolder = false; showImporter = true } label: { Label("Choose from Files", systemImage: "doc") }
                    Button { importFolder = true; showImporter = true } label: { Label("Choose a folder from Files", systemImage: "folder.badge.plus") }
                }
                if fileName != nil {
                    Section("Details") {
                        Picker("Kind", selection: $kind) {
                            ForEach(AssetKind.allCases.filter { $0 != .collection && ($0 != .folder || folderChosen) }) { Text(LocalizedStringKey($0.singular)).tag($0) }
                        }
                        .disabled(folderChosen)
                        TextField("Title", text: $title)
                        TextField("Tags (comma separated)", text: $tags).textInputAutocapitalization(.never)
                        TextField("Description (optional)", text: $text, axis: .vertical).lineLimit(2...6)
                        Toggle("Let people comment on this", isOn: $allowComments)
                    }
                    Section("Preview picture") {
                        if let preview, let image = UIImage(data: preview) {
                            Image(uiImage: image).resizable().scaledToFit().frame(maxHeight: 140).clipShape(RoundedRectangle(cornerRadius: 10))
                        }
                        PhotosPicker(selection: $photo, matching: .images) {
                            Label(preview == nil ? "Choose a picture" : "Change the picture", systemImage: "photo")
                        }
                    }
                    Section {
                        Toggle("I own this file or have the right to share it", isOn: $rights).tint(Color.mdPrimary)
                    } footer: {
                        Text("Posting shares the file with \"anyone with the link\" (view only) and lists it in the Assets tab for everyone. You can restrict it any time from My assets, Drive or OpenEditz.")
                    }
                }
                if let errorText {
                    Section {
                        Text(errorText).foregroundColor(.red).font(.footnote)
                    }
                }
            }
            .navigationTitle("Post an asset")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() }.disabled(transfer.running) }
                ToolbarItem(placement: .confirmationAction) { Button("Post") { post() }.disabled(!canPost) }
            }
            // The same kind of card as the backup / download popups: file name, bar, "12 MB / 70 MB", percent, Stop. It covers the sheet
            // (nothing behind it can be touched) and the only way out is Stop or the post finishing.
            .overlay { PostTransferCard(transfer: transfer, onStop: stop) }
            .sheet(isPresented: $showPicker) {
                OpenEditzFilePicker { picked in
                    node = picked; local = nil
                    releaseFolder()
                    adopt(name: picked.name, file: nil)
                }
            }
            .fileImporter(isPresented: $showImporter, allowedContentTypes: importFolder ? [.folder] : [.item]) { result in
                guard case .success(let url) = result else { return }
                if importFolder {
                    // a folder: keep its security scope open until the upload has ended (the files are read then, not now)
                    releaseFolder()
                    folderScoped = url.startAccessingSecurityScopedResource()
                    localFolder = url; local = nil; node = nil; createdFolder = nil
                    adopt(name: url.lastPathComponent, file: nil)
                    Task { preview = await Self.firstPicture(in: url) }
                    return
                }
                let scoped = url.startAccessingSecurityScopedResource()
                defer { if scoped { url.stopAccessingSecurityScopedResource() } }
                // copy out of the security scope: the upload happens later
                let copy = FileManager.default.temporaryDirectory.appendingPathComponent("post-\(UUID().uuidString)-\(url.lastPathComponent)")
                do {
                    try FileManager.default.copyItem(at: url, to: copy)
                    releaseFolder()
                    local = copy; node = nil
                    adopt(name: url.lastPathComponent, file: copy)
                } catch { errorText = error.localizedDescription }
            }
            .onChange(of: photo) { _, item in
                guard let item else { return }
                Task {
                    if let data = try? await item.loadTransferable(type: Data.self), let image = UIImage(data: data),
                       let jpeg = AssetPreviewMaker.jpeg(from: image) { preview = jpeg }
                }
            }
        }
        .interactiveDismissDisabled(transfer.running)
        .onAppear {
            if let presetFile, local == nil, node == nil {
                local = presetFile
                if let presetTitle { title = presetTitle }
                adopt(name: presetFile.lastPathComponent, file: presetFile)
            }
        }
        .onDisappear { releaseFolder() }
    }

    /// Closes the folder picked from Files (its security scope) and forgets it.
    private func releaseFolder() {
        if folderScoped, let localFolder { localFolder.stopAccessingSecurityScopedResource() }
        folderScoped = false
        localFolder = nil
    }

    /// A newly chosen file: guess the kind, suggest a title, make the preview picture when the file is here.
    private func adopt(name: String, file: URL?) {
        errorText = nil
        if folderChosen { kind = .folder }
        else if let detected = AssetKind.detect(fileName: name) {
            kind = detected
            if detected == .effect, let file, (try? ClipPresetLibrary.read(file)) != nil { kind = .preset }     // a preset exported under another name
        }
        else if kind == .folder { kind = .pack }
        if title.trimmingCharacters(in: .whitespaces).isEmpty { title = folderChosen ? name : ((name.lowercased().hasSuffix(ClipPreset.suffix) ? (name as NSString).deletingPathExtension : name) as NSString).deletingPathExtension }
        preview = nil
        if let file { Task { preview = await AssetPreviewMaker.jpeg(for: file, kind: kind) } }
    }

    private func post() {
        guard let name = fileName else { return }
        errorText = nil
        quotaFailure = false
        let pickedNode = node
        let pickedLocal = local
        let pickedFolder = localFolder
        let assetKind = pickedFolder != nil ? AssetKind.folder : kind
        let assetTitle = title.trimmingCharacters(in: .whitespaces)
        let assetText = text
        let assetTags = Self.splitTags(tags)
        let assetComments = allowComments
        let picture = preview
        transfer.begin(name: name, uploading: pickedNode == nil && (pickedLocal != nil || pickedFolder != nil))

        postTask = Task {
            defer {
                transfer.finish()
                postTask = nil
            }
            do {
                var target = pickedNode
                if target == nil, let file = pickedLocal {
                    let size = Self.size(of: file)
                    transfer.total = size
                    try await checkQuota(size: size, name: file.lastPathComponent)
                    let folder = try await DoubleClipsDrive.openEditz.ensureFolder(path: ["Assets"])
                    let uploadName = await Self.freeName(file.lastPathComponent, in: folder)
                    let transfer = self.transfer
                    let uploaded = try await DoubleClipsDrive.openEditz.upload(fileURL: file, into: folder, name: uploadName) { sent in
                        Task { @MainActor in transfer.loaded = min(sent, max(size, 1)) }
                    }
                    // uploaded: if posting fails next, a second try reuses this file instead of uploading another copy
                    node = uploaded
                    local = nil
                    try? FileManager.default.removeItem(at: file)
                    target = uploaded
                }
                if target == nil, let source = pickedFolder {
                    target = try await uploadFolder(source, name: name)
                }
                guard let target else { return }
                transfer.phase = .posting
                let asset = try await AssetsClient.shared.publish(node: target, kind: assetKind, title: assetTitle,
                                                                  description: assetText, tags: assetTags, commentsEnabled: assetComments)
                if let picture { try? await AssetsClient.shared.uploadPreview(assetId: asset.id, jpeg: picture) }
                onPosted()
            } catch is CancellationError {
                // Stop (or "Cancel" on the daily-limit warning): nothing to say
            } catch {
                if Task.isCancelled { return }
                let described = (error as? DriveError)?.message ?? error.localizedDescription
                // "Unknown kind." comes from a server that was not updated for folder assets
                errorText = assetKind == .folder && described == "Unknown kind."
                    ? L("The server doesn't know folder assets yet. Update the OpenEditz server, then try again.") : described
                quotaFailure = (error as? DriveError)?.isQuotaLimit ?? false
            }
        }
    }

    // MARK: Posting a folder picked from Files

    /// Uploads the pictures, videos and sounds of `source` (subfolders too, only those holding some) into a new OpenEditz/Assets folder and
    /// returns it. Files already there from an earlier try are skipped, so "Post" again after a failure carries on where it stopped.
    private func uploadFolder(_ source: URL, name: String) async throws -> DriveNode {
        let files = Self.uploadable(in: source)
        guard !files.isEmpty else {
            throw DriveError(status: 400, code: "empty_folder", message: L("That folder has no video, image or audio files."))
        }
        let total = files.reduce(Int64(0)) { $0 + Self.size(of: $1) }
        transfer.total = total
        try await checkQuota(size: total, name: name)

        let root: DriveNode
        if let created = createdFolder { root = created } else {
            let assets = try await DoubleClipsDrive.openEditz.ensureFolder(path: ["Assets"])
            let free = await Self.freeName(name, in: assets)
            root = try await DoubleClipsDrive.openEditz.createFolder(named: free, in: assets)
            createdFolder = root
        }
        var done = 0
        var sent: Int64 = 0
        try await uploadTree(source, into: root, count: files.count, done: &done, sent: &sent, total: total, top: name)
        node = root
        createdFolder = nil
        releaseFolder()
        return root
    }

    private func uploadTree(_ dir: URL, into folder: DriveNode, count: Int, done: inout Int, sent: inout Int64, total: Int64, top: String) async throws {
        let existing = (try? await DoubleClipsDrive.openEditz.list(folder)) ?? []
        let entries = Self.children(of: dir)
        for entry in entries where !entry.isDirectory && Self.belongs(entry.url) {
            try Task.checkCancellation()
            let fileName = entry.url.lastPathComponent
            let fileSize = Self.size(of: entry.url)
            if existing.contains(where: { !$0.isFolder && $0.name.caseInsensitiveCompare(fileName) == .orderedSame }) {
                done += 1; sent += fileSize
                transfer.loaded = min(sent, max(total, 1))
                continue
            }
            transfer.name = Lf("%@ — %d / %d", top, done + 1, count)
            let base = sent
            let transfer = self.transfer
            _ = try await DoubleClipsDrive.openEditz.upload(fileURL: entry.url, into: folder, name: fileName) { now in
                Task { @MainActor in transfer.loaded = min(base + now, max(total, 1)) }
            }
            done += 1; sent += fileSize
        }
        for entry in entries where entry.isDirectory && !Self.uploadable(in: entry.url).isEmpty {
            try Task.checkCancellation()
            let sub: DriveNode
            if let found = existing.first(where: { $0.isFolder && $0.name.caseInsensitiveCompare(entry.url.lastPathComponent) == .orderedSame }) {
                sub = found
            } else {
                sub = try await DoubleClipsDrive.openEditz.createFolder(named: entry.url.lastPathComponent, in: folder)
            }
            try await uploadTree(entry.url, into: sub, count: count, done: &done, sent: &sent, total: total, top: top)
        }
    }

    /// What a folder asset hands out: pictures, videos and sounds only.
    private static func belongs(_ url: URL) -> Bool {
        guard let detected = AssetKind.detect(fileName: url.lastPathComponent) else { return false }
        return detected == .image || detected == .video || detected == .audio
    }

    private static func children(of dir: URL) -> [(url: URL, isDirectory: Bool)] {
        let keys: [URLResourceKey] = [.isDirectoryKey]
        let urls = (try? FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: keys, options: [.skipsHiddenFiles])) ?? []
        return urls.map { ($0, (try? $0.resourceValues(forKeys: Set(keys)).isDirectory) ?? false) }
            .sorted { $0.url.lastPathComponent.localizedStandardCompare($1.url.lastPathComponent) == .orderedAscending }
    }

    /// Every file of the folder (subfolders included) that a folder asset keeps.
    private static func uploadable(in dir: URL) -> [URL] {
        var found: [URL] = []
        for entry in children(of: dir) {
            if entry.isDirectory { found += uploadable(in: entry.url) } else if belongs(entry.url) { found.append(entry.url) }
        }
        return found
    }

    /// The preview picture of a folder asset: its first image (or a frame of its first video).
    private static func firstPicture(in dir: URL) async -> Data? {
        let files = uploadable(in: dir)
        if let image = files.first(where: { AssetKind.detect(fileName: $0.lastPathComponent) == .image }),
           let data = await AssetPreviewMaker.jpeg(for: image, kind: .image) { return data }
        if let video = files.first(where: { AssetKind.detect(fileName: $0.lastPathComponent) == .video }) {
            return await AssetPreviewMaker.jpeg(for: video, kind: .video)
        }
        return nil
    }

    /// Stop: ends the upload (the server throws away the half-sent file) or the post.
    private func stop() {
        postTask?.cancel()
        transfer.answerWarning(false)
    }

    /// Not enough storage left cannot work; the daily upload cap only warns ("Continue anyway", like the backup sheet and the Storage tab).
    private func checkQuota(size: Int64, name: String) async throws {
        guard let me = try? await DoubleClipsDrive.client.me() else { return }     // can't tell: the server has the final say
        let free = max(0, me.quotaBytes - me.usedBytes)
        if size > free {
            throw DriveError(status: 413, code: "quota_exceeded",
                             message: Lf("Not enough space for “%@”: %@ left.", name, StorageModel.bytes(free)))
        }
        let freeToday = me.usage?.uploadFree ?? .max
        if size > freeToday {
            let proceed = await transfer.askWarning(QuotaText.upload(size: size, free: freeToday))
            if !proceed { throw CancellationError() }
        }
    }

    private static func size(of url: URL) -> Int64 {
        (try? FileManager.default.attributesOfItem(atPath: url.path)[.size] as? NSNumber)?.int64Value ?? 0
    }

    /// A name not yet used in the folder ("beat.mp3" -> "beat (1).mp3"): an upload under a taken name is refused by the server.
    private static func freeName(_ name: String, in folder: DriveNode) async -> String {
        guard let existing = try? await DoubleClipsDrive.openEditz.list(folder) else { return name }
        let taken = Set(existing.map { $0.name.lowercased() })
        if !taken.contains(name.lowercased()) { return name }
        let base = (name as NSString).deletingPathExtension
        let ext = (name as NSString).pathExtension
        for i in 1..<1000 {
            let candidate = ext.isEmpty ? "\(base) (\(i))" : "\(base) (\(i)).\(ext)"
            if !taken.contains(candidate.lowercased()) { return candidate }
        }
        return name
    }
}

// MARK: - The progress of a post

/// What the post is doing right now; drives {@link PostTransferCard}.
@MainActor
final class PostTransfer: ObservableObject {
    enum Phase: Equatable {
        case idle
        case uploading                 // the file goes to OpenEditz/Assets
        case posting                   // the catalog entry and its picture
        case warning(String)           // the file probably won't fit today's upload allowance: Continue anyway / Cancel
    }

    @Published var phase: Phase = .idle
    @Published var name = ""
    @Published var loaded: Int64 = 0
    /// 0 = nothing to upload (the file is already in OpenEditz) or not known yet.
    @Published var total: Int64 = 0
    private var warningAnswer: CheckedContinuation<Bool, Never>?

    var running: Bool { phase != .idle }
    var fraction: Double? { total > 0 ? min(max(Double(loaded) / Double(total), 0), 1) : nil }

    func begin(name: String, uploading: Bool) {
        self.name = name
        loaded = 0
        total = 0
        phase = uploading ? .uploading : .posting
    }

    func finish() {
        warningAnswer?.resume(returning: false)
        warningAnswer = nil
        phase = .idle
        loaded = 0
        total = 0
    }

    /// Shows the daily-limit warning and waits for the answer.
    func askWarning(_ message: String) async -> Bool {
        phase = .warning(message)
        return await withCheckedContinuation { warningAnswer = $0 }
    }

    func answerWarning(_ proceed: Bool) {
        guard let answer = warningAnswer else { return }
        warningAnswer = nil
        if proceed { phase = .uploading }
        answer.resume(returning: proceed)
    }
}

/// The card shown while a post runs: the same pieces as the Storage download popup (name, bar, "12 MB / 70 MB", percent, Stop) and
/// the backup sheet's daily-limit warning. An overlay on the whole sheet, not a nested sheet: it can't be swiped away.
struct PostTransferCard: View {
    @ObservedObject var transfer: PostTransfer
    let onStop: () -> Void

    var body: some View {
        if transfer.running {
            ZStack {
                Color.black.opacity(0.45)
                    .ignoresSafeArea()
                    .contentShape(Rectangle())
                    .onTapGesture { }                      // swallow taps: the form behind is locked

                VStack(spacing: 14) {
                    switch transfer.phase {
                    case .warning(let message):
                        Image(systemName: "exclamationmark.triangle.fill").font(.system(size: 40)).foregroundStyle(.orange)
                        Text(QuotaText.uploadTitle).font(.headline)
                        Text(L(message)).font(.footnote).multilineTextAlignment(.center).foregroundColor(.secondary)
                        HStack {
                            Button("Cancel") { transfer.answerWarning(false) }.buttonStyle(.bordered)
                            Button("Continue anyway") { transfer.answerWarning(true) }.buttonStyle(.borderedProminent)
                        }
                    case .posting:
                        Text("Posting…").font(.headline)
                        Text(transfer.name).font(.subheadline).foregroundColor(.secondary).lineLimit(1).truncationMode(.middle)
                        ProgressView().progressViewStyle(.linear)          // no size to count: indeterminate
                        stopButton
                    default:
                        Text("Uploading to OpenEditz…").font(.headline)
                        Text(transfer.name).font(.subheadline).foregroundColor(.secondary).lineLimit(1).truncationMode(.middle)
                        if let fraction = transfer.fraction {
                            ProgressView(value: fraction).progressViewStyle(.linear)
                        } else {
                            ProgressView().progressViewStyle(.linear)
                        }
                        HStack {
                            Text(sizeText).font(.footnote.monospacedDigit()).foregroundColor(.secondary)
                            Spacer()
                            if let fraction = transfer.fraction {
                                Text("\(Int((fraction * 100).rounded()))%").font(.footnote.monospacedDigit()).foregroundColor(.secondary)
                            }
                        }
                        stopButton
                    }
                }
                .padding(20)
                .frame(maxWidth: 320)
                .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 16))
                .padding(24)
            }
            .transition(.opacity)
            .accessibilityAddTraits(.isModal)
        }
    }

    private var stopButton: some View {
        Button(role: .cancel) { onStop() } label: { Text("Stop").frame(maxWidth: .infinity) }
            .buttonStyle(.bordered)
    }

    /// "12 MB / 70 MB", or just what has gone when the total isn't known.
    private var sizeText: String {
        let loaded = StorageModel.bytes(transfer.loaded)
        guard transfer.total > 0 else { return loaded }
        return "\(loaded) / \(StorageModel.bytes(transfer.total))"
    }
}

// MARK: - A file in my OpenEditz folder

struct OpenEditzFilePicker: View {
    let onPick: (DriveNode) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var trail: [DriveNode] = []
    @State private var items: [DriveNode] = []
    @State private var loading = false
    @State private var errorText: String?

    var body: some View {
        NavigationStack {
            List {
                if let errorText { Text(errorText).foregroundColor(.red).font(.footnote) }
                ForEach(items) { node in
                    Button {
                        if node.isFolder { trail.append(node); Task { await load() } } else { onPick(node); dismiss() }
                    } label: {
                        HStack {
                            Image(systemName: node.isFolder ? "folder" : "doc")
                            Text(node.name).lineLimit(1)
                            Spacer()
                            if !node.isFolder { Text(ByteCountFormatter.string(fromByteCount: node.size, countStyle: .binary)).font(.footnote).foregroundColor(.secondary) }
                        }
                        .foregroundColor(.primary)
                    }
                }
            }
            .overlay { if loading { ProgressView() } else if items.isEmpty && errorText == nil { Text("Nothing here").foregroundColor(.secondary) } }
            .navigationTitle(trail.last?.name ?? "OpenEditz")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
                ToolbarItem(placement: .topBarLeading) {
                    if !trail.isEmpty { Button { trail.removeLast(); Task { await load() } } label: { Image(systemName: "chevron.left") } }
                }
                // Inside a folder: post THIS folder (with everything in it) as a folder asset.
                ToolbarItem(placement: .confirmationAction) {
                    if let current = trail.last { Button("Use this folder") { onPick(current); dismiss() } }
                }
            }
            .task { await load() }
        }
    }

    private func load() async {
        loading = true
        defer { loading = false }
        do {
            let list = try await DoubleClipsDrive.openEditz.list(trail.last)
            items = list.sorted { ($0.isFolder ? 0 : 1, $0.name.lowercased()) < ($1.isFolder ? 0 : 1, $1.name.lowercased()) }
            errorText = nil
        } catch {
            items = []
            errorText = (error as? DriveError)?.message ?? error.localizedDescription
        }
    }
}
