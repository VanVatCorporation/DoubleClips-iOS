import SwiftUI
import UIKit
import UniformTypeIdentifiers

// MARK: - "Presets" in the editor
//
// The list of saved clip presets: tap one to add it at the playhead; its menu renames, shares, exports and deletes it. Desktop:
// ClipPresetsPanel, Android: ClipPresetsController. See ClipPreset.swift.

struct ClipPresetsView: View {
    typealias Drop = (row: Int, time: Float)
    /// Adds the preset at the playhead (nil) or where it was dropped.
    let onAdd: (ClipPreset, Drop?) -> Void
    /// A preset under the finger (nil = no more), and where on the timeline a point of the screen is.
    var onDrag: (ClipPreset?, CGPoint) -> Void = { _, _ in }
    var dropTarget: (CGPoint) -> Drop? = { _ in nil }

    @Environment(\.dismiss) private var dismiss
    /// The list covers the timeline: it is see-through while a preset is dragged (closing it would end the drag).
    @State private var dragging = false
    /// Falls back to false however the gesture ends, also when the system takes the finger away.
    @GestureState private var holding = false
    @State private var dropped = false
    @State private var entries: [ClipPresetLibrary.Entry] = []
    @State private var query = ""
    @State private var importing = false
    @State private var renaming: ClipPresetLibrary.Entry?
    @State private var newName = ""
    @State private var deleting: ClipPresetLibrary.Entry?
    @State private var posting: ClipPresetLibrary.Entry?
    @State private var export: JSONExport?
    @State private var note: String?

    private var shown: [ClipPresetLibrary.Entry] {
        entries.filter { StyleSearch.matches(query, $0.preset.name, $0.preset.words, L(Self.typeName($0.preset.mainType))) }
    }

