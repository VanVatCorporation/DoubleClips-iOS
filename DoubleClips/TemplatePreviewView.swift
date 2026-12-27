import SwiftUI

struct TemplatePreviewView: View {
    /// The list the user came from (feed / search / liked / saved). Shared with that screen: swiping near the end
    /// loads the next page into the same list, so the grid underneath grows too.
    @ObservedObject var pager: TemplatePager
    @State var initialScrollIndex: Int // Which item to start on
    /// The template the ... menu's "Hide this template" was chosen for: the popup asks before it is hidden.
    @State private var pendingHide: TemplateData?
    /// The template whose author the ... menu's "Hide this person" was chosen for.
    @State private var pendingHideAuthor: TemplateData?
    /// The template the ... menu's "Report" was chosen for.
    @State private var reportedPost: ReportedPost?
    /// What to say when there is no mail app to send a report with.
    @State private var reportNote: String?
    /// The template the share sheet is open for.
    @State private var shared: SharedPost?
    /// Saving a template's video to Photos: how it went.
    @State private var saveNote: String?
    @State private var saving = false

    @Environment(\.presentationMode) var presentationMode
    
    /// The creator whose page this was opened from: going to that page goes back instead.
    private let fromCreator: String?
    /// The creator page open over the preview.
    @State private var creator: CreatorRoute?

    private func openCreator(_ username: String) {
        if username.lowercased() == fromCreator?.lowercased() { presentationMode.wrappedValue.dismiss() } else { creator = CreatorRoute(username) }
    }

    init(pager: TemplatePager, initialScrollIndex: Int = 0, fromCreator: String? = nil) {
        self.pager = pager
        self.fromCreator = fromCreator
        _initialScrollIndex = State(initialValue: initialScrollIndex)
    }
    
    /// "Hide this template" (in the share sheet): remembered at once, then the preview goes on to the next template (the previous one at
    /// the end of the list; back to the list when it was the only one). The hidden page leaves the list once it is off screen, and the page
    /// being looked at keeps its place. Settings > Hidden content shows the template again.
    private func hideTemplate(_ template: TemplateData) {
        HiddenContent.shared.hide(template)
        leave(template)
    }

    /// "Hide this person": the same, for everything they posted.
    private func hideAuthor(of template: TemplateData) {
        HiddenContent.shared.hideAuthor(template.templateAuthor, from: template.templateId)
        leave(template)
    }

