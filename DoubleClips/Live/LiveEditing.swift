import SwiftUI
import Combine

/// The editor's side of live editing on the local network: it turns the timeline into JSON and back for `LiveRoom`, and shows who is there.
/// Every editor has one; it does something only when the project was opened by joining ("Join on this network" on the Home tab).
@MainActor
final class LiveEditing: ObservableObject, LiveRoom.Screen, CommandJournal {
    /// Joined on the Home tab, waiting for its editor to open: by project folder.
    private static var joined: [String: LanLink] = [:]
    static func joined(_ projectPath: String, _ link: LanLink) { joined[projectPath] = link }

    /// What the session needs from the editor.
    struct Editor {
        let projectPath: String
        let timeline: EditingView.Timeline
        let engine: EditingView.EditingPlayer
        let commands: CommandManager
        let selection: () -> Set<UUID>
        /// Others changed the timeline: save soon, and let go of what is gone.
        let changed: () -> Void
        /// Build the preview again.
        let rebuild: () -> Void
        let save: () -> Void
    }

    @Published private(set) var room: LiveRoom?
    @Published var endedNote: String?
    @Published var notice: String?
    private var editor: Editor?
    private var fingers: FingerWatch?
    private var refresh: Task<Void, Never>?, rebuildWanted = false

    var isOn: Bool { room != nil }

    func startIfJoined(_ editor: Editor) {
        guard room == nil, let link = Self.joined.removeValue(forKey: editor.projectPath) else { return }
        self.editor = editor
        let room = LiveRoom(link: link, folder: URL(fileURLWithPath: editor.projectPath), screen: self)
        self.room = room
        fingers = FingerWatch { [weak room] in room?.touched() }
        editor.commands.clearHistory()                         // older undo steps hold objects that others may replace
        editor.commands.journal = self
        room.start()
    }

    func leave() { room?.leave() }
    func wake() { room?.wake() }
    /// Writes down what is needed to come back; call the result when the timeline's file is written.
    func memo() -> (() -> Void)? { ensureIds(); return room?.memo() }

    // MARK: undo

    func stepDone(_ command: EditCommand) { room?.stepDone(command) }
    func replay(_ command: EditCommand, back: Bool) -> Bool { room?.replay(command, back: back) ?? false }

    // MARK: the project as JSON

    /// Who had which id first: a copy of a clip (split, clone, paste) carries the original's id along and needs its own.
    private let owners = NSMapTable<AnyObject, NSString>.weakToStrongObjects()

    private static func uid(_ keys: LiveMap) -> String? {
        guard let uid = keys["uid"]?.string, !uid.isEmpty, !uid.contains("/") else { return nil }
        return uid
    }

    private func setUid(_ t: EditingView.Track, _ uid: String) { t.unknownKeys["uid"] = .string(uid); owners.setObject(uid as NSString, forKey: t) }
    private func setUid(_ c: EditingView.Clip, _ uid: String) { c.unknownKeys["uid"] = .string(uid); owners.setObject(uid as NSString, forKey: c) }

    private func ensureIds() {
        guard room != nil, let timeline = editor?.timeline else { return }
        var taken: Set<String> = [], rest: [(LiveMap, (String) -> Void)] = []
        func look(_ o: AnyObject, _ keys: LiveMap, _ set: @escaping (String) -> Void) {
            if let uid = Self.uid(keys), owners.object(forKey: o) as String? == uid, taken.insert(uid).inserted { return }
            rest.append((keys, set))
        }
        for t in timeline.tracks {
            look(t, t.unknownKeys) { self.setUid(t, $0) }
            for c in t.clips { look(c, c.unknownKeys) { self.setUid(c, $0) } }
        }
        for (keys, set) in rest {
            var uid = Self.uid(keys) ?? ""
            while uid.isEmpty || !taken.insert(uid).inserted { uid = String((0..<8).map { _ in "abcdefghijklmnopqrstuvwxyz0123456789".randomElement()! }) }
            set(uid)
        }
    }

    private static func json<T: Encodable>(_ v: T) -> LiveMap { (try? JSONEncoder().encode(v)).flatMap { LiveValue.parse($0)?.object } ?? [:] }

    func timelineJSON() -> LiveMap {
        ensureIds()
        return editor.map { Self.json($0.timeline) } ?? [:]
    }

    func settingsJSON() -> LiveMap { editor.map { Self.json($0.engine.settings) } ?? [:] }

