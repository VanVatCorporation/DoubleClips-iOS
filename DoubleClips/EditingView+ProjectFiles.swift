import SwiftUI
import UIKit
import AVFoundation
import UniformTypeIdentifiers
import Combine

// MARK: - Project files panel
//
// Android: toolbar "Files" opens a 3-column grid of <project>/Clips. Tap = add to the selected
// track (error if none is selected). Long-press = Rename / Delete / Swap (swap is a TODO there).
// A hex field creates a solid-colour image.
//
// iOS keeps all of that and goes further:
//   - Tap adds at the playhead on the selected track; with no track selected it uses the first
//     track that is free there, or makes a new one, instead of an error. Audio files become
//     AUDIO clips. The add is undoable.
//   - Each card shows its kind, duration, size and how many clips use it ("x2"); "Unused" is a
//     filter, and "Delete unused files" frees the space they take.
//   - Filter by kind, sort by newest / name / size.
//   - "Replace file" does what Android's Swap TODO describes: every clip that uses the file
//     switches to the new one (same kind only), keeping its place, trims clamped to the new length.
//   - "Import to project" copies files into the project without putting them on the timeline.
//   - Solid colour uses the system colour picker (and supports transparency).
//   - Rename keeps the extension and rejects names that are taken.
//
// Rename, replace and delete change files on disk, which earlier undo steps can't bring back, so
// those clear the undo history.

// MARK: - Model

final class ProjectFilesModel: ObservableObject {
    @Published private(set) var items: [ProjectFileItem] = []
    /// Every folder below Clips (empty ones too), as paths relative to Clips.
    @Published private(set) var folders: [String] = []
    @Published private(set) var isLoading = false
    
    let projectPath: String
    private var durations: [String: Double] = [:]      // "name|bytes" -> seconds, survives reloads
    private var loadTask: Task<Void, Never>?
    
    init(projectPath: String) {
        self.projectPath = projectPath
    }
    
    private static func key(_ item: ProjectFileItem) -> String { "\(item.name)|\(item.bytes)" }
    
    /// Call from the main thread.
    func reload() {
        loadTask?.cancel()
        isLoading = true
        let path = projectPath
        loadTask = Task { @MainActor [weak self] in
            let scanned = await Task.detached(priority: .userInitiated) {
                ProjectLibrary.scan(projectPath: path)
            }.value
            let folderList = await Task.detached(priority: .userInitiated) {
                ProjectLibrary.folders(projectPath: path)
            }.value
            guard let self, !Task.isCancelled else { return }
            self.folders = folderList
            self.items = scanned.map { scannedItem -> ProjectFileItem in
                var item = scannedItem
                item.duration = self.durations[ProjectFilesModel.key(scannedItem)]
                return item
            }
            self.isLoading = false
            await self.loadDurations()
        }
    }
    
    /// Opens each video / audio file once, in the background, for the duration badge.
    @MainActor private func loadDurations() async {
        for item in items where (item.kind == .video || item.kind == .audio) && item.duration == nil && !item.isLost {
            if Task.isCancelled { return }
            let asset = AVURLAsset(url: ProjectLibrary.playableURL(projectPath, item.name))
            guard let time = try? await asset.load(.duration), time.seconds.isFinite, time.seconds > 0 else { continue }
            durations[ProjectFilesModel.key(item)] = time.seconds
            if item.isLink { MediaLinks.of(projectPath).setDuration(item.name, time.seconds) }
            if let index = items.firstIndex(where: { $0.id == item.id }) {
                items[index].duration = time.seconds
            }
        }
    }
}

// MARK: - Panel

extension EditingView {
    
    enum FileFilter: String, CaseIterable, Identifiable {
        case all = "All", video = "Video", image = "Image", audio = "Audio", unused = "Unused"
        var id: String { rawValue }
    }
    
    enum FileSort: String, CaseIterable, Identifiable {
        case newest = "Newest", name = "Name", size = "Size"
        var id: String { rawValue }
    }
    
    struct ProjectFilesPanel: View {
        let projectPath: String
        @ObservedObject var timeline: EditingView.Timeline
        let commandManager: CommandManager
        let playhead: Float
        let selectedTrackID: UUID?
        /// A clip was added: the editor selects its track and moves the playhead to its end.
        let onAdded: (EditingView.Track, EditingView.Clip) -> Void
        /// The timeline changed: the editor rebuilds the preview (which also schedules a save).
        let onChanged: () -> Void
        /// Clips were removed or replaced: the editor clears a selection that may point at them.
        let onDeselect: () -> Void
        let onClose: () -> Void
        /// A file is being dragged out of the panel (nil = the drag ended): the editor draws a chip under the finger.
        var onFileDrag: (ProjectFileItem?, CGPoint) -> Void = { _, _ in }
        /// Where a file dropped at this window point lands: the track row (the track count = a new track) and the time. Nil = not on the tracks.
        var dropTarget: (CGPoint) -> (row: Int, time: Float)? = { _ in nil }
        
        @StateObject private var model: ProjectFilesModel
        @State private var filter: FileFilter = .all
        @State private var sort: FileSort = .newest
        /// The folder being looked at, relative to Clips ("" = Clips itself). A clip stores its file as "Folder/Sub/file.mp4".
        @State private var currentFolder = ""
        /// The search field in the header is open; while it holds something, every folder is looked through.
        @State private var searching = false
        @State private var query = ""
        @FocusState private var searchFocused: Bool
        @State private var showNewFolder = false
        @State private var newFolderText = ""
        @State private var moveTarget: ProjectFileItem?
        @State private var shareItem: ProjectFileItem?          // "Share / Save to Files…" (the system share sheet: AirDrop, Files, other apps)
        
