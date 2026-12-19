import SwiftUI
import UIKit

// MARK: - The screen of a package (creator) project (desktop: CreatorProjectWindow, Android: CreatorProjectActivity)
//
// The project is the draft of a shared package (`CreatorProject`): a list of items (animations, effects, transitions, text animations)
// and, for the selected one, its json to edit. Check runs the package's own validation, "Test in the editor" installs it into this
// app, Export writes the bundle (.zip) or the package .json, "Post as asset" opens the post sheet with the package already chosen.
// Every change is saved to the project at once.

struct CreatorProjectView: View {
    @State var project: ProjectData
    @Environment(\.dismiss) private var dismiss

    @State private var draft = ""
    @State private var items: [CreatorProject.Item] = []
    @State private var current: CreatorProject.Item?
    @State private var editorText = ""
    @State private var dirty = false
    @State private var loadingEditor = false
    @State private var itemStatus: (text: String, error: Bool)?
    @State private var status: (text: String, error: Bool)?
    @State private var loaded = false

    @StateObject private var preview = PackagePreviewModel()
    @State private var previewTask: Task<Void, Never>?

    @State private var showDetails = false
    @State private var showDiscardFor: PendingAction?
    @State private var showRemove = false
    @State private var shareItem: ShareItem?
    @State private var postItem: PostItem?

    private struct ShareItem: Identifiable { let id = UUID(); let url: URL }
    private struct PostItem: Identifiable { let id = UUID(); let url: URL; let title: String }
    /// What the user was doing when unapplied changes stood in the way.
    private enum PendingAction: Identifiable {
        case select(CreatorProject.Item), add(String), leave
        var id: String {
            switch self {
            case .select(let i): return "select-\(i.key)"
            case .add(let s): return "add-\(s)"
            case .leave: return "leave"
            }
        }
    }

    private var draftURL: URL { URL(fileURLWithPath: IOHelper.combinePath(project.projectPath, CreatorProject.file)) }

    var body: some View {
        VStack(spacing: 10) {
            PackagePreviewView(model: preview).padding(.horizontal)
            List {
                ForEach(items) { item in
                    Button { choose(item) } label: {
                        HStack {
                            Text("\(Self.kindLabel(item.section))  ·  \(item.name.isEmpty ? item.id : item.name)")
                                .foregroundColor(.primary).lineLimit(1)
                            Spacer()
                            if item == current { Image(systemName: "checkmark").foregroundColor(.mdPrimary) }
                        }
                    }
                }
            }
            .listStyle(.plain)
            .frame(height: 104)

            HStack(spacing: 24) {
                Menu {
                    ForEach(CreatorProject.sections, id: \.self) { section in
                        Button(Self.kindLabel(section)) { requestAdd(section) }
                    }
                } label: { Label("Add", systemImage: "plus") }
                Button(role: .destructive) { showRemove = true } label: { Label("Remove", systemImage: "trash") }
                    .disabled(current == nil)
                Spacer()
            }
            .padding(.horizontal)

            JSONTextView(text: $editorText, isEnabled: current != nil)
                .padding(.horizontal)
                .onChange(of: editorText) { _, _ in if !loadingEditor { dirty = true; schedulePreview() } }

            HStack {
                Button("Apply") { applyEditor() }.buttonStyle(.borderedProminent).disabled(!dirty || current == nil)
                if let itemStatus { Text(itemStatus.text).font(.footnote).foregroundColor(itemStatus.error ? .red : .green).lineLimit(3) }
                Spacer()
            }
            .padding(.horizontal)

            HStack {
                Button("Check") { _ = runCheck(say: true) }
                Button("Test in the editor") { testInstall() }
                Button("Post as asset") { postAsAsset() }
            }
            .buttonStyle(.bordered)
            HStack {
                Button("Export bundle (.zip)") { exportBundle() }
                Button("Export package (.json)") { exportJson() }
            }
            .buttonStyle(.bordered)

            if let status { Text(status.text).font(.footnote).foregroundColor(status.error ? .red : .green).padding(.horizontal) }
            Text("A package holds data only: curves, filters and text settings. Nothing in it can run.")
                .font(.caption2).foregroundColor(.secondary).padding(.horizontal)
        }
        .padding(.vertical, 8)
        .navigationTitle(project.projectTitle)
        .navigationBarTitleDisplayMode(.inline)
        .navigationBarBackButtonHidden(true)
        .toolbar(.hidden, for: .tabBar)      // the room goes to the preview and the text
        .toolbar {
            ToolbarItem(placement: .navigationBarLeading) {
                Button { if dirty { showDiscardFor = .leave } else { dismiss() } } label: { Label("Back", systemImage: "chevron.left") }
            }
            ToolbarItem(placement: .navigationBarTrailing) { Button("Details") { showDetails = true } }
        }
        .onAppear { if !loaded { load() } }
        .sheet(isPresented: $showDetails) {
            CreatorDetailsSheet(draft: draft) { newDraft in
                commit(newDraft, select: nil)
                ok(L("Details saved."))
            }
        }
        .sheet(item: $shareItem) { ActivityView(items: [$0.url]) }
        .sheet(item: $postItem) { PostAssetView(onPosted: {}, presetFile: $0.url, presetTitle: $0.title) }
        .confirmationDialog("This item has changes that were not applied. Discard them?", isPresented: Binding(
            get: { showDiscardFor != nil }, set: { if !$0 { showDiscardFor = nil } }), titleVisibility: .visible) {
            Button("Discard", role: .destructive) {
                dirty = false
                if let action = showDiscardFor {
                    switch action {
                    case .select(let item): show(item)
                    case .add(let section): addItem(section)
                    case .leave: dismiss()
                    }
                }
                showDiscardFor = nil
            }
            Button("Cancel", role: .cancel) { showDiscardFor = nil }
        }
        .alert("Remove this item from the package?", isPresented: $showRemove) {
            Button("Remove", role: .destructive) { removeSelected() }
            Button("Cancel", role: .cancel) { }
        }
    }

