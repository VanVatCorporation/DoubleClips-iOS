import SwiftUI
import UIKit

struct HomeView: View {
    @Binding var isBlockingGestures: Bool // Controls parent TabView swipe
    /// Shared StorageModel (owned by ContentView) — used for the "Back up to Drive" shortcut.
    @EnvironmentObject private var storageModel: StorageModel
    
    @State private var projects: [ProjectData] = []
    @State private var isLoading: Bool = false
    @State private var showBackupSheet = false
    // Import project (ZIP) — see ProjectImporter.swift
    @StateObject private var importer = ProjectImportController()
    @State private var showImporter = false
    @State private var pendingImport = false
    // "Open in DoubleClips" (IncomingFiles.swift) and Share project as ZIP (ProjectExporter.swift)
    @ObservedObject private var incoming = IncomingFileCenter.shared
    @ObservedObject private var notifications = AppNotifications.shared
    @StateObject private var shareController = ProjectShareController()
    @State private var showAddProjectPopup: Bool = false
    @State private var editingProject: ProjectData? = nil
    /// "Join on this network": asked for in the add sheet, its own sheet, and the project to open when that closes.
    @State private var pendingLanJoin = false
    @State private var showLanJoin = false
    @State private var lanProject: ProjectData?
    /// A package (creator) project open on its own screen.
    @State private var editingCreator: ProjectData? = nil
    
    // Alert States
    @State private var showingRenameAlert = false
    @State private var projectToRename: ProjectData?
    @State private var newProjectTitle = ""
    
    @State private var showingDeleteAlert = false
    @State private var projectToDelete: ProjectData?
    
    @State private var errorMessage: String?
    
    // Real Project Loader — equivalent of MainAreaScreen.reloadingProject()
    func loadProjects() {
        isLoading = true
        DispatchQueue.global(qos: .userInitiated).async {
            // Ensure the projects root directory exists
            IOHelper.createEmptyDirectories(Constants.DEFAULT_PROJECT_DIRECTORY)
            
            // List all subdirectories in the projects folder
            let dirs = IOHelper.listFiles(Constants.DEFAULT_PROJECT_DIRECTORY, options: .directories)
            
            var loaded: [ProjectData] = []
            for dir in dirs {
                if let data = ProjectData.loadProperties(from: dir.path) {
                    loaded.append(data)
                }
            }
            
            // Sort by timestamp descending (newest first) — matching Android default
            loaded.sort { $0.projectTimestamp > $1.projectTimestamp }
            
            DispatchQueue.main.async {
                projects = loaded
                isLoading = false
            }
        }
    }
    