    /// A clip from its JSON; nil when this app can't make one of it.
    private static func read(_ json: LiveMap) -> EditingView.Clip? {
        guard let c = try? JSONDecoder().decode(EditingView.Clip.self, from: LiveValue.object(json).data), c.startTime.isFinite, c.duration.isFinite else { return nil }
        return c
    }

    func show(_ project: LiveDoc.Project, clips: Set<String>, changed: LiveMap) {
        guard let editor else { return }
        ensureIds()
        let timeline = editor.timeline
        var clipsNow: [String: EditingView.Clip] = [:], tracksNow: [String: EditingView.Track] = [:]
        for t in timeline.tracks {
            if let uid = Self.uid(t.unknownKeys) { tracksNow[uid] = t }
            for c in t.clips { if let uid = Self.uid(c.unknownKeys) { clipsNow[uid] = c } }
        }
        var tracks: [EditingView.Track] = []
        for td in project.tracks {
            let t = tracksNow[td.uid] ?? EditingView.Track()
            if tracksNow[td.uid] == nil { setUid(t, td.uid) }
            if t.muted != td.muted { t.muted = td.muted }
            var row: [EditingView.Clip] = []
            for json in td.clips {
                guard let uid = json["uid"]?.string else { continue }
                var c = clipsNow[uid]
                if c == nil || clips.contains(uid) {
                    if let read = Self.read(json) {
                        if let mine = c {                      // written into the clip that the selection and the open panels hold
                            let copy = mine.isReverse == read.isReverse && mine.clipName == read.clipName ? mine.reversedCopy : nil
                            mine.take(read)
                            mine.reversedCopy = copy
                        } else { read.reversedCopy = nil; c = read }
                    }
                    guard let c else { continue }              // left out here only; the others keep it
                    setUid(c, uid)
                }
                if let c { row.append(c) }
            }
            if t.clips.map(ObjectIdentifier.init) != row.map(ObjectIdentifier.init) { t.clips = row }
            tracks.append(t)
        }
        if timeline.tracks.map(ObjectIdentifier.init) != tracks.map(ObjectIdentifier.init) { timeline.tracks = tracks }
        takeSettings(project.settings)
        timeline.prepareAfterLoad()
        _ = timeline.snapClipsToFrames(frameRate: max(1, editor.engine.settings.frameRate))   // as the editor does itself: not a change of mine
        timeline.objectWillChange.send()
        editor.changed()
        refreshPreview(rebuild: !Self.onlyLooks(changed))
    }

    /// Only where clips are on the canvas changed: the preview reads that anew for every frame.
    private static func onlyLooks(_ changed: LiveMap) -> Bool {
        changed.keys.allSatisfy { k in
            guard k.hasPrefix("c/"), let slash = k.dropFirst(2).firstIndex(of: "/") else { return false }
            let f = k[k.index(after: slash)...]
            return f.hasPrefix("videoProperties.value") && !f.hasSuffix("Speed") && !f.hasSuffix("Volume")
        }
    }

    /// The video settings of the project; this phone's own choices stay, and so does anything that makes no sense.
    private func takeSettings(_ from: LiveMap) {
        guard let editor else { return }
        let now = editor.engine.settings
        var all = Self.json(now)
        func read(_ o: LiveMap) -> EditingView.VideoSettings? { try? JSONDecoder().decode(EditingView.VideoSettings.self, from: LiveValue.object(o).data) }
        for (k, v) in from where all[k] != nil && all[k] != v { var next = all; next[k] = v; if read(next) != nil { all = next } }
        guard let n = read(all) else { return }
        var s = now
        if 16...16384 ~= n.videoWidth, 16...16384 ~= n.videoHeight { s.videoWidth = n.videoWidth; s.videoHeight = n.videoHeight }
        if 1...480 ~= n.frameRate { s.frameRate = n.frameRate }
        if 0...63 ~= n.crf { s.crf = n.crf }
        if 1...2000 ~= n.bitrate { s.bitrate = n.bitrate }
        if n.preset.range(of: "^[a-z]{1,20}$", options: .regularExpression) != nil { s.preset = n.preset }
        if n.tune.range(of: "^[a-z]{1,20}$", options: .regularExpression) != nil { s.tune = n.tune }
        s.isStretchToFull = n.isStretchToFull
        guard Self.json(s) != Self.json(now) else { return }
        editor.engine.settings = s
        s.persistProjectEdits(projectPath: editor.projectPath)   // the preview is built from the file
    }