    /// Goes on to the nearest template that isn't hidden and takes the hidden ones out of the list.
    private func leave(_ template: TemplateData) {
        guard let index = pager.items.firstIndex(where: { $0.id == template.id }) else {
            pager.dropHiddenFromList()
            presentationMode.wrappedValue.dismiss()
            return
        }
        let stays = { (i: Int) in !HiddenContent.shared.hides(pager.items[i]) }
        let target: Int? = ((index + 1)..<pager.items.count).first(where: stays) ?? (0..<index).last(where: stays)
        guard let target else {
            pager.dropHiddenFromList()
            presentationMode.wrappedValue.dismiss()           // the only one: nothing to go on to
            return
        }
        withAnimation(.easeInOut(duration: 0.3)) { initialScrollIndex = target }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.45) {
            guard pager.items.indices.contains(initialScrollIndex) else { return }
            let current = pager.items[initialScrollIndex].id
            guard pager.dropHiddenFromList(), let moved = pager.items.firstIndex(where: { $0.id == current }) else { return }
            // the list is shorter: the same template is now one place earlier (no animation: nothing should seem to move)
            var transaction = Transaction()
            transaction.disablesAnimations = true
            withTransaction(transaction) { initialScrollIndex = moved }
        }
    }

    /// The share sheet's second row. My own templates are neither reported nor hidden.
    private func actions(for post: SharedPost) -> [ShareAction] {
        guard let template = pager.items.first(where: { $0.templateId == post.id }) else { return [] }
        var list = [ShareAction(title: "Save", icon: "square.and.arrow.down") { save(template) }]
        if pager.source != .mine, template.templateAuthor.lowercased() != TemplateAPI.currentOwner {
            list.append(ShareAction(title: "Report", icon: "flag") { reportedPost = .template(template) })
            list.append(ShareAction(title: "Not interested", icon: "eye.slash") { pendingHide = template })
            if !template.templateAuthor.isEmpty {
                list.append(ShareAction(title: "Hide this person", icon: "person.slash") { pendingHideAuthor = template })
            }
        }
        return list
    }

    /// The template's video, to Photos.
    private func save(_ template: TemplateData) {
        guard !saving, let url = URL(string: template.templateVideoLink) else { return }
        saving = true
        Task {
            do {
                let (file, response) = try await URLSession.shared.download(from: url)
                let video = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".mp4")
                defer { try? FileManager.default.removeItem(at: file); try? FileManager.default.removeItem(at: video) }
                guard (response as? HTTPURLResponse)?.statusCode == 200 else { throw TemplateAPIError.badResponse }
                try FileManager.default.moveItem(at: file, to: video)
                try await ExportDestination.saveToPhotos(video)
                saveNote = L("Saved to Photos.")
            } catch {
                saveNote = error.localizedDescription
            }
            saving = false
        }
    }

    var body: some View {
        GeometryReader { proxy in
            ZStack(alignment: .topLeading) {
                Color.black.edgesIgnoringSafeArea(.all) // Ensure black background
                
                if pager.items.isEmpty {
                    Text("No Templates")
                        .foregroundColor(.white)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else {
                    // Vertical Paging using Rotated TabView
                    // Width and Height are swapped for the container
                    TabView(selection: $initialScrollIndex) {
                        // keyed by the template, not by its place: when a hidden template leaves the list the pages after it keep their own
                        // video and timeline instead of inheriting those of the page that was removed
                        ForEach(Array(pager.items.enumerated()), id: \.element.id) { index, template in
                            TemplatePreviewItemView(
                                template: template,
                                index: index,
                                currentIndex: initialScrollIndex,
                                onBecameActive: { pager.loadNextIfNeeded(afterIndex: index) },
                                covered: creator != nil,
                                onOpenCreator: { openCreator(template.templateAuthor) },
                                onShare: { shared = SharedPost(template: template) }
                            )
                            .background(ScrollEdgeEffectProbe()) // switches the paging scroll view's edge blur off
                            .tag(index)
                            .frame(width: proxy.size.width, height: proxy.size.height)
                            // The notch and the home bar lie across the rotated pager, which moves its pages sideways by half their
                            // difference (14 pt on an iPhone 17 Pro): put the page back on the screen's left edge.
                            .visualEffect { page, place in page.offset(x: -place.frame(in: .named("templatePager")).minX) }
                            .rotationEffect(.degrees(-90)) // Counter-rotate content
                        }
                    }
                    .frame(width: proxy.size.height, height: proxy.size.width) // Horizontal becomes Vertical dimensions
                    .rotationEffect(.degrees(90), anchor: .topLeading) // Rotate container
                    .offset(x: proxy.size.width) // Shift back to view coordinates
                    .tabViewStyle(PageTabViewStyle(indexDisplayMode: .never))
                    .hidingScrollEdgeEffect()
                }
            }
        }
        .coordinateSpace(name: "templatePager")
        // A swipe to the left opens the creator's page (not over the strip and the button at the bottom: the strip is dragged sideways).
        .simultaneousGesture(DragGesture(minimumDistance: 40, coordinateSpace: .global).onEnded { drag in
            let move = drag.translation
            guard move.width < -80, abs(move.width) > 2 * abs(move.height),
                  drag.startLocation.y < UIScreen.main.bounds.height - 80 - Constants.TEMPLATE_STRIP_BLOCK_HEIGHT,
                  pager.items.indices.contains(initialScrollIndex) else { return }
            openCreator(pager.items[initialScrollIndex].templateAuthor)
        })
        .navigationDestination(item: $creator) { CreatorView(username: $0.username) }
        .navigationBarBackButtonHidden(true)
        .toolbar(.hidden, for: .navigationBar) // the bar's scroll-edge blur would be drawn down the rotated page's side
        .toolbar(.hidden, for: .tabBar) // Hide Tab Bar if present
        .edgesIgnoringSafeArea(.all)
        .onDisappear { pager.dropHiddenFromList() }
        .sheet(item: $shared) { post in ShareSheetView(post: post, actions: actions(for: post)) }
        .overlay {
            if saving {
                ProgressView("Saving…").tint(.white).foregroundColor(.white)
                    .padding(22).background(Color.black.opacity(0.7), in: RoundedRectangle(cornerRadius: 14))
            }
        }
        .alert(saveNote ?? "", isPresented: Binding(get: { saveNote != nil }, set: { if !$0 { saveNote = nil } })) { Button("OK", role: .cancel) {} }
        .hideTemplateConfirmation($pendingHide) { hideTemplate($0) }
        .hidePersonConfirmation(Binding(get: { pendingHideAuthor?.templateAuthor }, set: { if $0 == nil { pendingHideAuthor = nil } })) { _ in
            if let template = pendingHideAuthor { hideAuthor(of: template) }
        }
        .reportSheet($reportedPost, note: $reportNote)
        .reportNote($reportNote)
        .overlay(
            // Back Button (Top Left)
            Button(action: {
                presentationMode.wrappedValue.dismiss()
            }) {
                Image(systemName: "chevron.left")
                    .resizable()
                    .aspectRatio(contentMode: .fit)
                    .frame(width: 24, height: 24)
                    .foregroundColor(.white)
                    .padding()
                    .background(Color.black.opacity(0.3))
                    .clipShape(Circle())
            }
            .padding(.top, 40) // Status bar padding
            .padding(.leading, 16)
            , alignment: .topLeading
        )
        // Mock Comments Overlay Container (Empty for now)
        .overlay(
            VStack {
                Spacer()
                // Placeholder for CommentAreaScreen if needed later
            }
        )
    }
}