        @State private var isAdding = false
        @State private var busyText: String?
        @State private var toast: String?
        @State private var message: String?
        
        private enum PickerMode { case library, folder, replace(ProjectFileItem) }
        @State private var showPicker = false
        @State private var showPhotoPicker = false
        @State private var pickerMode: PickerMode = .library
        
        @State private var showSolidSheet = false
        /// The community Assets list opened over the editor: what is got goes straight into this project's files.
        @State private var showAssets = false
        
        @State private var showRename = false
        @State private var renameTarget: ProjectFileItem?
        @State private var renameText = ""
        
        private enum PendingDelete { case one(ProjectFileItem), unused([ProjectFileItem]), folder(String) }
        @State private var pendingDelete: PendingDelete?
        
        init(projectPath: String, timeline: EditingView.Timeline, commandManager: CommandManager,
             playhead: Float, selectedTrackID: UUID?,
             onAdded: @escaping (EditingView.Track, EditingView.Clip) -> Void,
             onChanged: @escaping () -> Void, onDeselect: @escaping () -> Void,
             onClose: @escaping () -> Void,
             onFileDrag: @escaping (ProjectFileItem?, CGPoint) -> Void = { _, _ in },
             dropTarget: @escaping (CGPoint) -> (row: Int, time: Float)? = { _ in nil }) {
            self.projectPath = projectPath
            self.timeline = timeline
            self.commandManager = commandManager
            self.playhead = playhead
            self.selectedTrackID = selectedTrackID
            self.onAdded = onAdded
            self.onChanged = onChanged
            self.onDeselect = onDeselect
            self.onClose = onClose
            self.onFileDrag = onFileDrag
            self.dropTarget = dropTarget
            _model = StateObject(wrappedValue: ProjectFilesModel(projectPath: projectPath))
        }
        
        // MARK: Derived
        
        private func usesFile(_ clip: EditingView.Clip, _ name: String) -> Bool {
            clip.clipName == name && (clip.type == .video || clip.type == .image || clip.type == .audio)
        }
        
        private var usage: [String: Int] {
            var counts: [String: Int] = [:]
            for track in timeline.tracks {
                for clip in track.clips where clip.type == .video || clip.type == .image || clip.type == .audio {
                    counts[clip.clipName, default: 0] += 1
                }
            }
            return counts
        }
        
        /// Direct sub-folders of the folder being looked at.
        private var subfolders: [String] {
            isSearch ? model.folders.filter { StyleSearch.matches(query, ($0 as NSString).lastPathComponent) }
                : model.folders.filter { ProjectLibrary.parentFolder(of: $0) == currentFolder }
        }
        
        private var isSearch: Bool { !query.trimmingCharacters(in: .whitespaces).isEmpty }

        private func fileCount(in folder: String) -> Int {
            model.items.filter { $0.name.hasPrefix(folder + "/") }.count
        }
        