    /// Starts the import of a ZIP that was opened from outside the app, as soon as nothing else is
    /// in the way (editor closed, no other import running). Safe to call at any time.
    /// Opens the project a tapped reminder points at (if it still exists). Another project open in the editor is closed first.
    private func openProjectFromNotification() {
        guard let path = notifications.takePendingProject() else { return }
        loadProjects()   // a project made while the list was not on screen (a template opened for editing)
        guard let project = ProjectData.loadProperties(from: path) else { return }
        if let open = editingProject {
            if open.projectPath == path { return }
            editingProject = nil
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) { editingProject = project }
        } else {
            editingProject = project
        }
    }

    private func processIncomingZip() {
        guard editingProject == nil, !importer.isRunning, !shareController.isRunning,
              let url = incoming.takePending() else { return }
        importer.start(zipURL: url, onFinished: {
            IncomingFileCenter.removeInboxCopy(url)
            loadProjects()
            processIncomingZip()    // another file may have arrived meanwhile
        })
    }
    
    /// <project>/preview.png is written by the editor on every save (same file Android uses).
    private func thumbnail(for project: ProjectData) -> Image {
        let path = IOHelper.combinePath(project.projectPath, "preview.png")
        if let ui = UIImage(contentsOfFile: path) { return Image(uiImage: ui) }
        return Image(systemName: "photo")
    }
    
    // Real Project Creator — equivalent of MainAreaScreen.addNewProjectWithName(title)
    func createProject(title: String) -> ProjectData? {
        // Find next available project_N directory
        let projectPath = IOHelper.getNextIndexPathInFolder(
            folderPath: Constants.DEFAULT_PROJECT_DIRECTORY,
            prefix: "project_",
            extension: "",
            createEmptyFile: false
        )
        
        // Create the project directory
        IOHelper.createEmptyDirectories(projectPath)
        guard IOHelper.isFileExist(projectPath) else { return nil }
        
        // Create required subdirectories (matching Java's basicDir + previewDir)
        IOHelper.createEmptyDirectories(IOHelper.combinePath(projectPath, Constants.DEFAULT_CLIP_TEMP_DIRECTORY, "frames"))
        IOHelper.createEmptyDirectories(IOHelper.combinePath(projectPath, Constants.DEFAULT_PREVIEW_CLIP_DIRECTORY))
        IOHelper.createEmptyDirectories(IOHelper.combinePath(projectPath, Constants.DEFAULT_CLIP_DIRECTORY))
        // A new project starts with the app's setting for imports (copy into the project, or keep pointers to the originals).
        MediaLinks.initNewProject(projectPath, copyImports: MediaLinks.globalCopyImports)
        
        // Build and save project.properties
        let now = Int64(Date().timeIntervalSince1970 * 1000)
        var data = ProjectData(
            projectPath: projectPath,
            projectTitle: title,
            projectTimestamp: now,
            projectSize: 0,
            projectDuration: 0
        )
        data.version = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String
        data.savePropertiesAtProject()
        
        return data
    }
    
    /// A package (creator) project: a folder with the draft package and project.properties (kind creator). It opens its own screen.
    func createPackageProject(title: String) -> ProjectData? {
        let projectPath = IOHelper.getNextIndexPathInFolder(
            folderPath: Constants.DEFAULT_PROJECT_DIRECTORY,
            prefix: "project_",
            extension: "",
            createEmptyFile: false
        )
        IOHelper.createEmptyDirectories(projectPath)
        guard IOHelper.isFileExist(projectPath) else { return nil }
        let draft = CreatorProject.create(title: title, author: nil)
        do {
            try Data(draft.utf8).write(to: URL(fileURLWithPath: IOHelper.combinePath(projectPath, CreatorProject.file)), options: .atomic)
        } catch {
            try? FileManager.default.removeItem(atPath: projectPath)
            return nil
        }
        let now = Int64(Date().timeIntervalSince1970 * 1000)
        var data = ProjectData(projectPath: projectPath, projectTitle: title, projectTimestamp: now, projectSize: 0, projectDuration: 0)
        data.version = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String
        data.projectKind = "creator"
        data.savePropertiesAtProject()
        return data
    }

    /// A project opens in its own screen: the editor, or the package screen for a package project.
    private func open(_ project: ProjectData) {
        if project.isCreator { editingCreator = project } else { editingProject = project }
    }
    
    var body: some View {
        NavigationStack {
        ZStack {
            Color.mdBackground.edgesIgnoringSafeArea(.all)
            
            VStack(spacing: 0) {
                // Creative Header / Action Area (Fixed at top)
                Button(action: {
                    showAddProjectPopup = true
                }) {
                    VStack(spacing: 4) {
                        Image(systemName: "plus")
                            .font(.system(size: 48))
                            .foregroundColor(.white)
                        
                        Text("Start Creating")
                            .font(.system(size: 22, weight: .bold))
                            .foregroundColor(.white)
                            .padding(.top, 8)
                        
                        Text("Tap to create a new project")
                            .font(.system(size: 14))
                            .foregroundColor(.white.opacity(0.8))
                    }
                    .frame(maxWidth: .infinity)
                    .frame(height: 180)
                    .background(Color.iosBlue) // Using the new color
                    .cornerRadius(24)
                    .shadow(color: Color.black.opacity(0.2), radius: 8, x: 0, y: 4)
                    .padding(16) // Margin: 16dp
                }
                
                // Section Title
                HStack {
                    Text("Recent Projects")
                        .font(.system(size: 20, weight: .bold)) // 20sp bold
                        .foregroundColor(.primary)
                        .padding(.horizontal, 24)
                        .padding(.vertical, 8)
                    Spacer()
                }
                
                // Project List (Scrollable)
                List {
                    ForEach(projects) { project in
                            ProjectElementView(
                                project: project,
                                image: thumbnail(for: project),
                                onEdit: { open(project) },
                                onEditTitle: {
                                    projectToRename = project
                                    newProjectTitle = project.projectTitle
                                    showingRenameAlert = true
                                },
                                onShare: { shareController.start(project: project) },
                                onClone: {
                                    if let cloned = project.clone() {
                                        withAnimation {
                                            projects.insert(cloned, at: 0)
                                        }
                                    }
                                },
                                onUpload: {
                                    storageModel.startBackup(project)
                                    showBackupSheet = true
                                },
                                onDelete: {
                                    projectToDelete = project
                                    showingDeleteAlert = true
                                }
                            )
                            .listRowInsets(EdgeInsets()) // Remove default padding
                            .listRowSeparator(.hidden)
                            .listRowBackground(Color.clear)
                            .padding(.horizontal, 5) // match android layout margin
                            .padding(.top, 5)
                            .onTapGesture {
                                open(project)
                            }
                    }
                }
                .listStyle(PlainListStyle())
                .refreshable {
                    loadProjects()
                }
                .background(Color.mdBackground) // Background behind list (Adaptive)
            }
            
            // Progress Bar
            if isLoading && projects.isEmpty { // Only show full screen loader if empty
                ProgressView()
                    .scaleEffect(1.5)
            }
        }
        .onAppear {
            loadProjects()
            processIncomingZip()
            openProjectFromNotification()   // a cold launch from a tapped reminder
        }
        .onChange(of: incoming.pendingZip) { _, _ in processIncomingZip() }
        // A tapped "finish your project" reminder: straight into that project's editor.
        .onChange(of: notifications.pendingProjectPath) { _, _ in openProjectFromNotification() }
        // Back from the editor: a ZIP that arrived meanwhile can be imported now.
        .onChange(of: editingProject) { _, newValue in
            if newValue == nil { processIncomingZip() }
        }
        .navigationDestination(item: $editingProject) { project in
            EditingView(project: project, isPreview: false)
                .onAppear { isBlockingGestures = true }
                .onDisappear { isBlockingGestures = false }
        }
        .navigationDestination(item: $editingCreator) { project in
            CreatorProjectView(project: project)
                .onAppear { isBlockingGestures = true }
                .onDisappear { isBlockingGestures = false; loadProjects() }
        }
        .sheet(isPresented: $showAddProjectPopup, onDismiss: {
            // A file picker can't be presented while the sheet is still on its way out.
            if pendingImport {
                pendingImport = false
                showImporter = true
            }
            if pendingLanJoin {
                pendingLanJoin = false
                showLanJoin = true
            }
        }) {
            AddProjectPopup(
                onNewProject: { newProject in
                    // Create real project on disk, then use the returned data
                    if let realProject = createProject(title: newProject.projectTitle) {
                        withAnimation(.spring(response: 0.4, dampingFraction: 0.8)) {
                            projects.insert(realProject, at: 0)
                        }
                        // Open editor immediately, just like Android does
                        editingProject = realProject
                    }
                    showAddProjectPopup = false
                },
                onImportProject: {
                    pendingImport = true
                    showAddProjectPopup = false
                },
                onNewPackage: { title in
                    if let created = createPackageProject(title: title) {
                        withAnimation(.spring(response: 0.4, dampingFraction: 0.8)) {
                            projects.insert(created, at: 0)
                        }
                        editingCreator = created
                    }
                    showAddProjectPopup = false
                },
                onJoinNetwork: {
                    pendingLanJoin = true
                    showAddProjectPopup = false
                }
            )
        }
        .sheet(isPresented: $showLanJoin, onDismiss: {
            guard let project = lanProject else { return }
            lanProject = nil
            loadProjects()
            editingProject = project
        }) {
            LanJoinView(create: { createProject(title: $0) }, onJoined: { lanProject = $0; showLanJoin = false })
        }
        .sheet(isPresented: $showBackupSheet) {
            BackupProjectView(model: storageModel)
        }
        .projectImport(controller: importer, showImporter: $showImporter, onProjectsChanged: { loadProjects() })
        .projectShare(controller: shareController)
        // Rename Alert
        .alert("Rename Project", isPresented: $showingRenameAlert) {
            TextField("New Title", text: $newProjectTitle)
            Button("Cancel", role: .cancel) { }
            Button("Rename") {
                if var project = projectToRename {
                    do {
                        try project.rename(to: newProjectTitle)
                        // Re-read from disk: the list always mirrors what is really stored.
                        loadProjects()
                    } catch {
                        errorMessage = error.localizedDescription
                    }
                }
            }
        }
        // Delete Alert
        .alert("Delete Project?", isPresented: $showingDeleteAlert, presenting: projectToDelete) { project in
             Button("Delete", role: .destructive) {
                 do {
                     // Only drop it from the list once it is really gone from disk.
                     try project.delete()
                     withAnimation {
                         projects.removeAll { $0.id == project.id }
                     }
                 } catch {
                     errorMessage = error.localizedDescription
                 }
             }
             Button("Cancel", role: .cancel) { }
        } message: { project in
            Text("Are you sure you want to delete '\(project.projectTitle)'? This action cannot be undone.")
        }
        // Errors from rename / delete (previously these failed silently)
        .alert("Something went wrong",
               isPresented: Binding(get: { errorMessage != nil }, set: { if !$0 { errorMessage = nil } })) {
            Button("OK", role: .cancel) { }
        } message: {
            Text(L(errorMessage ?? ""))
        }
    }
        } // NavigationStack
    }


#Preview {
    HomeView(isBlockingGestures: .constant(false))
        .environmentObject(StorageModel())
}