struct TemplatePreviewItemView: View {
    let template: TemplateData
    let index: Int
    let currentIndex: Int
    /// This page came on screen (the parent loads the next page when it is near the end of the list).
    var onBecameActive: () -> Void = { }
    /// A creator's page is open over the preview: the video waits.
    var covered = false
    var onOpenCreator: () -> Void = { }
    /// The share button.
    var onShare: () -> Void = {}
    @ObservedObject private var follows = CreatorFollows.shared
    
    /// Likes, bookmarks and counters: the newest numbers the app knows (grid, Profile lists and this page agree).
    @ObservedObject private var states = TemplateStateStore.shared
    private var live: TemplateData { states.applied(template) }
    
    // Computed property for active state
    var isActive: Bool {
        index == currentIndex
    }
    
    /// The preview video + its clock (the strip follows it); only holds a video while this page is on screen.
    @StateObject private var preview = TemplatePreviewPlayer()
    /// The template's clips for the strip under the video (from its timeline JSON)...
    @State private var timelineInfo: TemplateTimelineInfo?
    /// ...or, for an old template without a timeline, one white stripe per clip slot.
    @State private var legacyInfo: TemplateTimelineInfo?
    /// Why the timeline couldn't be loaded (the strip then says so instead of drawing stand-in stripes).
    @State private var timelineError: String?
    @State private var showOldTemplate = false
    
    @State private var showLoginAlert: Bool = false
    @State private var loginMessage: String = "Please login to like this template"
    @State private var actionError: String?
    // "Use template" -> TemplateExportView (Android: TemplateExportActivity)
    @State private var showTemplateExport: Bool = false
    /// The comments sheet of this template.
    @State private var showComments: Bool = false
    /// "Edit template": downloads the project the author shared and opens it in the editor.
    @StateObject private var projectOpener = TemplateProjectOpener()
    
    // Like / bookmark: the heart answers at once, the request carries the wanted state, the server's numbers replace ours,
    // and a failure puts everything back (all in TemplateAPI).
    func toggleLike() {
        guard TemplateAPI.viewer != nil else {
            loginMessage = L("Please login to like this template")
            showLoginAlert = true
            return
        }
        let want = !(live.isLiked ?? false)
        Task {
            do { try await TemplateAPI.setLike(template, liked: want) }
            catch { actionError = error.localizedDescription }
        }
    }
    