    var body: some View {
        NavigationStack {
            VStack(spacing: 8) {
                if !entries.isEmpty { StyleSearchField(text: $query).padding(.horizontal, 16) }
                list
            }
            .padding(.top, 8)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
            .background(Color(hex: "#111111"))
            .navigationTitle(Text("Presets"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Close") { dismiss() } }
                ToolbarItem(placement: .primaryAction) {
                    Button { importing = true } label: { Image(systemName: "square.and.arrow.down") }
                        .accessibilityLabel(Text("Import a preset file"))
                }
            }
        }
        .preferredColorScheme(.dark)
        .background(SheetFade(hidden: dragging))
        .onChange(of: holding) { _, held in
            guard !held, dragging, !dropped else { return }
            dragging = false
            onDrag(nil, .zero)
        }
        .onAppear { reload() }
        .background(Color.clear.fileImporter(isPresented: $importing, allowedContentTypes: [.json], allowsMultipleSelection: true) { result in
            if case .success(let urls) = result { importFiles(urls) }
        })
        .background(Color.clear.sheet(item: $posting) { entry in PostAssetView(presetFile: entry.file, presetTitle: entry.preset.name) })
        .modifier(FileExchangeDialogs(export: $export, showImporter: .constant(false), importKind: .clip, note: $note, onImport: { _, _ in }))
        .background(Color.clear.alert("Rename", isPresented: Binding(get: { renaming != nil }, set: { if !$0 { renaming = nil } }), presenting: renaming) { entry in
            TextField("Preset name", text: $newName)
            Button("Cancel", role: .cancel) { }
            Button("Rename") { change { try ClipPresetLibrary.shared.rename(entry, to: newName) } }
        })
        .background(Color.clear.confirmationDialog(deleting.map { Lf("Delete the preset “%@”?", $0.preset.name) } ?? "",
                                                   isPresented: Binding(get: { deleting != nil }, set: { if !$0 { deleting = nil } }),
                                                   titleVisibility: .visible, presenting: deleting) { entry in
            Button("Delete", role: .destructive) { ClipPresetLibrary.shared.delete(entry); reload() }
        } message: { _ in
            Text("Clips you already added from it stay in your projects.")
        })
    }

    @ViewBuilder private var list: some View {
        if entries.isEmpty {
            Text(L("No presets yet.\nSelect a clip and tap Save preset. It keeps the clip's look, keyframes, effects and text, to use in any project."))
                .font(.system(size: 14)).foregroundColor(.white.opacity(0.6)).multilineTextAlignment(.center)
                .padding(32)
        } else if shown.isEmpty {
            StyleSearchEmpty()
        } else {
            ScrollView {
                LazyVStack(spacing: 4) {
                    ForEach(shown) { entry in row(entry) }
                }
                .padding(.horizontal, 16)
            }
        }
    }

    private func row(_ entry: ClipPresetLibrary.Entry) -> some View {
        HStack(spacing: 12) {
            HStack(spacing: 12) {
                sample(entry.preset)
                VStack(alignment: .leading, spacing: 2) {
                    Text(verbatim: entry.preset.name).font(.system(size: 15)).foregroundColor(.white).lineLimit(1)
                    Text(verbatim: summary(entry.preset)).font(.system(size: 12)).foregroundColor(.white.opacity(0.55))
                }
                Spacer(minLength: 0)
            }
            .contentShape(Rectangle())
            .onTapGesture { dismiss(); onAdd(entry.preset, nil) }
            .gesture(dragToTimeline(entry.preset))
            .accessibilityElement(children: .combine)
            .accessibilityAddTraits(.isButton)
            Menu { actions(entry) } label: {
                Image(systemName: "ellipsis").foregroundColor(.white.opacity(0.7)).frame(width: 44, height: 44)
            }
            .accessibilityLabel(Text("More"))
        }
        .padding(.vertical, 4)
    }

    /// Hold, then drag onto a track (like a file of the project).
    private func dragToTimeline(_ preset: ClipPreset) -> some Gesture {
        LongPressGesture(minimumDuration: 0.3)
            .sequenced(before: DragGesture(minimumDistance: 0, coordinateSpace: .global))
            .updating($holding) { _, held, _ in held = true }
            .onChanged { value in
                guard case .second(true, let drag?) = value else { return }
                if !dragging, hypot(drag.translation.width, drag.translation.height) < 12 { return }
                dragging = true
                onDrag(preset, drag.location)
            }
            .onEnded { value in
                onDrag(nil, .zero)
                guard dragging, case .second(true, let drag?) = value else { return }
                guard let target = dropTarget(drag.location) else { return }      // not on a track: the list comes back
                dismiss()
                onAdd(preset, target)
                dropped = true
            }
    }

    @ViewBuilder private func actions(_ entry: ClipPresetLibrary.Entry) -> some View {
        Button { newName = entry.preset.name; renaming = entry } label: { Label("Rename", systemImage: "pencil") }
        Button { posting = entry } label: { Label("Share as an asset", systemImage: "square.and.arrow.up") }
        Button {
            if let data = try? entry.preset.data() { export = JSONExport(name: ClipPresetLibrary.fileName(entry.preset.name), data: data) }
        } label: { Label("Export to a file", systemImage: "doc") }
        Button(role: .destructive) { deleting = entry } label: { Label("Delete", systemImage: "trash") }
    }

    private func sample(_ preset: ClipPreset) -> some View {
        RoundedRectangle(cornerRadius: 8).fill(Color(hex: preset.hasDarkWords ? "#E9EAEF" : "#222222"))
            .frame(width: 88, height: 50)
            .overlay {
                if preset.words.isEmpty {
                    Image(systemName: Self.icon(preset.mainType)).foregroundColor(.white)
                } else {
                    Text(verbatim: preset.words).font(.system(size: 12, weight: .bold)).lineLimit(1).padding(.horizontal, 6)
                        .foregroundColor(preset.wordsColor.isEmpty ? .white : Color(hex: preset.wordsColor))
                }
            }
    }

    private func summary(_ preset: ClipPreset) -> String {
        let n = preset.clips.count
        return (n == 1 ? L(Self.typeName(preset.mainType)) : Lf("%lld clips", n)) + String(format: " · %.1fs", preset.seconds)
    }

    static func icon(_ type: String) -> String {
        switch type {
        case "VIDEO": return "film"
        case "IMAGE": return "photo"
        case "AUDIO": return "waveform"
        case "TEXT": return "textformat"
        case "EFFECT": return "wand.and.stars"
        default: return "bookmark"
        }
    }

    private static func typeName(_ type: String) -> String {
        switch type {
        case "VIDEO": return "Video"
        case "IMAGE": return "Image"
        case "AUDIO": return "Audio"
        case "TEXT": return "Text"
        case "EFFECT": return "Effect"
        default: return "Clip"
        }
    }

    private func reload() { entries = ClipPresetLibrary.shared.list() }

    private func change(_ work: () throws -> Void) {
        do { try work() } catch { note = error.localizedDescription }
        reload()
    }

    private func importFiles(_ urls: [URL]) {
        for url in urls {
            let access = url.startAccessingSecurityScopedResource()
            defer { if access { url.stopAccessingSecurityScopedResource() } }
            change { try ClipPresetLibrary.shared.add(ClipPresetLibrary.read(url)) }
        }
        query = ""
    }
}

// MARK: - Between the clips and a preset

extension ClipPreset {
    /// "Save preset": what a preset of these clips is made from.
    static func sources(_ clips: [EditingView.Clip]) throws -> [Source] {
        try clips.map { clip in
            guard let json = try JSONSerialization.jsonObject(with: JSONEncoder().encode(clip)) as? [String: Any] else { throw Failure(text: "The preset could not be saved.") }
            let footage = clip.type == .video || clip.type == .audio ? clip.timeMap.sourceOffset(atLocal: Double(clip.duration)) : Double(clip.duration)
            return Source(clip: json, seconds: footage)
        }
    }

