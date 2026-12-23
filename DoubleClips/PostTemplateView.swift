import SwiftUI

// MARK: - Post template: the four cards
//
// Android's layout_post_template.xml (a ViewFlipper), same four pages:
//   1. Preview         the rendered template video, looping, with Next
//   2. Edit details    thumbnail, title, description; Save draft / Upload template
//   3. Uploading       progress bar, thumbnail, status; Back / Retry when it fails
//   4. Completed       "Upload Completed!", the template id, Done
// The same post-template API as Android and desktop (see TemplatePosting.swift).

struct PostTemplateView: View {
    let draft: PostTemplateDraft
    
    @Environment(\.dismiss) private var dismiss
    @StateObject private var uploader = TemplateUploader()
    @StateObject private var player = TemplatePreviewPlayer()
    
    @State private var step = 0
    @State private var forward = true
    @State private var title = ""
    @State private var descriptionText = ""
    /// "Let viewers comment": on by default; off = existing comments stay readable, nobody can add new ones.
    @State private var allowComments = true
    /// "Let viewers edit this template": on by default; off = it can only be used (exported), not opened in the editor.
    @State private var allowEdit = true
    /// "Edit with my resources", the child of allowEdit: the project itself goes up too, so viewers can open it from the preview.
    /// Off by default, because it shares the author's media.
    @State private var shareProject = false
    @State private var projectContents: TemplateProjectZip.Contents?
    @State private var showLoginAlert = false
    @State private var templateId = ""
    /// "Group the same clip": on by default, like CapCut's template maker.
    @State private var groupSameClips = true
    /// The grouping the author made in the Custom Group editor (clip id -> group label); nil = the automatic one.
    @State private var customGroups: [UUID: String]?
    /// The timeline JSON and numbers for `customGroups`.
    @State private var customResult: PostTemplateDraft.GroupResult?
    @State private var showCustomGroups = false
    @FocusState private var focused: Field?
    private enum Field { case title, description }
    
    /// What the grouping gives right now: the author's own when they edited it, else the automatic one.
    private var grouping: (json: String, groupCount: Int, slotCount: Int) {
        if let customResult { return (customResult.json, customResult.groupCount, customResult.slotCount) }
        return (draft.groupedTimelineJSON, draft.groupCount, draft.groupedSlotCount)
    }
    
    private var thumbnail: UIImage? {
        draft.previewImage.flatMap { UIImage(contentsOfFile: $0.path) }
    }
    
    var body: some View {
        ZStack {
            Color(uiColor: .systemBackground).ignoresSafeArea()
            Group {
                switch step {
                case 0: previewCard
                case 1: detailsCard
                case 2: uploadingCard
                default: completedCard
                }
            }
            .transition(.asymmetric(
                insertion: .move(edge: forward ? .trailing : .leading),
                removal: .move(edge: forward ? .leading : .trailing)))
            .id(step)
        }
        .clipped()
        .sheet(isPresented: $showCustomGroups) {
            TemplateCustomGroupView(draft: draft, initial: customGroups) { assignment, isAutomatic in
                if isAutomatic {
                    customGroups = nil
                    customResult = nil
                } else if let made = draft.regroup?(assignment) {
                    customGroups = assignment
                    customResult = made
                }
            }
        }
        .onAppear { player.activate(draft.previewVideo) }
        .onDisappear { player.deactivate() }
        .onChange(of: uploader.state) { state in
            if case .done(let id) = state {
                templateId = id
                go(to: 3)
            }
        }
        .alert("Login required", isPresented: $showLoginAlert) {
            Button("OK", role: .cancel) { }
        } message: {
            Text("Please login to post template")
        }
    }
    
    private func go(to newStep: Int) {
        guard newStep != step else { return }
        forward = newStep > step
        withAnimation(.easeInOut(duration: 0.28)) { step = newStep }
        // The preview only plays while its card is showing.
        if newStep == 0 { player.activate(draft.previewVideo) } else { player.pause() }
    }
    
    // MARK: 1. Preview
    
    private var previewCard: some View {
        ZStack {
            Color.black.ignoresSafeArea()
            VStack(spacing: 0) {
                topBar("Preview", dark: true) { dismiss() }
                TemplatePlayerLayerView(player: player.player)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .onTapGesture { player.toggle() }
                bigButton("Next", filled: true) { go(to: 1) }
                    .padding(16)
            }
        }
    }
    
    // MARK: 2. Edit details
    