    // MARK: Showing the draft

    private func load() {
        loaded = true
        guard let text = try? String(contentsOf: draftURL, encoding: .utf8) else { fail(L("Couldn't open this package project.")); return }
        draft = text
        reload(select: nil)
    }

    /// Fills the list from the draft and selects the item with this key ("section:id"), or the first one.
    private func reload(select: String?) {
        do { items = try CreatorProject.items(draft) } catch { fail(error.localizedDescription); return }
        let pick = items.first { $0.key == select } ?? items.first
        show(pick)
    }

    private func show(_ item: CreatorProject.Item?) {
        current = item
        loadingEditor = true
        editorText = item.flatMap { (try? CreatorProject.itemJson(draft, section: $0.section, id: $0.id)) ?? nil } ?? ""
        DispatchQueue.main.async { loadingEditor = false }
        dirty = false
        itemStatus = nil
        showPreview()
    }

    /// The preview follows the typing, a moment after the last key.
    private func schedulePreview() {
        previewTask?.cancel()
        previewTask = Task { @MainActor in
            try? await Task.sleep(nanoseconds: 350_000_000)
            if !Task.isCancelled { showPreview() }
        }
    }

    /// Plays what the editor holds now, applied or not; text that can't be read keeps the last picture and says why.
    private func showPreview() {
        previewTask?.cancel()
        guard let current else { preview.show(nil); return }
        do {
            preview.show(try PackageDraftScene.load(draft: draft, section: current.section, itemText: editorText))
            if dirty { itemStatus = nil }
        } catch { itemStatus = (error.localizedDescription, true) }
    }

    private func choose(_ item: CreatorProject.Item) {
        guard item != current else { return }
        if dirty { showDiscardFor = .select(item) } else { show(item) }
    }

    // MARK: Editing

    private func applyEditor() {
        guard let cur = current else { return }
        do {
            let newDraft = try CreatorProject.putItem(draft, section: cur.section, oldId: cur.id, itemText: editorText)
            let newId = CreatorProject.idOfItem(editorText) ?? cur.id
            commit(newDraft, select: "\(cur.section):\(newId)")
            itemStatus = (L("Applied."), false)
        } catch {
            itemStatus = (error.localizedDescription, true)
        }
    }

    private func requestAdd(_ section: String) {
        if dirty { showDiscardFor = .add(section) } else { addItem(section) }
    }

    private func addItem(_ section: String) {
        do {
            let newDraft = try CreatorProject.addStarter(draft, section: section)
            let before = Set(items.map { $0.key })
            let key = (try CreatorProject.items(newDraft)).first { !before.contains($0.key) }?.key
            commit(newDraft, select: key)
        } catch { fail(error.localizedDescription) }
    }

    private func removeSelected() {
        guard let cur = current else { return }
        do {
            dirty = false
            commit(try CreatorProject.removeItem(draft, section: cur.section, id: cur.id), select: nil)
        } catch { fail(error.localizedDescription) }
    }

    /// Keeps the new draft: written to the project atomically, then the list follows.
    private func commit(_ newDraft: String, select: String?) {
        do {
            try Data(newDraft.utf8).write(to: draftURL, options: .atomic)
        } catch {
            fail(Lf("Couldn't save the project: %@", error.localizedDescription))
            return
        }
        draft = newDraft
        project.projectTimestamp = Int64(Date().timeIntervalSince1970 * 1000)
        project.savePropertiesAtProject()
        reload(select: select)
    }

    // MARK: Check / test / export / post

    @discardableResult
    private func runCheck(say: Bool) -> Bool {
        do {
            let info = try CreatorProject.check(draft)
            if say { ok(Lf("Valid: %lld items.", info.itemCount)) }
            return true
        } catch {
            fail(error.localizedDescription)
            return false
        }
    }