        private func visibleItems(_ counts: [String: Int]) -> [ProjectFileItem] {
            // "Unused" is a clean-up view: it lists those files from every folder. The other filters stay in the folder.
            var list = model.items.filter { isSearch ? StyleSearch.matches(query, $0.name) : filter == .unused || $0.folder == currentFolder }.filter { item in
                switch filter {
                case .all: return true
                case .video: return item.kind == .video
                case .image: return item.kind == .image
                case .audio: return item.kind == .audio
                case .unused: return (counts[item.name] ?? 0) == 0
                }
            }
            switch sort {
            case .newest: list.sort { $0.modified > $1.modified }
            case .name: list.sort { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
            case .size: list.sort { $0.bytes > $1.bytes }
            }
            return list
        }
        
        // MARK: Body
        
        var body: some View {
            let counts = usage
            let visible = visibleItems(counts)
            let unused = model.items.filter { (counts[$0.name] ?? 0) == 0 }
            
            VStack(spacing: 0) {
                header(counts: counts, unused: unused)
                filterBar
                if filter != .unused && !isSearch && (!currentFolder.isEmpty || !model.folders.isEmpty) { breadcrumb }
                content(visible: visible, counts: counts)
            }
            .frame(maxHeight: .infinity)          // the editor decides the height (the panel sits above the timeline)
            .background(Color(hex: "#111111"))
            .overlay(alignment: .bottom) { toastView }
            .overlay { busyView }
            .transition(.move(edge: .bottom))
            .onAppear { model.reload() }
            .modifier(PickerPresentations(panel: self))
            .modifier(DialogPresentations(panel: self, counts: counts))
        }

        // The presentations, in two modifiers of their own: one long modifier chain in `body` was more than the Swift type checker
        // could solve in reasonable time.
        private struct PickerPresentations: ViewModifier {
            let panel: ProjectFilesPanel
            func body(content: Content) -> some View { panel.pickerPresentations(content) }
        }
        
        private struct DialogPresentations: ViewModifier {
            let panel: ProjectFilesPanel
            let counts: [String: Int]
            func body(content: Content) -> some View { panel.dialogPresentations(content, counts: counts) }
        }
        
        fileprivate func pickerPresentations<V: View>(_ view: V) -> some View {
            view
            // Each presentation sits on its own host view: SwiftUI only reliably presents one
            // sheet / alert / dialog per view.
            .background(Color.clear.fileImporter(
                isPresented: $showPicker,
                allowedContentTypes: isFolderPicker ? [.folder] : MediaCompat.importTypes,       // one importer for all: SwiftUI shows only one
                allowsMultipleSelection: isLibraryPicker || isFolderPicker
            ) { result in handlePicked(result) })
            .background(Color.clear.sheet(isPresented: $showPhotoPicker) {
                PhotoLibraryPicker { result in
                    showPhotoPicker = false
                    switch result {
                    case .failure(let error): message = error.localizedDescription
                    case .success(let urls): if !urls.isEmpty { importToLibrary(urls) }
                    }
                }
                .ignoresSafeArea()
            })
            .background(Color.clear.sheet(isPresented: $showAssets, onDismiss: { model.reload() }) {
                if let project = AssetLibrary.projects().first(where: { $0.projectPath == projectPath }) {
                    AssetsView(target: project, onClose: { showAssets = false })
                } else {
                    ContentUnavailableView("No projects yet", systemImage: "film.stack")
                }
            })
            .background(Color.clear.sheet(isPresented: $showSolidSheet) {
                SolidColorSheet { color in createSolid(color) }
            })
            .background(Color.clear.alert("New folder", isPresented: $showNewFolder) {
                TextField("Folder name", text: $newFolderText)
                Button("Cancel", role: .cancel) { }
                Button("Create") { createFolder(newFolderText) }
            })
            .background(Color.clear.sheet(item: $shareItem) { item in
                ActivityView(items: [item.url])
            })
            .background(Color.clear.sheet(item: $moveTarget) { item in
                MoveToFolderSheet(item: item, folders: model.folders) { folder in moveFile(item, to: folder) }
            })
        }
        
        private var messageShown: Binding<Bool> {
            Binding(get: { message != nil }, set: { if !$0 { message = nil } })
        }
        
        private var deleteShown: Binding<Bool> {
            Binding(get: { pendingDelete != nil }, set: { if !$0 { pendingDelete = nil } })
        }
        
        fileprivate func dialogPresentations<V: View>(_ view: V, counts: [String: Int]) -> some View {
            view
            .background(Color.clear.alert("Rename file", isPresented: $showRename) {
                TextField("Name", text: $renameText)
                Button("Cancel", role: .cancel) { }
                Button("Rename") { if let target = renameTarget { performRename(target, typed: renameText) } }
            } message: {
                Text("The extension stays the same.")
            })
            .background(Color.clear.alert("Project Files", isPresented: messageShown) {
                Button("OK", role: .cancel) { }
            } message: {
                Text(L(message ?? ""))
            })
            .background(Color.clear.confirmationDialog(
                deleteTitle, isPresented: deleteShown,
                titleVisibility: .visible
            ) {
                Button("Delete", role: .destructive) { confirmDelete() }
                Button("Cancel", role: .cancel) { }
            } message: {
                Text(deleteMessage(counts))
            })
        }
        
        private var isFolderPicker: Bool { if case .folder = pickerMode { return true } else { return false } }
        private var isLibraryPicker: Bool {
            if case .library = pickerMode { return true }
            return false
        }
        
        // MARK: Header / filters
        
        private func header(counts: [String: Int], unused: [ProjectFileItem]) -> some View {
            let total = model.items.reduce(Int64(0)) { $0 + $1.bytes }
            var summary = Lf(model.items.count == 1 ? "%lld file · %@" : "%lld files · %@", model.items.count, ByteCountFormatter.string(fromByteCount: total, countStyle: .binary))
            if !unused.isEmpty { summary += Lf(" · %lld unused", unused.count) }
            
            return HStack(spacing: 16) {
                if searching {
                    TextField(L("Search files"), text: $query)
                        .font(.system(size: 14)).foregroundColor(.white)
                        .submitLabel(.done)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .focused($searchFocused)
                        .onAppear { searchFocused = true }
                } else {
                    VStack(alignment: .leading, spacing: 1) {
                        Text("Project Files")
                            .font(.system(size: 14, weight: .bold))
                            .foregroundColor(.white)
                        Text(summary)
                            .font(.system(size: 10))
                            .foregroundColor(.white.opacity(0.55))
                    }
                    .lineLimit(1)
                }
                Spacer(minLength: 0)
                
                Button {
                    searching.toggle()
                    if !searching { query = "" }
                } label: { headerIcon(searching ? "xmark.circle.fill" : "magnifyingglass") }
                    .accessibilityLabel(Text("Search files"))
                
                Button { showAssets = true } label: { headerIcon("paintpalette") }
                    .accessibilityLabel(Text("Assets"))
                
                Menu {
                    Button { showPhotoPicker = true } label: {
                        Label("Import photos & videos…", systemImage: "photo.on.rectangle")
                    }
                    Button { pick(.library) } label: {
                        Label("Import files…", systemImage: "folder")
                    }
                    Button { pick(.folder) } label: {
                        Label("Import folder…", systemImage: "folder.badge.gearshape")
                    }
                    Button { showSolidSheet = true } label: {
                        Label("Solid colour image…", systemImage: "square.fill")
                    }
                    Button { newFolderText = ""; showNewFolder = true } label: {
                        Label("New folder…", systemImage: "folder.badge.plus")
                    }
                } label: { headerIcon("plus") }
                
                Menu {
                    Picker("Sort by", selection: $sort) {
                        ForEach(FileSort.allCases) { option in Text(L(option.rawValue)).tag(option) }
                    }
                } label: { headerIcon("arrow.up.arrow.down") }
                
                Menu {
                    Button { model.reload() } label: { Label("Refresh", systemImage: "arrow.clockwise") }
                    Button(role: .destructive) { pendingDelete = .unused(unused) } label: {
                        Label("Delete unused files…", systemImage: "trash")
                    }
                    .disabled(unused.isEmpty)
                } label: { headerIcon("ellipsis.circle") }
                
                Button(action: onClose) {
                    Image(systemName: "checkmark")
                        .foregroundColor(Color.mdPrimary)
                        .font(.system(size: 18, weight: .bold))
                }
            }
            .padding(.horizontal, 14)
            .frame(height: 46)
            .background(Color(hex: "#1A1A1A"))
        }
        
        private func headerIcon(_ symbol: String) -> some View {
            Image(systemName: symbol)
                .font(.system(size: 17))
                .foregroundColor(.white)
                .frame(width: 26, height: 26)
        }
        
        private var filterBar: some View {
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 8) {
                    ForEach(FileFilter.allCases) { option in
                        Button { filter = option } label: {
                            Text(L(option.rawValue))
                                .font(.system(size: 12, weight: .semibold))
                                .foregroundColor(filter == option ? .white : .white.opacity(0.7))
                                .padding(.horizontal, 12)
                                .padding(.vertical, 5)
                                .background(Capsule().fill(filter == option ? Color.mdPrimary : Color.white.opacity(0.1)))
                        }
                    }
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 8)
            }
        }
        