    private var detailsCard: some View {
        VStack(spacing: 0) {
            topBar("Edit details", dark: false) { go(to: 0) }
            ScrollView {
                VStack(alignment: .leading, spacing: 18) {
                    HStack(alignment: .top, spacing: 14) {
                        Group {
                            if let thumbnail {
                                Image(uiImage: thumbnail).resizable().scaledToFill()
                            } else {
                                Color.secondary.opacity(0.2)
                            }
                        }
                        .frame(width: 96, height: 128)
                        .clipShape(RoundedRectangle(cornerRadius: 10))
                        
                        TextField("Template title...", text: $title, axis: .vertical)
                            .lineLimit(1...3)
                            .font(.system(size: 17, weight: .semibold))
                            .focused($focused, equals: .title)
                    }
                    Divider()
                    ZStack(alignment: .topLeading) {
                        if descriptionText.isEmpty {
                            Text("Add description...").foregroundColor(.secondary).padding(.top, 8).padding(.leading, 5)
                        }
                        TextEditor(text: $descriptionText)
                            .scrollContentBackground(.hidden)
                            .frame(minHeight: 110)
                            .focused($focused, equals: .description)
                    }
                    Divider()
                    groupSwitch
                    Divider()
                    Toggle(isOn: $allowComments) {
                        Text("Let viewers comment").font(.system(size: 16, weight: .semibold))
                    }
                    .tint(Color.mdPrimary)
                    Divider()
                    Toggle(isOn: $allowEdit) {
                        Text("Let viewers edit this template").font(.system(size: 16, weight: .semibold))
                    }
                    .tint(Color.mdPrimary)
                    .onChange(of: allowEdit) { on in if !on { shareProject = false } }
                    shareProjectSwitch
                    Divider()
                    contentsSummary
                }
                .padding(16)
            }
            .scrollDismissesKeyboard(.interactively)
            
            HStack(spacing: 12) {
                bigButton("Save draft", filled: false) { dismiss() }
                bigButton("Upload template", filled: true) { startUpload() }
            }
            .padding(16)
        }
    }
    
    /// Greyed out and off while editing isn't allowed.
    private var shareProjectSwitch: some View {
        VStack(alignment: .leading, spacing: 6) {
            Toggle(isOn: $shareProject) {
                Text("Edit with my resources").font(.system(size: 15, weight: .semibold))
            }
            .tint(Color.mdPrimary)
            Group {
                if let contents = projectContents {
                    Text(Lf("People can open a copy of this project from the preview, with its photos, videos and sounds. Adds about %@ to the upload.",
                            TimelineExporter.formatBytes(contents.bytes))
                         + (contents.missing.isEmpty ? "" : " " + Lf("Missing files that will be left out: %@", contents.missing.joined(separator: ", "))))
                } else {
                    Text("People can open a copy of this project from the preview, with its photos, videos and sounds.")
                }
            }
            .font(.system(size: 12))
            .foregroundColor(.secondary)
            .fixedSize(horizontal: false, vertical: true)
        }
        .padding(.leading, 24)
        .disabled(!allowEdit)
        .opacity(allowEdit ? 1 : 0.4)
        .task {
            let path = draft.projectPath, json = draft.projectTimelineJSON
            projectContents = await Task.detached { try? TemplateProjectZip.collect(projectPath: path, timelineJSON: json) }.value
        }
    }
    
    /// "Group the same clip": clips that use one source share a slot (and a coloured dot) when someone uses the template. "Custom group"
    /// below it lets the author change the groups by hand; it is greyed out while the switch is off.
    private var groupSwitch: some View {
        let result = grouping
        let canGroup = draft.replaceableCount > 1
        return VStack(alignment: .leading, spacing: 10) {
            Toggle(isOn: Binding(
                get: { groupSameClips && canGroup },
                set: { groupSameClips = $0 }
            )) {
                Text("Group the same clip").font(.system(size: 16, weight: .semibold))
            }
            .tint(Color.mdPrimary)
            .disabled(!canGroup)
            
            Group {
                if !canGroup {
                    Text("Only one clip can be replaced, so there is nothing to group.")
                } else if !groupSameClips {
                    Text("Every clip is its own slot: \(draft.replaceableCount) to fill one by one.")
                } else if result.groupCount == 0 {
                    Text("No photo or piece of a video is used twice. Use Custom group to put clips together yourself.")
                } else {
                    Text(Lf(result.slotCount == 1
                            ? "Clips in a group share one slot. People pick that media once, then can still change single clips. That makes %lld slot to fill first instead of %lld."
                            : "Clips in a group share one slot. People pick that media once, then can still change single clips. That makes %lld slots to fill first instead of %lld.",
                            Int64(result.slotCount), Int64(draft.replaceableCount)))
                }
            }
            .font(.system(size: 12))
            .foregroundColor(.secondary)
            .fixedSize(horizontal: false, vertical: true)
            
            customGroupButton(enabled: groupSameClips && canGroup, result: result)
        }
    }
    
