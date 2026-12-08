import SwiftUI
import UniformTypeIdentifiers

// MARK: - Link media
//
// Shown when the editor opens a project that has media it only POINTS at (MediaLinks) whose file is gone or changed. Lists the lost
// entries (name, where the file was last seen, duration) with an "x/y media linked" counter. Pick an entry and "Link media" to choose the
// new file; with "Link media when selecting a folder" on, choose a folder instead and every lost entry whose file name is in it (at any
// depth) is linked at once. Cancel keeps the project open; the sheet comes back the next time the project loads.

struct LinkMediaSheet: View {
    let projectPath: String
    /// Called when the sheet closes after linking at least one file (the editor refreshes the preview).
    let onLinked: () -> Void
    
    @Environment(\.dismiss) private var dismiss
    @State private var lost: [MediaLinks.Link]
    @State private var linked: Set<String> = []
    @State private var selected: String?
    @State private var byFolder = false
    @State private var showFilePicker = false
    @State private var showFolderPicker = false
    @State private var busy = false
    @State private var message: String?
    
    init(projectPath: String, onLinked: @escaping () -> Void) {
        self.projectPath = projectPath
        self.onLinked = onLinked
        let list = MediaLinks.of(projectPath).lostLinks()
        _lost = State(initialValue: list)
        _selected = State(initialValue: list.first?.name)
    }
    
    private var allLinked: Bool { linked.count >= lost.count }
    
    var body: some View {
        VStack(spacing: 0) {
            Text("Link media")
                .font(.system(size: 17, weight: .bold))
                .padding(.top, 18)
            Text(Lf("%lld/%lld media linked", linked.count, lost.count))
                .font(.system(size: 13))
                .foregroundColor(.secondary)
                .padding(.top, 4)
                .padding(.bottom, 10)
            
            HStack(spacing: 8) {
                Text("Name").frame(maxWidth: .infinity, alignment: .leading)
                Text("Last path").frame(maxWidth: .infinity, alignment: .leading)
                Text("Duration").frame(width: 62, alignment: .trailing)
            }
            .font(.system(size: 11, weight: .semibold))
            .foregroundColor(.secondary)
            .padding(.horizontal, 16)
            .padding(.bottom, 6)
            Divider()
            
            ScrollView {
                VStack(spacing: 0) {
                    ForEach(lost) { link in
                        row(link)
                        Divider()
                    }
                }
            }
            
            Toggle("Link media when selecting a folder", isOn: $byFolder)
                .font(.system(size: 14))
                .padding(.horizontal, 16)
                .padding(.vertical, 10)
            
            HStack(spacing: 12) {
                Button("Cancel") { finish() }
                    .buttonStyle(.bordered)
                    .frame(maxWidth: .infinity)
                Button(allLinked ? "Done" : "Link media") {
                    if allLinked { finish() }
                    else if byFolder { showFolderPicker = true }
                    else if selected != nil { showFilePicker = true }
                }
                .buttonStyle(.borderedProminent)
                .disabled(busy)
                .frame(maxWidth: .infinity)
            }
            .padding(.horizontal, 16)
            .padding(.bottom, 16)
        }
        .overlay(alignment: .top) {
            if let message {
                Text(verbatim: message)
                    .font(.system(size: 12))
                    .padding(8)
                    .background(Capsule().fill(Color.black.opacity(0.8)))
                    .foregroundColor(.white)
                    .padding(.top, 8)
                    .transition(.opacity)
            }
        }
        .fileImporter(isPresented: $showFilePicker, allowedContentTypes: [.item], allowsMultipleSelection: false) { result in
            if case .success(let urls) = result, let url = urls.first { linkFile(url) }
        }
        .fileImporter(isPresented: $showFolderPicker, allowedContentTypes: [.folder], allowsMultipleSelection: false) { result in
            if case .success(let urls) = result, let url = urls.first { linkFolder(url) }
        }
        .interactiveDismissDisabled(false)
        .onDisappear { if !linked.isEmpty { onLinked() } }
    }
    