    /// The name offered for a preset of these clips: a text's words, or the file's name.
    static func suggestedName(_ clips: [EditingView.Clip]) -> String {
        guard let first = clips.first else { return "" }
        let words = first.type == .text ? (first.textContent ?? "").split(separator: "\n").first.map(String.init) ?? "" : ""
        let name = words.isEmpty ? ((first.clipName as NSString).lastPathComponent as NSString).deletingPathExtension : words
        return String(name.prefix(40)).trimmingCharacters(in: .whitespaces)
    }

    /// The preset's clips for a project, with a grey stand-in file in its Clips folder for each media file they played.
    func clips(forProject projectPath: String, frameRate: Int) throws -> [EditingView.Clip] {
        var files: [Media: String] = [:]
        let folder = ProjectLibrary.clipsDirectory(projectPath)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        for m in media {
            guard let standIn = Bundle.main.url(forResource: m.standIn.name, withExtension: m.standIn.ext)
                    ?? Bundle.main.url(forResource: m.standIn.name, withExtension: m.standIn.ext, subdirectory: "placeholders")
            else { throw Failure(text: "The preset could not be added.") }
            let name = ProjectLibrary.uniqueName(m.fileName(self.name), in: folder)
            try FileManager.default.copyItem(at: standIn, to: folder.appendingPathComponent(name))
            files[m] = name
        }
        let clips = try JSONDecoder().decode([EditingView.Clip].self, from: JSONSerialization.data(withJSONObject: place(files)))
        for c in clips { c.keyframes.reassignKeyframes(frameRate: frameRate) }       // saved at another frame rate
        return clips
    }

    func usesMissingFont(inProject projectPath: String) -> Bool {
        fontFiles.contains { !FileManager.default.fileExists(atPath: IOHelper.combinePath(projectPath, "Fonts", $0)) }
    }
}

/// The editor's side: the presets list, and the name asked for when clips are saved.
struct ClipPresetDialogs: ViewModifier {
    @Binding var showList: Bool
    /// The clips being saved (nil = none).
    @Binding var saving: [EditingView.Clip]?
    let canvas: () -> (width: Int, height: Int, frameRate: Int)
    @Binding var note: String?
    @Binding var toast: String?
    let onAdd: (ClipPreset, ClipPresetsView.Drop?) -> Void
    var onDrag: (ClipPreset?, CGPoint) -> Void = { _, _ in }
    var dropTarget: (CGPoint) -> ClipPresetsView.Drop? = { _ in nil }
    @State private var name = ""

    func body(content: Content) -> some View {
        content
            .background(Color.clear.sheet(isPresented: $showList) { ClipPresetsView(onAdd: onAdd, onDrag: onDrag, dropTarget: dropTarget) })
            .background(Color.clear.alert("Save as preset", isPresented: Binding(get: { saving != nil }, set: { if !$0 { saving = nil } }), presenting: saving) { clips in
                TextField("Preset name", text: $name)
                Button("Cancel", role: .cancel) { }
                Button("Save") { save(clips) }
            } message: { clips in
                Text(L(clips.contains { $0.type == .video || $0.type == .image || $0.type == .audio }
                       ? "The preset keeps everything about the clips except their media files." : "The preset keeps everything about the clips."))
            })
            .onChange(of: saving?.count) { _, count in
                if count != nil, let saving { name = ClipPreset.suggestedName(saving) }
            }
            .overlay(alignment: .top) {
                if let toast {
                    Text(verbatim: toast)
                        .font(.system(size: 13)).foregroundColor(.white).multilineTextAlignment(.center)
                        .padding(.horizontal, 14).padding(.vertical, 8)
                        .background(RoundedRectangle(cornerRadius: 14).fill(Color.black.opacity(0.85)))
                        .padding(.top, 60).padding(.horizontal, 24)
                        .allowsHitTesting(false)
                        .task(id: toast) {
                            try? await Task.sleep(nanoseconds: 3_500_000_000)
                            if !Task.isCancelled { self.toast = nil }
                        }
                }
            }
    }

    private func save(_ clips: [EditingView.Clip]) {
        do {
            let c = canvas()
            let entry = try ClipPresetLibrary.shared.add(ClipPreset.make(name: name, sources: ClipPreset.sources(clips), width: c.width, height: c.height, frameRate: c.frameRate))
            toast = Lf("Saved “%@” to Presets", entry.preset.name)
        } catch { note = error.localizedDescription }
    }
}

/// Makes the sheet it is in see-through, its own background and the dimming included, which SwiftUI can't. A touch that began in the
/// sheet goes on.
private struct SheetFade: UIViewRepresentable {
    let hidden: Bool

    func makeUIView(context: Context) -> UIView {
        let view = UIView()
        view.isUserInteractionEnabled = false
        return view
    }

    func updateUIView(_ view: UIView, context: Context) {
        let alpha: CGFloat = hidden ? 0 : 1
        var next: UIResponder? = view
        while let responder = next {
            if let controller = responder as? UIViewController, controller.presentingViewController != nil {
                guard let container = controller.presentationController?.containerView, container.alpha != alpha else { return }
                UIView.animate(withDuration: 0.15) { container.alpha = alpha }
                return
            }
            next = responder.next
        }
    }
}