    func toggleBookmark() {
        guard TemplateAPI.viewer != nil else {
            loginMessage = L("Please login to bookmark this template")
            showLoginAlert = true
            return
        }
        let want = !(live.isBookmarked ?? false)
        Task {
            do { try await TemplateAPI.setBookmark(template, bookmarked: want) }
            catch { actionError = error.localizedDescription }
        }
    }
    
    private func follow() {
        guard TemplateAPI.viewer != nil else {
            loginMessage = L("Log in to follow creators")
            showLoginAlert = true
            return
        }
        Task {
            do { try await follows.set(template.templateAuthor, true) }
            catch { actionError = error.localizedDescription }
        }
    }
    
    /// "Use template": a timeline template opens the export flow; an old one (no timeline) could only be rendered with FFmpeg, and iOS has none.
    private func useTemplate() {
        guard !template.templateTimelineLink.isEmpty else {
            showOldTemplate = true
            return
        }
        preview.pause()          // stop the preview video behind the new screen
        showTemplateExport = true
    }
    
    /// This page is the one on screen: report the view (the server counts once per viewer per 30 minutes)
    /// and let the parent load more when the list is nearly over.
    private func pageBecameActive() {
        activatePreview()
        onBecameActive()
        Task { await TemplateAPI.postView(template.templateId) }
    }
    