        // MARK: Folders
        
        /// "Clips / Folder / Sub": tap a part to go there; the arrow goes one level up.
        private var breadcrumb: some View {
            let parts = currentFolder.isEmpty ? [] : currentFolder.split(separator: "/").map(String.init)
            return ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 6) {
                    if !currentFolder.isEmpty {
                        Button { currentFolder = ProjectLibrary.parentFolder(of: currentFolder) } label: {
                            Image(systemName: "chevron.left").font(.system(size: 12, weight: .bold)).foregroundColor(.white)
                        }
                    }
                    Button { currentFolder = "" } label: {
                        Text("Clips").font(.system(size: 12, weight: currentFolder.isEmpty ? .bold : .regular))
                            .foregroundColor(currentFolder.isEmpty ? .white : Color.mdPrimary)
                    }
                    ForEach(Array(parts.enumerated()), id: \.offset) { index, part in
                        Image(systemName: "chevron.right").font(.system(size: 9)).foregroundColor(.white.opacity(0.4))
                        Button { currentFolder = parts[...index].joined(separator: "/") } label: {
                            Text(verbatim: part).font(.system(size: 12, weight: index == parts.count - 1 ? .bold : .regular))
                                .foregroundColor(index == parts.count - 1 ? .white : Color.mdPrimary)
                        }
                    }
                }
                .padding(.horizontal, 14)
                .padding(.bottom, 6)
            }
        }
        
        private func folderCard(_ folder: String) -> some View {
            let name = (folder as NSString).lastPathComponent
            return VStack(alignment: .leading, spacing: 3) {
                Color(hex: "#222222")
                    .aspectRatio(16.0 / 9.0, contentMode: .fit)
                    .overlay(Image(systemName: "folder.fill").font(.system(size: 26)).foregroundColor(Color.mdPrimary.opacity(0.9)))
                    .clipShape(RoundedRectangle(cornerRadius: 6))
                Text(verbatim: name).font(.system(size: 10)).foregroundColor(.white).lineLimit(1).truncationMode(.middle)
                Text(Lf(fileCount(in: folder) == 1 ? "%lld file" : "%lld files", fileCount(in: folder)))
                    .font(.system(size: 9)).foregroundColor(.white.opacity(0.5))
            }
            .contentShape(Rectangle())
            .onTapGesture { currentFolder = folder }
            .contextMenu {
                Button { currentFolder = folder } label: { Label("Open", systemImage: "folder") }
                Button(role: .destructive) { pendingDelete = .folder(folder) } label: { Label("Delete folder", systemImage: "trash") }
            }
        }
        
        // MARK: Grid
        
        @ViewBuilder
        private func content(visible: [ProjectFileItem], counts: [String: Int]) -> some View {
            let folders = filter == .all ? subfolders : []
            if model.items.isEmpty && model.folders.isEmpty {
                emptyState(model.isLoading ? "Loading…" : "No media in this project yet.\nTap + to import files.")
            } else if visible.isEmpty && folders.isEmpty {
                emptyState(isSearch ? "Nothing found" : filter == .all && !currentFolder.isEmpty ? "This folder is empty.\nTap + to import files here." : "Nothing matches this filter.")
            } else {
                ScrollView {
                    LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 8, alignment: .top),
                                             count: Constants.PROJECT_FILES_GRID_COLUMNS),
                              spacing: 10) {
                        ForEach(folders, id: \.self) { folder in folderCard(folder) }
                        ForEach(visible) { item in
                            card(item, used: counts[item.name] ?? 0)
                        }
                    }
                    .padding(.horizontal, 12)
                    .padding(.bottom, 12)
                }
            }
        }
        
        private func emptyState(_ text: String) -> some View {
            Text(LocalizedStringKey(text))
                .font(.system(size: 13))
                .foregroundColor(.white.opacity(0.55))
                .multilineTextAlignment(.center)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        
        private func sizeLine(_ item: ProjectFileItem) -> String {
            item.isLost ? L("Media not found") : ByteCountFormatter.string(fromByteCount: item.bytes, countStyle: .binary)
        }
        
        private func sizeColor(_ item: ProjectFileItem) -> Color {
            item.isLost ? Color.red.opacity(0.85) : Color.white.opacity(0.5)
        }
        
        private func card(_ item: ProjectFileItem, used: Int) -> some View {
            VStack(alignment: .leading, spacing: 3) {
                ProjectFileThumbnail(item: item)
                    .clipShape(RoundedRectangle(cornerRadius: 6))
                    .overlay(alignment: .topLeading) {
                        Image(systemName: item.kind.symbol)
                            .font(.system(size: 9, weight: .bold))
                            .foregroundColor(.white)
                            .padding(4)
                            .background(Circle().fill(Color.black.opacity(0.6)))
                            .padding(3)
                    }
                    .overlay(alignment: .topTrailing) {
                        if used > 0 {
                            Text("×\(used)")
                                .font(.system(size: 9, weight: .bold))
                                .foregroundColor(.white)
                                .padding(.horizontal, 5)
                                .padding(.vertical, 2)
                                .background(Capsule().fill(Color.mdPrimary))
                                .padding(3)
                        }
                    }
                    .overlay(alignment: .bottomTrailing) {
                        if let seconds = item.duration {
                            Text(durationText(seconds))
                                .font(.system(size: 9, weight: .semibold, design: .monospaced))
                                .foregroundColor(.white)
                                .padding(.horizontal, 4)
                                .padding(.vertical, 1)
                                .background(RoundedRectangle(cornerRadius: 3).fill(Color.black.opacity(0.65)))
                                .padding(3)
                        }
                    }
                Text(verbatim: item.displayName)
                    .font(.system(size: 10))
                    .foregroundColor(.white)
                    .lineLimit(1)
                    .truncationMode(.middle)
                // Media that is only a pointer, whose file is gone or changed: says so (Link media brings it back).
                Text(verbatim: sizeLine(item))
                    .font(.system(size: 9))
                    .foregroundColor(sizeColor(item))
            }
            .contentShape(Rectangle())
            .onTapGesture { addToTimeline(item) }
            // Hold, then drag onto a track: the file goes where it is dropped (a drop below the last track makes a new track).
            .gesture(
                LongPressGesture(minimumDuration: 0.3)
                    .sequenced(before: DragGesture(minimumDistance: 0, coordinateSpace: .global))
                    .onChanged { value in
                        if case .second(true, let drag?) = value { onFileDrag(item, drag.location) }
                    }
                    .onEnded { value in
                        onFileDrag(nil, .zero)
                        guard case .second(true, let drag?) = value else { return }
                        if let target = dropTarget(drag.location) {
                            addToTimeline(item, row: target.row, at: target.time)
                        } else {
                            showToast(L("Drop it on a track."))
                        }
                    }
            )
            .contextMenu {
                Button { addToTimeline(item) } label: {
                    Label("Add to timeline", systemImage: "plus.rectangle.on.rectangle")
                }
                Button { beginRename(item) } label: { Label("Rename", systemImage: "pencil") }
                Button { moveTarget = item } label: { Label("Move to folder…", systemImage: "folder") }
                Button { pick(.replace(item)) } label: {
                    Label("Replace file…", systemImage: "arrow.triangle.2.circlepath")
                }
                Button { duplicate(item) } label: { Label("Duplicate", systemImage: "plus.square.on.square") }
                    .disabled(item.isLost)
                Button { shareItem = item } label: { Label("Share / Save to Files…", systemImage: "square.and.arrow.up") }
                    .disabled(item.isLost)
                Button { showInfo(item) } label: { Label("Details", systemImage: "info.circle") }
                Button { UIPasteboard.general.string = item.url.path; showToast(L("Path copied")) } label: {
                    Label("Copy path", systemImage: "doc.on.doc")
                }
                Button(role: .destructive) { pendingDelete = .one(item) } label: {
                    Label("Delete", systemImage: "trash")
                }
            }
        }
        
        private func duplicate(_ item: ProjectFileItem) {
            do {
                let newName = try ProjectLibrary.duplicate(name: item.name, projectPath: projectPath)
                model.reload()
                showToast(Lf("Copied as %@", "\(newName)"))
            } catch {
                message = error.localizedDescription
            }
        }
        
        /// Where the file really is (for a pointer, the original), how big, and whether the project only points at it.
        private func showInfo(_ item: ProjectFileItem) {
            var lines = [item.name,
                         L(item.isLink ? "Kept where it is (a pointer to the original file)" : "A file in this project's Clips folder"),
                         ByteCountFormatter.string(fromByteCount: item.bytes, countStyle: .binary)]
            lines.append(item.url.path)
            if item.isLost { lines.append(L("Media not found")) }
            message = lines.joined(separator: "\n")
        }
        
        private func durationText(_ seconds: Double) -> String {
            let total = Int(seconds.rounded())
            return String(format: "%d:%02d", total / 60, total % 60)
        }
        
        // MARK: Overlays
        
        @ViewBuilder private var toastView: some View {
            if let text = toast {
                Text(L(text))
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundColor(.white)
                    .padding(.horizontal, 14)
                    .padding(.vertical, 8)
                    .background(Capsule().fill(Color.black.opacity(0.85)))
                    .padding(.bottom, 12)
                    .transition(.opacity)
                    .allowsHitTesting(false)
            }
        }
        
        @ViewBuilder private var busyView: some View {
            if let text = busyText {
                ZStack {
                    Color.black.opacity(0.55)
                    VStack(spacing: 10) {
                        ProgressView().tint(.white)
                        Text(L(text)).font(.system(size: 12)).foregroundColor(.white)
                    }
                }
            }
        }
        
        private func showToast(_ text: String) {
            withAnimation { toast = text }
            Task { @MainActor in
                try? await Task.sleep(nanoseconds: 1_800_000_000)
                if toast == text { withAnimation { toast = nil } }
            }
        }
        
        // MARK: Add to timeline
        
        private func isFree(_ track: EditingView.Track, from start: Float, length: Float) -> Bool {
            !track.clips.contains { $0.startTime < start + length && $0.startTime + $0.duration > start }
        }
        
        private func addToTimeline(_ item: ProjectFileItem, row: Int? = nil, at time: Float? = nil) {
            guard !isAdding, busyText == nil else { return }
            isAdding = true
            UIImpactFeedbackGenerator(style: .light).impactOccurred()
            Task { @MainActor in
                let info = await MediaProbe.probe(item.url)
                place(item, info: info, row: row, at: time)
                isAdding = false
            }
        }
        
        private func place(_ item: ProjectFileItem, info: MediaInfo, row: Int? = nil, at dropTime: Float? = nil) {
            guard info.kind != .other else {
                message = Lf("\"%@\" can't be read as media.", item.name)
                return
            }
            let type: EditingView.ClipType = info.kind == .audio ? .audio : (info.kind == .image ? .image : .video)
            let length = max(0.5, info.duration)
            var start = max(0, dropTime ?? playhead)
            
            var createdTrack = false
            let track: EditingView.Track
            if let row {
                // dropped on a track: that track, else (below the last one) a new track
                if timeline.tracks.indices.contains(row) {
                    track = timeline.tracks[row]
                    // not on top of a clip that is already there: it goes after the ones it would overlap
                    while let blocking = track.clips.filter({ $0.startTime < start + length && $0.startTime + $0.duration > start })
                        .max(by: { $0.startTime + $0.duration < $1.startTime + $1.duration }) {
                        start = blocking.startTime + blocking.duration
                    }
                } else {
                    track = EditingView.Track(timelineIndex: timeline.tracks.count)
                    createdTrack = true
                }
            } else if let id = selectedTrackID, let selected = timeline.tracks.first(where: { $0.id == id }) {
                track = selected
            } else if let free = timeline.tracks.first(where: { isFree($0, from: start, length: length) }) {
                track = free
            } else {
                track = EditingView.Track(timelineIndex: timeline.tracks.count)
                createdTrack = true
            }
            
            let clip = EditingView.Clip(
                clipName: item.name, startTime: start, duration: length,
                trackIndex: track.timelineIndex, type: type,
                isClipHasAudio: info.hasAudio || type == .audio,
                width: info.width, height: info.height)
            
            let timeline = self.timeline
            let changed = self.onChanged
            let isNewTrack = createdTrack
            
            onAdded(track, clip)
            commandManager.execute(GenericCommand(
                description: "Add \(item.name)",
                undo: {
                    track.removeClip(clip)
                    if isNewTrack { timeline.tracks.removeAll { $0.id == track.id } }
                    timeline.recalculateDuration()
                    changed()
                },
                redo: {
                    if isNewTrack, !timeline.tracks.contains(where: { $0.id == track.id }) {
                        timeline.tracks.append(track)
                    }
                    track.addClip(clip)
                    timeline.recalculateDuration()
                    changed()
                }))
            showToast(Lf("Added to Track %lld", track.timelineIndex + 1))
        }
        
        // MARK: Rename
        
        private func beginRename(_ item: ProjectFileItem) {
            renameTarget = item
            renameText = (item.displayName as NSString).deletingPathExtension
            showRename = true
        }
        
        private func performRename(_ item: ProjectFileItem, typed: String) {
            switch ProjectLibrary.validatedName(typed, extension: item.url.pathExtension) {
            case .failure(let error):
                message = error.localizedDescription
            case .success(let leaf):
                let newName = ProjectLibrary.join(item.folder, leaf)
                guard newName != item.name else { return }
                do {
                    try ProjectLibrary.rename(from: item.name, to: newName, projectPath: projectPath)
                } catch {
                    message = error.localizedDescription
                    return
                }
                for track in timeline.tracks {
                    for clip in track.clips where usesFile(clip, item.name) {
                        clip.clipName = newName
                        if clip.reversedCopy == item.name + ".reversed.mp4" { clip.reversedCopy = newName + ".reversed.mp4" }
                    }
                }
                commandManager.clearHistory()
                model.reload()
                onChanged()
                showToast(Lf("Renamed to %@", leaf))
            }
        }
        
        // MARK: Delete
        
        private var deleteTitle: String {
            switch pendingDelete {
            case .one(let item): return Lf("Delete %@?", item.displayName)
            case .folder(let folder): return Lf("Delete the folder %@?", (folder as NSString).lastPathComponent)
            case .unused(let items): return Lf(items.count == 1 ? "Delete %lld unused file?" : "Delete %lld unused files?", items.count)
            case nil: return L("Delete?")
            }
        }
        
        private func deleteMessage(_ counts: [String: Int]) -> String {
            switch pendingDelete {
            case .one(let item):
                let used = counts[item.name] ?? 0
                return used > 0
                    ? Lf(used == 1 ? "It is used by %lld clip on the timeline, which will be removed too. This can't be undone." : "It is used by %lld clips on the timeline, which will be removed too. This can't be undone.", used)
                    : L("This can't be undone.")
            case .folder(let folder):
                let inside = model.items.filter { $0.name.hasPrefix(folder + "/") }
                let used = inside.reduce(0) { $0 + (counts[$1.name] ?? 0) }
                var text = Lf(inside.count == 1 ? "It holds %lld file." : "It holds %lld files.", inside.count)
                if used > 0 { text += " " + Lf(used == 1 ? "%lld clip on the timeline uses them and will be removed too." : "%lld clips on the timeline use them and will be removed too.", used) }
                return text + " " + L("This can't be undone.")
            case .unused(let items):
                let bytes = items.reduce(Int64(0)) { $0 + $1.bytes }
                return Lf("Frees %@. No clip uses them. This can't be undone.", ByteCountFormatter.string(fromByteCount: bytes, countStyle: .binary))
            case nil:
                return ""
            }
        }
        
        private func confirmDelete() {
            guard let pending = pendingDelete else { return }
            pendingDelete = nil
            let path = projectPath
            
            var names: [String] = []
            var doomedFolder: String?
            switch pending {
            case .one(let item): names = [item.name]
            case .unused(let items): names = items.map { $0.name }
            case .folder(let folder):
                doomedFolder = folder
                names = model.items.filter { $0.name.hasPrefix(folder + "/") }.map { $0.name }
            }
            
            var removedClips = 0
            for track in timeline.tracks {
                let doomed = track.clips.filter { clip in names.contains { usesFile(clip, $0) } }
                for clip in doomed { track.removeClip(clip) }
                removedClips += doomed.count
            }
            for name in names { ProjectLibrary.delete(name: name, projectPath: path) }
            if let doomedFolder {
                ProjectLibrary.deleteFolder(doomedFolder, projectPath: path)
                if currentFolder == doomedFolder || currentFolder.hasPrefix(doomedFolder + "/") { currentFolder = ProjectLibrary.parentFolder(of: doomedFolder) }
            }
            
            timeline.recalculateDuration()
            commandManager.clearHistory()
            if removedClips > 0 { onDeselect() }
            model.reload()
            onChanged()
            if let doomedFolder { showToast(Lf("Deleted %@", (doomedFolder as NSString).lastPathComponent)); return }
            showToast(names.count == 1 ? Lf("Deleted %@", (names[0] as NSString).lastPathComponent) : Lf("Deleted %lld files", names.count))
        }
        
        // MARK: Import / replace
        
        private func pick(_ mode: PickerMode) {
            pickerMode = mode
            showPicker = true
        }
        
        private func handlePicked(_ result: Result<[URL], Error>) {
            switch result {
            case .failure(let error):
                message = error.localizedDescription
            case .success(let urls):
                guard !urls.isEmpty else { return }
                switch pickerMode {
                case .library: importToLibrary(urls)
                case .folder: importFolders(urls)
                case .replace(let old): if let url = urls.first { replaceFile(old, with: url) }
                }
            }
        }
        
        private func importToLibrary(_ urls: [URL]) {
            let folder = currentFolder
            busyText = L("Importing…")
            Task { @MainActor in
                await importFiles(urls.map { ($0, folder) })
            }
        }
        
        /// Whole folders: their media and that of every folder inside, in folders of the same names.
        private func importFolders(_ folders: [URL]) {
            let into = currentFolder
            busyText = L("Importing…")
            Task { @MainActor in
                let scoped = folders.filter { $0.startAccessingSecurityScopedResource() }
                defer { scoped.forEach { $0.stopAccessingSecurityScopedResource() } }
                let files = await Task.detached(priority: .userInitiated) {
                    folders.flatMap { ProjectLibrary.mediaFiles(in: $0, into: into) }
                }.value
                if files.isEmpty {
                    busyText = nil
                    message = L("There is no video, image or audio in that folder.")
                    return
                }
                await importFiles(files)
            }
        }
        
        /// One file that can't be read doesn't stop the others.
        @MainActor private func importFiles(_ files: [(url: URL, folder: String)]) async {
            let path = projectPath
            var imported = 0
            var failure: String?
            for (i, file) in files.enumerated() {
                if files.count > 1 { busyText = L("Importing…") + " \(i + 1) / \(files.count)" }
                let scoped = file.url.startAccessingSecurityScopedResource()
                defer { if scoped { file.url.stopAccessingSecurityScopedResource() } }
                do {
                    let name = try await Task.detached(priority: .userInitiated) {
                        try ProjectLibrary.importFile(file.url, projectPath: path, folder: file.folder)
                    }.value
                    if MediaCompat.needsConversion(name) { ConvertManager.shared.ensure(source: name) }     // .mkv / .avi ...: made playable
                    imported += 1
                } catch {
                    failure = error.localizedDescription
                }
            }
            busyText = nil
            model.reload()
            if let failure { message = failure }
            if imported > 0 { showToast(Lf(imported == 1 ? "Imported %lld file" : "Imported %lld files", imported)) }
        }
        
        /// Points a clip at a new file. Returns true when the clip had to be shortened.
        private func repoint(_ clip: EditingView.Clip, to name: String, info: MediaInfo) -> Bool {
            clip.clipName = name
            var shortened = false
            if info.kind == .video || info.kind == .audio {
                let source = info.duration
                clip.originalDuration = source
                if clip.startClipTrim >= source - 0.1 { clip.startClipTrim = 0 }
                let room = max(0.1, source - clip.startClipTrim)
                var used = Float(clip.timeMap.sourceOffset(atLocal: Double(clip.duration)))   // seconds of the file the clip plays at its speed
                if used > room + 0.0005 {
                    clip.duration = clip.duration * room / used
                    used = Float(clip.timeMap.sourceOffset(atLocal: Double(clip.duration)))
                    shortened = true
                }
                clip.endClipTrim = max(0, source - clip.startClipTrim - used)
            }
            if info.kind != .audio {
                if clip.mediaWidth > 0, clip.mediaHeight > 0 {       // a template's frame: it stays, the new picture is cut to it
                    clip.mediaWidth = info.width
                    clip.mediaHeight = info.height
                } else {
                    clip.width = info.width
                    clip.height = info.height
                }
            }
            if info.kind == .video { clip.isClipHasAudio = info.hasAudio }
            return shortened
        }
        
        private func replaceFile(_ old: ProjectFileItem, with url: URL) {
            busyText = L("Replacing…")
            let path = projectPath
            Task { @MainActor in
                defer { busyText = nil }
                let scoped = url.startAccessingSecurityScopedResource()
                defer { if scoped { url.stopAccessingSecurityScopedResource() } }
                
                let info = await MediaProbe.probe(url)
                guard info.kind == old.kind else {
                    let kind = old.kind.title.lowercased()
                    message = Lf("A %@ clip can only be replaced by another %@ file.", kind, kind)
                    return
                }
                
                let newName: String
                do {
                    newName = try await Task.detached(priority: .userInitiated) {
                        try ProjectLibrary.replace(oldName: old.name, with: url, projectPath: path)
                    }.value
                } catch {
                    message = error.localizedDescription
                    return
                }
                
                var updated = 0, shortened = 0
                for track in timeline.tracks {
                    for clip in track.clips where usesFile(clip, old.name) {
                        if repoint(clip, to: newName, info: info) { shortened += 1 }
                        updated += 1
                    }
                }
                if newName != old.name { ProjectLibrary.delete(name: old.name, projectPath: path) }
                
                timeline.recalculateDuration()
                commandManager.clearHistory()
                if updated > 0 { onDeselect() }
                model.reload()
                onChanged()
                
                var text = updated == 0 ? Lf("Replaced %@", old.displayName)
                    : Lf(updated == 1 ? "Replaced in %lld clip" : "Replaced in %lld clips", updated)
                if shortened > 0 { text += Lf(" · %lld shortened to fit", shortened) }
                showToast(text)
            }
        }
        
        // MARK: Folders
        
        private func createFolder(_ typed: String) {
            do {
                _ = try ProjectLibrary.createFolder(typed, in: currentFolder, projectPath: projectPath)
                model.reload()
            } catch {
                message = error.localizedDescription
            }
        }
        
        /// Moves a file; every clip that uses it follows (the clip's name is its path inside Clips).
        private func moveFile(_ item: ProjectFileItem, to folder: String) {
            do {
                let newName = try ProjectLibrary.move(item.name, toFolder: folder, projectPath: projectPath)
                guard newName != item.name else { return }
                for track in timeline.tracks {
                    for clip in track.clips where usesFile(clip, item.name) {
                        clip.clipName = newName
                        if clip.reversedCopy == item.name + ".reversed.mp4" { clip.reversedCopy = newName + ".reversed.mp4" }
                    }
                }
                commandManager.clearHistory()
                model.reload()
                onChanged()
                showToast(Lf("Moved to %@", folder.isEmpty ? L("Clips") : (folder as NSString).lastPathComponent))
            } catch {
                message = error.localizedDescription
            }
        }
        
        // MARK: Solid colour
        
        private func createSolid(_ color: UIColor) {
            do {
                let name = try ProjectLibrary.createSolidColorImage(color, projectPath: projectPath, folder: currentFolder)
                model.reload()
                showToast(Lf("Created %@", (name as NSString).lastPathComponent))
            } catch {
                message = error.localizedDescription
            }
        }
    }
}