    /// Opens the editor. Always drawn, greyed out and not tappable while the switch is off.
    private func customGroupButton(enabled: Bool, result: (json: String, groupCount: Int, slotCount: Int)) -> some View {
        Button { showCustomGroups = true } label: {
            HStack(spacing: 12) {
                Image(systemName: "square.grid.2x2").font(.system(size: 18)).frame(width: 24)
                VStack(alignment: .leading, spacing: 2) {
                    Text("Custom group").font(.system(size: 15, weight: .semibold))
                    Text(customGroups == nil
                         ? L("Automatic")
                         : Lf(result.groupCount == 1 ? "Edited by you · %lld group" : "Edited by you · %lld groups", Int64(result.groupCount)))
                        .font(.system(size: 12)).foregroundColor(.secondary)
                }
                Spacer()
                Image(systemName: "chevron.right").font(.system(size: 13, weight: .semibold)).foregroundColor(.secondary)
            }
            .padding(12)
            .background(Color.secondary.opacity(0.12))
            .clipShape(RoundedRectangle(cornerRadius: 12))
        }
        .buttonStyle(.plain)
        .disabled(!enabled)
        .opacity(enabled ? 1 : 0.4)
    }
    
    /// What the template is made of, so the author knows what goes up.
    private var contentsSummary: some View {
        VStack(alignment: .leading, spacing: 10) {
            summaryRow("rectangle.dashed", Lf(draft.replaceableCount == 1 ? "%lld clip to replace" : "%lld clips to replace", draft.replaceableCount),
                       tint: nil)
            summaryRow("lock.fill", Lf("%lld locked", draft.lockedCount), tint: nil)
            summaryRow("clock", ExportSheetView.formatDuration(draft.duration), tint: nil)
            summaryRow("doc.on.doc", Lf(draft.contentFiles.count == 1 ? "%lld file to upload" : "%lld files to upload", draft.contentFiles.count)
                       + (draft.contentBytes > 0 ? " · " + TimelineExporter.formatBytes(draft.contentBytes) : ""), tint: nil)
            ForEach(draft.warnings, id: \.self) { warning in
                summaryRow("exclamationmark.triangle.fill", warning, tint: .orange)
            }
        }
        .font(.system(size: 14))
    }
    
    private func summaryRow(_ icon: String, _ text: String, tint: Color?) -> some View {
        HStack(alignment: .top, spacing: 10) {
            Image(systemName: icon).frame(width: 20).foregroundColor(tint ?? .secondary)
            Text(L(text)).foregroundColor(tint ?? .primary).fixedSize(horizontal: false, vertical: true)
        }
    }
    
    // MARK: 3. Uploading
    
    private var uploadFailed: String? {
        if case .failed(let message) = uploader.state { return message }
        return nil
    }
    
    private var uploadingCard: some View {
        VStack(spacing: 22) {
            Spacer()
            Group {
                if let thumbnail {
                    Image(uiImage: thumbnail).resizable().scaledToFill()
                } else {
                    Color.secondary.opacity(0.2)
                }
            }
            .frame(width: 120, height: 160)
            .clipShape(RoundedRectangle(cornerRadius: 12))
            
            GeometryReader { geo in
                ZStack(alignment: .leading) {
                    Capsule().fill(Color.secondary.opacity(0.25))
                    Capsule()
                        .fill(uploadFailed == nil ? Color.mdPrimary : Color.red)
                        .frame(width: geo.size.width * (uploadFailed == nil ? uploader.progress : 1))
                        .animation(.linear(duration: 0.15), value: uploader.progress)
                }
            }
            .frame(height: 10)
            .padding(.horizontal, 32)
            
            Text(L(statusText))
                .font(.system(size: 15))
                .foregroundColor(uploadFailed == nil ? .primary : .red)
                .multilineTextAlignment(.center)
                .padding(.horizontal, 32)
            
            if uploadFailed != nil {
                HStack(spacing: 12) {
                    bigButton("Back", filled: false) { uploader.reset(); go(to: 1) }
                    bigButton("Retry", filled: true) { startUpload() }
                }
                .padding(.horizontal, 32)
            } else {
                Button("Cancel") { uploader.reset(); go(to: 1) }
                    .foregroundColor(.secondary)
            }
            Spacer()
        }
    }
    