    var body: some View {
        ZStack {
            // 1. Media Layer (Thumbnail / Video Mock)
            Color.black
            
            // Video Layer Logic: Only load the video if this is the active page
            if isActive, preview.hasVideo {
                TemplatePlayerLayerView(player: preview.player)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                // Fallback / Placeholder Thumbnail (Visible when not active or loading)
                AsyncImage(url: URL(string: template.templateSnapshotLink)) { phase in
                    if let image = phase.image {
                        image
                            .resizable()
                            .aspectRatio(contentMode: .fit) // Fit within bounds
                    } else {
                        Color.gray
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
            
            // Paused Indicator (Only relevant if active)
            if isActive && preview.hasVideo && !preview.isPlaying {
                Image(systemName: "play.circle.fill")
                    .font(.system(size: 60))
                    .foregroundColor(.white.opacity(0.7))
            }
            
            // UI Overlay Layer
            HStack(alignment: .bottom) {
                
                // Left Zone (Bottom Info)
                VStack(alignment: .leading, spacing: 10) {
                    Spacer()
                    
                    // "Edit template": only when the author shared the project; it opens as it is, nothing to fill in first
                    if !template.projectLink.isEmpty {
                        Button {
                            preview.pause()
                            projectOpener.open(template)
                        } label: {
                            Label("Edit template", systemImage: "square.and.pencil")
                                .font(.system(size: 15, weight: .bold))
                                .foregroundColor(.white)
                                .shadow(radius: 1)
                                .frame(minHeight: 44)
                                .contentShape(Rectangle())
                        }
                    }
                    
                    // Username
                    Button(action: onOpenCreator) {
                        Text(verbatim: "@" + template.templateAuthor)
                            .font(.system(size: 16, weight: .bold))
                            .foregroundColor(.white)
                            .shadow(radius: 1)
                    }
                    
                    // Info Row (Clips & Duration)
                    HStack(spacing: 15) {
                        HStack(spacing: 4) {
                            Image(systemName: "film") // baseline_local_movies_24
                                .foregroundColor(.white)
                            Text("\(template.templateTotalClip)")
                                .fontWeight(.bold)
                                .foregroundColor(.white)
                        }
                        
                        HStack(spacing: 4) {
                            Image(systemName: "hourglass.bottomhalf.fill") // baseline_hourglass_bottom_24
                                .foregroundColor(.white)
                            // The list may say 0 (the server doesn't know it): then the video's own length.
                            Text(formatDuration(template.templateDuration > 0
                                                ? template.templateDuration : Int64(preview.duration * 1000)))
                                .fontWeight(.bold)
                                .foregroundColor(.white)
                        }
                    }
                    .font(.caption)
                }
                .padding(.bottom, 80 + Constants.TEMPLATE_STRIP_BLOCK_HEIGHT) // Space for the strip + "Use Template" button
                .padding(.leading, 10)
                
                Spacer()
                
                // Right Zone (Actions) - Width 75dp approx
                VStack(spacing: 20) {
                    Spacer()
                    
                    // Creator: the picture opens their page, the plus follows them (it goes once I do)
                    Button(action: onOpenCreator) {
                        CreatorAvatar(username: template.templateAuthor, size: 46)
                            .overlay(Circle().stroke(Color.white, lineWidth: 2))
                            .shadow(radius: 2)
                    }
                    .accessibilityLabel(Text(Lf("Open the page of %@", template.templateAuthor)))
                    .overlay(alignment: .bottom) {
                        if follows.canFollow(template.templateAuthor), follows.isFollowing(template.templateAuthor) == false {
                            Button(action: follow) {
                                Image(systemName: "plus")
                                    .font(.system(size: 12, weight: .bold))
                                    .foregroundColor(.white)
                                    .frame(width: 22, height: 22)
                                    .background(Color.mdPrimary, in: Circle())
                                    .padding(8)                      // a bigger place to tap than the disc
                                    .contentShape(Rectangle())
                            }
                            .offset(y: 19)
                            .accessibilityLabel(Text(Lf("Follow %@", template.templateAuthor)))
                        }
                    }
                    
                    // Heart
                    ActionItem(
                        icon: (live.isLiked ?? false) ? "heart.fill" : "heart",
                        label: "\(live.heartCount)",
                        color: (live.isLiked ?? false) ? .red : .white
                    ) {
                        toggleLike()
                    }
                    
                    // Comment
                    ActionItem(
                        icon: "bubble.right.fill", // baseline_comment_24
                        label: "\(live.commentCount)", // the server's count
                        color: .white
                    ) {
                        showComments = true
                    }
                    
                    // Bookmark
                    ActionItem(
                        icon: (live.isBookmarked ?? false) ? "bookmark.fill" : "bookmark",
                        label: "\(live.bookmarkCount)",
                        color: (live.isBookmarked ?? false) ? .yellow : .white
                    ) {
                        toggleBookmark()
                    }
                    
                    // Share: where to send it, and what else can be done with it (save, report, hide)
                    ActionItem(icon: "arrowshape.turn.up.right.fill", label: "\(live.shareCount)", color: .white, action: onShare)
                        .accessibilityLabel(Text("Share"))
                    .padding(.bottom, 80 + Constants.TEMPLATE_STRIP_BLOCK_HEIGHT)
                }
                .frame(width: 75)
            }
            .contentShape(Rectangle()) // Make empty areas tappable
            .onTapGesture {
                if preview.hasVideo { preview.toggle() }
            }
            
            // Bottom: the template's timeline (red playhead, clips by role) above the "Use Template" button
            VStack(spacing: 10) {
                Spacer()
                if isActive, let info = timelineInfo ?? legacyInfo, !info.clips.isEmpty {
                    TemplateTimelineStrip(info: info, currentTime: preview.currentTime,
                                          onScrub: { preview.scrub(to: $0) },
                                          onScrubEnd: { preview.endScrub() })
                        .padding(.horizontal, 10)
                } else if isActive, let error = timelineError {
                    Button { Task { await loadTimeline() } } label: {
                        Label("Couldn't load the timeline. Tap to retry.\n\(error)", systemImage: "arrow.clockwise")
                            .font(.system(size: 11, weight: .semibold))
                            .multilineTextAlignment(.leading)
                            .foregroundColor(.white)
                            .padding(10)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .background(Color.black.opacity(0.55))
                            .clipShape(RoundedRectangle(cornerRadius: 8))
                    }
                    .padding(.horizontal, 10)
                }
                Button(action: useTemplate) {
                    Text("Use template")
                        .font(.headline)
                        .foregroundColor(.white)
                        .frame(maxWidth: .infinity)
                        .padding()
                        .background(Color.mdPrimary)
                        .cornerRadius(8)
                }
                .padding(.horizontal, 10)
                .padding(.bottom, 20) // Safe area
            }
            
            TemplateProjectOpenerOverlay(opener: projectOpener)
        }
        
        .onAppear {
            if isActive && !covered { pageBecameActive() }
        }
        .onChange(of: isActive) { active in
            if active { pageBecameActive() } else { preview.deactivate() }
        }
        .onChange(of: covered) { hidden in
            guard isActive else { return }
            if hidden { preview.pause() } else { preview.play() }
        }
        .task(id: isActive) {
            // The template's timeline for the strip: from the server's timeline JSON when it has one,
            // otherwise one white stripe per clip slot.
            guard isActive, timelineInfo == nil else { return }
            await loadTimeline()
        }
        .onChange(of: preview.duration) { seconds in
            // The strip of an old template spreads its stripes over the video's length once that is known.
            if timelineInfo == nil, template.templateTimelineLink.isEmpty, template.templateDuration <= 0 {
                legacyInfo = TemplateTimelineInfo.legacy(template, duration: seconds)
            }
        }
        .alert("This template is old", isPresented: $showOldTemplate) {
            Button("OK", role: .cancel) { }
        } message: {
            Text("It was made with an older version of DoubleClips and can't be used here. Try another template.")
        }
        .fullScreenCover(isPresented: $showTemplateExport) {
            TemplateExportView(template: template)
        }
        .sheet(isPresented: $showComments) {
            TemplateCommentsView(template: live)
        }
        .alert("Login Required", isPresented: $showLoginAlert) {
            Button("Cancel", role: .cancel) { }
            Button("Login") {
                // Navigate to login? Or just dismiss for now.
                // In Android it just shows "Please login to like this template"
            }
        } message: {
            Text(L(loginMessage))
        }
        .alert("The project couldn't be opened", isPresented: Binding(get: { projectOpener.error != nil }, set: { if !$0 { projectOpener.error = nil } })) {
            Button("OK", role: .cancel) { }
        } message: {
            Text(projectOpener.error ?? "")
        }
        .alert("Couldn't update", isPresented: Binding(get: { actionError != nil }, set: { if !$0 { actionError = nil } })) {
            Button("OK", role: .cancel) { }
        } message: {
            Text(L(actionError ?? ""))
        }
    }
    
    /// The template's timeline for the strip. Only a template WITHOUT a timeline link gets the evenly spaced
    /// stand-in; a link that fails to load is reported (screen + console), not hidden behind the stand-in.
    private func loadTimeline() async {
        timelineError = nil
        guard !template.templateTimelineLink.isEmpty else {
            print("[Template] \(template.templateId): the list has no templateTimelineLink (old template, or the list endpoint doesn't send it yet)")
            legacyInfo = TemplateTimelineInfo.legacy(template, duration: preview.duration)
            return
        }
        do {
            timelineInfo = try await TemplateTimelineLoader.load(for: template)
        } catch {
            timelineError = error.localizedDescription
            print("[Template] \(template.templateId): timeline load failed (\(template.templateTimelineLink)): \(error.localizedDescription)")
        }
    }
    
    private func activatePreview() {
        if let url = URL(string: template.templateVideoLink) { preview.activate(url) }
    }
    
    // Helper to format duration ms -> mm:ss
    func formatDuration(_ ms: Int64) -> String {
        let seconds = ms / 1000
        let m = (seconds % 3600) / 60
        let s = seconds % 60
        return String(format: "%02d:%02d", m, s)
    }
}

// Helper for Action Buttons (Heart, Comment etc)
struct ActionItem: View {
    var icon: String
    var label: String
    var color: Color
    var action: () -> Void
    
    var body: some View {
        Button(action: action) {
            VStack(spacing: 4) {
                Image(systemName: icon)
                    .resizable()
                    .aspectRatio(contentMode: .fit)
                    .frame(width: 30, height: 30)
                    .foregroundColor(color)
                    .shadow(radius: 2)
                
                Text(LocalizedStringKey(label))
                    .font(.caption)
                    .fontWeight(.bold)
                    .foregroundColor(.white)
                    .shadow(radius: 1)
            }
        }
    }
}