    /// Building the preview again is heavy: once for a burst of changes, and never under a running playback or a finger.
    private func refreshPreview(rebuild: Bool) {
        rebuildWanted = rebuildWanted || rebuild
        guard refresh == nil else { return }
        refresh = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(rebuild ? 400 : 30))
            while let self, let editor = self.editor, editor.engine.isPlaying || self.busy { try? await Task.sleep(for: .milliseconds(400)) }
            guard let self, let editor = self.editor else { return }
            self.refresh = nil
            if self.rebuildWanted {
                self.rebuildWanted = false
                editor.rebuild()
                // Reversed and converted copies are made on this phone, once the footage is here.
                if self.media().values.allSatisfy({ $0 != nil }) { EditingView.ReverseManager.shared.syncAll(); ConvertManager.shared.syncAll() }
            } else { editor.engine.refreshFrame() }
        }
    }

    // MARK: the rest of the screen

    var busy: Bool { fingers?.down ?? false }
    var playhead: Double { editor?.engine.currentTime ?? 0 }

    var selection: [String] {
        guard let editor else { return [] }
        let ids = editor.selection()
        return editor.timeline.tracks.flatMap(\.clips).filter { ids.contains($0.id) }.compactMap { Self.uid($0.unknownKeys) }
    }

    func media() -> [String: URL?] {
        guard let editor else { return [:] }
        var out: [String: URL?] = [:]
        for c in editor.timeline.tracks.flatMap(\.clips) where [.video, .audio, .image].contains(c.type) && !c.clipName.isEmpty && out[c.clipName] == nil {
            let url = ProjectLibrary.mediaURL(editor.projectPath, c.clipName)
            out.updateValue(FileManager.default.fileExists(atPath: url.path) ? url : nil, forKey: c.clipName)
        }
        return out
    }

    func mediaTarget(_ name: String) -> URL? {
        guard let editor else { return nil }
        let clips = URL(fileURLWithPath: editor.projectPath).appendingPathComponent(Constants.DEFAULT_CLIP_DIRECTORY).standardizedFileURL
        let file = clips.appendingPathComponent(name).standardizedFileURL
        return file.path.hasPrefix(clips.path + "/") ? file : nil   // a name from another device is not trusted
    }

    func mediaArrived(_ name: String) {
        NotificationCenter.default.post(name: ClipMediaCache.arrived, object: name)
        editor?.timeline.objectWillChange.send()
        for c in editor?.timeline.tracks.flatMap(\.clips) ?? [] where c.clipName == name { c.objectWillChange.send() }
        refreshPreview(rebuild: true)
    }

    func mediaTrouble(_ name: String, _ what: LiveRoom.Trouble) {
        let n = LanLink.clean(name, 60)
        switch what {
        case .noFile: notice = Lf("The host does not have %@.", n)
        case .diskFull: notice = Lf("The host's disk is full: %@ was not sent.", n)
        case .noAccess: notice = Lf("%@ was not sent: you can watch this project but not change it.", n)
        case .lost: notice = Lf("%@ could not be transferred. It is tried again when the connection is back.", n)
        }
    }

    func roomChanged() { objectWillChange.send() }

    func ended(_ why: LiveRoom.End) {
        guard let editor else { return }
        editor.commands.journal = nil
        editor.commands.clearHistory()
        fingers = nil
        room = nil
        editor.save()
        switch why {
        case .left: return
        case .hostLeft: endedNote = L("The host stopped hosting.")
        case .restarted: endedNote = L("Hosting ended or was started again. To come back, join with the code the host sees now.")
        case .noAccess: endedNote = L("The host removed you from the project.")
        case .tooLarge: endedNote = L("This project is too large for live editing.")
        case .error: endedNote = L("The host did not accept a change.")
        }
    }

    var status: String {
        guard let room else { return "" }
        switch room.state {
        case .live: return Lf(room.canEdit ? "Editing live with %@." : "You can watch this project of %@ but not change it.", room.link.host)
        case .waiting: return L("Waiting for the host's project…")
        case .reconnecting: return L("Connection lost. You can keep editing; your changes are sent when it is back.")
        default: return L("Connecting to the host…")
        }
    }
}