    private func testInstall() {
        guard runCheck(say: false) else { return }
        do {
            ClipAnimationStore.loadAll()
            let info = try SharedPackage.install(draft)
            ok(Lf("Installed \"%@\" in this app. Its items are in the editor's pickers now. Installing again after a change updates them; removed or renamed items go at the next start.", info.name))
        } catch { fail(error.localizedDescription) }
    }

    private var packageId: String { (try? CreatorProject.meta(draft, "id")) ?? "package" }

    private func exportBundle() {
        guard runCheck(say: false) else { return }
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("\(packageId).zip")
        do {
            try CreatorProject.exportBundle(draft, preview: AssetPreviewMaker.jpegForPackage(draft), to: url)
            shareItem = ShareItem(url: url)
            ok(L("Exported. Importing this file (Animation packs > Import) installs the package."))
        } catch { fail(error.localizedDescription) }
    }

    private func exportJson() {
        guard runCheck(say: false) else { return }
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("\(packageId).json")
        do {
            try Data(draft.utf8).write(to: url, options: .atomic)
            shareItem = ShareItem(url: url)
        } catch { fail(error.localizedDescription) }
    }

    private func postAsAsset() {
        guard runCheck(say: false) else { return }
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("\(packageId).json")
        do {
            try Data(draft.utf8).write(to: url, options: .atomic)
            postItem = PostItem(url: url, title: (try? CreatorProject.meta(draft, "name")) ?? packageId)
        } catch { fail(error.localizedDescription) }
    }

    private func ok(_ text: String) { status = (text, false) }
    private func fail(_ text: String) { status = (text, true) }

    static func kindLabel(_ section: String) -> String {
        switch section {
        case "animations": return L("Animation")
        case "effects": return L("Effect")
        case "transitions": return L("Transition")
        default: return L("Text animation")
        }
    }
}

// MARK: - Package details (name, id, author, version, description)

private struct CreatorDetailsSheet: View {
    let draft: String
    var onSave: (String) -> Void
    @Environment(\.dismiss) private var dismiss

    @State private var name = ""
    @State private var id = ""
    @State private var author = ""
    @State private var version = ""
    @State private var text = ""
    @State private var error: String?

    var body: some View {
        NavigationStack {
            Form {
                TextField("Name", text: $name)
                TextField("Id (a-z, 0-9, - and _)", text: $id).textInputAutocapitalization(.never).autocorrectionDisabled()
                TextField("Author", text: $author)
                TextField("Version", text: $version).keyboardType(.numberPad)
                TextField("Description", text: $text, axis: .vertical).lineLimit(2...5)
                if let error { Text(error).foregroundColor(.red).font(.footnote) }
            }
            .navigationTitle("Details")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) { Button("Save details") { save() } }
            }
            .onAppear {
                name = (try? CreatorProject.meta(draft, "name")) ?? ""
                id = (try? CreatorProject.meta(draft, "id")) ?? ""
                author = (try? CreatorProject.meta(draft, "author")) ?? ""
                version = (try? CreatorProject.meta(draft, "version")) ?? "1"
                text = (try? CreatorProject.meta(draft, "description")) ?? ""
            }
        }
    }

    private func save() {
        guard let v = Int(version.trimmingCharacters(in: .whitespaces)) else { error = L("The version is a whole number from 1."); return }
        do {
            let oldId = try CreatorProject.meta(draft, "id")
            let newId = id.trimmingCharacters(in: .whitespaces)
            onSave(try CreatorProject.setMeta(draft, id: newId == oldId ? nil : newId, name: name, author: author, description: text, version: v))
            dismiss()
        } catch { self.error = error.localizedDescription }
    }
}

// MARK: - A plain text view for json (no smart quotes / dashes, no autocorrect, monospaced)

private struct JSONTextView: UIViewRepresentable {
    @Binding var text: String
    var isEnabled: Bool

    func makeUIView(context: Context) -> UITextView {
        let view = UITextView()
        view.font = UIFont.monospacedSystemFont(ofSize: 12, weight: .regular)
        view.autocorrectionType = .no
        view.autocapitalizationType = .none
        view.smartQuotesType = .no
        view.smartDashesType = .no
        view.smartInsertDeleteType = .no
        view.spellCheckingType = .no
        view.backgroundColor = .secondarySystemBackground
        view.layer.cornerRadius = 10
        view.textContainerInset = UIEdgeInsets(top: 8, left: 6, bottom: 8, right: 6)
        view.delegate = context.coordinator
        return view
    }

    func updateUIView(_ view: UITextView, context: Context) {
        if view.text != text { view.text = text }
        view.isEditable = isEnabled
        view.alpha = isEnabled ? 1 : 0.5
    }

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    final class Coordinator: NSObject, UITextViewDelegate {
        var parent: JSONTextView
        init(_ parent: JSONTextView) { self.parent = parent }
        func textViewDidChange(_ textView: UITextView) { parent.text = textView.text }
    }
}