// MARK: - Thumbnail

struct ProjectFileThumbnail: View {
    let item: ProjectFileItem
    @State private var image: UIImage?
    
    var body: some View {
        Color(hex: "#222222")
            .aspectRatio(16.0 / 9.0, contentMode: .fit)
            .overlay(
                ZStack {
                    if item.kind == .audio {
                        Color(hex: "#14283D")
                        Image(systemName: "waveform")
                            .font(.system(size: 24))
                            .foregroundColor(Color(red: 0x1E / 255, green: 0x90 / 255, blue: 0xFF / 255))
                    } else if item.isLost {
                        Image(systemName: "questionmark.square.dashed")
                            .font(.system(size: 22))
                            .foregroundColor(.white.opacity(0.5))
                    } else if let image {
                        Image(uiImage: image)
                            .resizable()
                            .scaledToFill()           // crop, never stretch (portrait clips)
                    } else {
                        Image(systemName: item.kind.symbol)
                            .font(.system(size: 18))
                            .foregroundColor(.white.opacity(0.3))
                    }
                }
            )
            .clipped()
            .task(id: "\(item.name)|\(item.bytes)|\(item.modified.timeIntervalSince1970)") {
                guard item.kind != .audio, !item.isLost else { return }
                image = await ClipMediaCache.shared.thumbnail(url: MediaCompat.playableURL(item.url), isVideo: item.kind == .video, time: 0)   // a converted copy for .mkv / .avi ...
            }
    }
}