/// Knows whether a finger is on the screen. It only watches: touches reach everything else as before.
@MainActor
private final class FingerWatch {
    private final class Watcher: UIGestureRecognizer, UIGestureRecognizerDelegate {
        var count = 0 { didSet { if (count == 0) != (oldValue == 0) { turned?(count > 0) } } }
        var turned: ((Bool) -> Void)?
        override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent) { count += touches.count }
        override func touchesEnded(_ touches: Set<UITouch>, with event: UIEvent) { lifted(touches.count) }
        override func touchesCancelled(_ touches: Set<UITouch>, with event: UIEvent) { lifted(touches.count) }
        private func lifted(_ n: Int) { count = max(0, count - n); if count == 0 { state = .failed } }
        override func reset() { super.reset(); count = 0 }
        override func canBePrevented(by other: UIGestureRecognizer) -> Bool { false }
        override func canPrevent(_ other: UIGestureRecognizer) -> Bool { false }
        func gestureRecognizer(_ g: UIGestureRecognizer, shouldRecognizeSimultaneouslyWith other: UIGestureRecognizer) -> Bool { true }
    }

    private(set) var down = false
    private let watcher = Watcher()

    init(lifted: @escaping () -> Void) {
        watcher.cancelsTouchesInView = false
        watcher.delaysTouchesEnded = false
        watcher.delegate = watcher
        watcher.turned = { [weak self] touching in
            if touching { self?.down = true; return }
            // A little later: the gesture that just ended first puts its undo step in place.
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) {
                guard let self, self.watcher.count == 0 else { return }
                self.down = false
                lifted()
            }
        }
        let windows = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.flatMap(\.windows)
        (windows.first { $0.isKeyWindow } ?? windows.first)?.addGestureRecognizer(watcher)
    }

    deinit { let w = watcher; Task { @MainActor in w.view?.removeGestureRecognizer(w) } }
}

// MARK: - Who is there

/// "Live · 3" in the editor's top bar.
struct LiveChip: View {
    @ObservedObject var live: LiveEditing
    @State private var open = false

    var body: some View {
        if let room = live.room {
            Button { open = true } label: {
                Text(verbatim: room.state == .live ? Lf("Live · %lld", max(1, room.people.count)) : L("Connecting…"))
                    .font(.system(size: 12, weight: .bold))
                    .foregroundColor(.white)
                    .lineLimit(1)
                    .fixedSize()
                    .padding(.horizontal, 10)
                    .frame(height: 28)
                    .background(Capsule().fill(Color(hex: room.state == .live ? "#1B873F" : "#B26A00")))
            }
            .accessibilityHint(Text(verbatim: live.status))
            .sheet(isPresented: $open) { LivePeople(live: live, room: room).presentationDetents([.medium, .large]) }
        }
    }
}

private struct LivePeople: View {
    @ObservedObject var live: LiveEditing
    let room: LiveRoom
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            List {
                Section { Text(verbatim: live.status) }
                Section {
                    ForEach(room.people) { p in
                        HStack {
                            Text(verbatim: p.name).lineLimit(1)
                            Spacer()
                            Text(verbatim: p.me ? L("you") : p.host ? L("host") : p.canEdit ? "" : L("watching")).foregroundColor(.secondary)
                        }
                    }
                }
                Section { Button(L("Leave"), role: .destructive) { dismiss(); live.leave() } } footer: { Text(L("The project stays on this phone as your own copy.")) }
            }
            .navigationTitle(Text(verbatim: room.link.project))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .confirmationAction) { Button(L("Close")) { dismiss() } } }
        }
        .onChange(of: live.isOn) { _, on in if !on { dismiss() } }
    }
}

/// What live editing tells the person while the editor is open.
struct LiveMessages: ViewModifier {
    @ObservedObject var live: LiveEditing

    func body(content: Content) -> some View {
        content
            .alert(L("Live editing ended"), isPresented: Binding(get: { live.endedNote != nil }, set: { if !$0 { live.endedNote = nil } })) {
                Button("OK", role: .cancel) { }
            } message: { Text(verbatim: (live.endedNote ?? "") + "\n\n" + L("The project stays on this phone as your own copy.")) }
            .overlay(alignment: .top) {
                if let notice = live.notice {
                    Text(verbatim: notice)
                        .font(.system(size: 13, weight: .medium)).foregroundColor(.white).multilineTextAlignment(.center)
                        .padding(12).background(RoundedRectangle(cornerRadius: 10).fill(Color(hex: "#333333")))
                        .padding(.horizontal, 20).padding(.top, 110)
                        .onTapGesture { live.notice = nil }
                        .task(id: notice) { try? await Task.sleep(for: .seconds(5)); if !Task.isCancelled { live.notice = nil } }
                }
            }
    }
}