    private func row(_ link: MediaLinks.Link) -> some View {
        let done = linked.contains(link.name)
        return HStack(spacing: 8) {
            Text(verbatim: (link.name as NSString).lastPathComponent)
                .lineLimit(1).truncationMode(.middle)
                .frame(maxWidth: .infinity, alignment: .leading)
            Text(verbatim: done ? L("Linked") : ((link.path as NSString).deletingLastPathComponent))
                .lineLimit(1).truncationMode(.middle)
                .foregroundColor(done ? .green : .secondary)
                .frame(maxWidth: .infinity, alignment: .leading)
            Text(verbatim: Self.clock(link.duration))
                .font(.system(size: 12, design: .monospaced))
                .frame(width: 62, alignment: .trailing)
        }
        .font(.system(size: 13))
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
        .background(selected == link.name && !done ? Color.gray.opacity(0.25) : Color.clear)
        .contentShape(Rectangle())
        .onTapGesture { if !done { selected = link.name } }
    }
    
    /// Every file below `folder` by lower-cased file name (a plain function: iterating a FileManager enumerator isn't allowed in async code).
    private static func index(_ folder: URL) -> [String: URL] {
        var map: [String: URL] = [:]
        guard let walker = FileManager.default.enumerator(at: folder, includingPropertiesForKeys: [.isDirectoryKey],
                                                          options: [.skipsHiddenFiles]) else { return map }
        var seen = 0
        for case let url as URL in walker {
            seen += 1
            if seen > 20000 { break }
            if (try? url.resourceValues(forKeys: [.isDirectoryKey]))?.isDirectory == true { continue }
            let key = url.lastPathComponent.lowercased()
            if map[key] == nil { map[key] = url }
        }
        return map
    }
    
    private static func clock(_ seconds: Double) -> String {
        guard seconds > 0 else { return "" }
        let total = Int(seconds.rounded())
        return String(format: "%02d:%02d", total / 60, total % 60)
    }
    
    private func finish() { dismiss() }
    
    private func toast(_ text: String) {
        withAnimation { message = text }
        DispatchQueue.main.asyncAfter(deadline: .now() + 2.5) { withAnimation { message = nil } }
    }
    
    private func nextUnlinked(after name: String?) -> String? {
        lost.first(where: { !linked.contains($0.name) && $0.name != name })?.name
    }
    
    /// The file the user picked for the selected entry.
    private func linkFile(_ url: URL) {
        guard let name = selected, !linked.contains(name) else { return }
        busy = true
        Task {
            let scoped = url.startAccessingSecurityScopedResource()
            defer { if scoped { url.stopAccessingSecurityScopedResource() } }
            let duration = await MediaProbe.probe(url).duration
            let ok = MediaLinks.of(projectPath).relink(name, to: url, duration: Double(duration))
            await MainActor.run {
                busy = false
                if ok {
                    linked.insert(name)
                    selected = nextUnlinked(after: name)
                } else {
                    toast(L("That location can't be linked."))
                }
            }
        }
    }
    
    /// The folder the user picked: every lost entry whose file name is inside it (at any depth) is linked.
    private func linkFolder(_ folder: URL) {
        busy = true
        let entries = lost.filter { !linked.contains($0.name) }
        let project = projectPath
        Task {
            let scoped = folder.startAccessingSecurityScopedResource()
            defer { if scoped { folder.stopAccessingSecurityScopedResource() } }
            
            // Everything below the folder, by lower-cased file name (the first one found wins).
            let found: [String: URL] = await Task.detached(priority: .userInitiated) { Self.index(folder) }.value
            
            var done: [String] = []
            for entry in entries {
                let key = ((entry.path as NSString).lastPathComponent).lowercased()
                guard let url = found[key] else { continue }
                let duration = await MediaProbe.probe(url).duration
                if MediaLinks.of(project).relink(entry.name, to: url, duration: Double(duration)) { done.append(entry.name) }
            }
            await MainActor.run {
                busy = false
                for name in done { linked.insert(name) }
                selected = nextUnlinked(after: nil)
                if done.isEmpty { toast(L("No lost media was found in that folder.")) }
            }
        }
    }
}