// MARK: - Solid colour sheet

private struct SolidColorSheet: View {
    let onCreate: (UIColor) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var color: Color = .black
    
    var body: some View {
        VStack(spacing: 16) {
            Text("Solid colour image")
                .font(.headline)
            RoundedRectangle(cornerRadius: 10)
                .fill(color)
                .frame(height: 90)
                .overlay(RoundedRectangle(cornerRadius: 10).stroke(Color.gray.opacity(0.5), lineWidth: 1))
            ColorPicker("Colour", selection: $color, supportsOpacity: true)
            HStack {
                Button("Cancel", role: .cancel) { dismiss() }
                Spacer()
                Button("Create") {
                    onCreate(UIColor(color))
                    dismiss()
                }
                .buttonStyle(.borderedProminent)
            }
        }
        .padding(20)
        .presentationDetents([.height(320)])
    }
}

// MARK: - Move a file to a folder

struct MoveToFolderSheet: View {
    let item: ProjectFileItem
    let folders: [String]
    let onPick: (String) -> Void
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            List {
                Button { onPick(""); dismiss() } label: {
                    row(title: L("Clips"), depth: 0, current: item.folder.isEmpty)
                }
                ForEach(folders, id: \.self) { folder in
                    Button { onPick(folder); dismiss() } label: {
                        row(title: (folder as NSString).lastPathComponent, depth: folder.split(separator: "/").count, current: item.folder == folder)
                    }
                }
            }
            .navigationTitle("Move to folder")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } } }
        }
        .presentationDetents([.medium, .large])
    }

    private func row(title: String, depth: Int, current: Bool) -> some View {
        HStack {
            Image(systemName: "folder").foregroundColor(.secondary)
            Text(verbatim: title).foregroundColor(.primary)
            Spacer()
            if current { Image(systemName: "checkmark").foregroundColor(.secondary) }
        }
        .padding(.leading, CGFloat(max(0, depth - 1)) * 16)
    }
}