    private var statusText: String {
        if let message = uploadFailed { return Lf("Failed to upload: %@", message) }
        if uploader.isPacking { return L("Packing your project...") }
        return Lf("Uploading... %lld%%", Int(uploader.progress * 100))
    }
    
    // MARK: 4. Completed
    
    private var completedCard: some View {
        VStack(spacing: 16) {
            Spacer()
            Image(systemName: "checkmark.circle.fill")
                .font(.system(size: 84))
                .foregroundColor(.green)
            Text("Upload Completed!").font(.system(size: 22, weight: .bold))
            if !templateId.isEmpty {
                Text("Template ID: \(templateId)")
                    .font(.system(size: 14))
                    .foregroundColor(.secondary)
                    .textSelection(.enabled)
            }
            Spacer()
            bigButton("Done", filled: true) { dismiss() }
                .padding(16)
        }
    }
    
    // MARK: Upload
    
    private func startUpload() {
        guard let username = AuthRepository.shared.currentUser?.username, !username.isEmpty else {
            showLoginAlert = true
            return
        }
        focused = nil
        let cleanTitle = title.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanDescription = descriptionText.trimmingCharacters(in: .whitespacesAndNewlines)
        let finalTitle = cleanTitle.isEmpty ? draft.defaultTitle : cleanTitle
        // Android: an empty description falls back to the title as well.
        let finalDescription = cleanDescription.isEmpty ? finalTitle : cleanDescription
        
        // No ffmpegCommand: it stays NULL (iOS has no FFmpeg), the timeline is the template.
        let fields: [(String, String)] = [
            ("accountUsername", username),
            ("accountPassword", Constants.TEMPLATE_POST_PASSWORD_PLACEHOLDER),
            ("templateTitle", finalTitle),
            ("templateDescription", finalDescription),
            ("templateTimelineJson", groupSameClips && grouping.groupCount > 0 ? grouping.json : draft.timelineJSON),
            ("templateTotalClips", String(draft.replaceableCount)),
            ("commentsEnabled", allowComments ? "true" : "false"),
            ("editable", allowEdit ? "true" : "false"),
            ("editWithResources", allowEdit && shareProject ? "true" : "false")
        ]
        var files: [(field: String, file: PostFile)] = draft.contentFiles.map { ("videoFiles", $0) }
        if let image = draft.previewImage { files.append(("previewFiles", PostFile(url: image, name: "preview.png"))) }
        files.append(("previewFiles", PostFile(url: draft.previewVideo, name: Constants.DEFAULT_PREVIEW_CLIP_FILENAME)))
        
        go(to: 2)
        uploader.upload(to: URL(string: Constants.TEMPLATE_POST_URL)!, fields: fields, files: files,
                        projectZip: allowEdit && shareProject ? { [draft] progress, isCancelled in
            let contents = try TemplateProjectZip.collect(projectPath: draft.projectPath, timelineJSON: draft.projectTimelineJSON)
            return try TemplateProjectZip.write(contents, title: finalTitle, progress: progress, isCancelled: isCancelled)
        } : nil)
    }
    
    // MARK: Pieces
    
    private func topBar(_ title: String, dark: Bool, back: @escaping () -> Void) -> some View {
        ZStack {
            Text(LocalizedStringKey(title)).font(.system(size: 17, weight: .bold))
            HStack {
                Button(action: back) {
                    Image(systemName: "chevron.backward")
                        .font(.system(size: 20, weight: .medium))
                        .frame(width: 50, height: 50)
                }
                Spacer()
            }
        }
        .foregroundColor(dark ? .white : .primary)
        .frame(height: 50)
    }
    
    private func bigButton(_ title: String, filled: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(LocalizedStringKey(title))
                .font(.system(size: 16, weight: .bold))
                .frame(maxWidth: .infinity)
                .padding(.vertical, 14)
                .foregroundColor(filled ? .white : Color.mdPrimary)
                .background(filled ? Color.mdPrimary : Color.mdPrimary.opacity(0.12))
                .clipShape(RoundedRectangle(cornerRadius: 12))
        }
    }
}
