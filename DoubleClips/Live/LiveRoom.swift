import Foundation

/// Editing a project together with others, live, as a guest of somebody who hosts it on the local network (the phones' side of Desktop's
/// LiveSession; Android has the same class).
///
/// How it works: the project is a flat map (`LiveDoc`). It is compared with how it was after every edit; the difference is sent as one change.
/// So no feature needs to know about live editing. The host puts everybody's changes in one order and sends them to all; `confirmed` is that
/// shared map. What is on screen is always confirmed plus `pending` (my changes the host has not confirmed yet), so my own edits never jump
/// back. Undo takes back MY change only: an undo step is the reverse of the fields it changed.
///
/// The connection may drop (iOS suspends an app that is not on screen): changes made meanwhile wait in `pending`. Leaving keeps what is needed
/// to come back later (`fileName`), and what was edited in between is then sent as well.
@MainActor
final class LiveRoom {
    enum State { case connecting, waiting, live, reconnecting, ended }
    /// Why it ended.
    enum End { case left, hostLeft, restarted, noAccess, tooLarge, error }
    enum Trouble { case noFile, diskFull, noAccess, lost }

    struct Person: Identifiable, Equatable {
        let id: String, name: String
        let canEdit: Bool, me: Bool, host: Bool
    }

    /// The editor, as the session sees it.
    @MainActor protocol Screen: AnyObject {
        /// The project as its files would hold it now, every track and clip with its "uid".
        func timelineJSON() -> LiveMap
        func settingsJSON() -> LiveMap
        /// A finger is down: half a drag is not a change, and nothing may move under the finger.
        var busy: Bool { get }
        /// Makes the editor show this project. `changed` is what differs from what it showed.
        func show(_ project: LiveDoc.Project, clips: Set<String>, changed: LiveMap)
        /// The media the project uses, by name: the file on this phone, or nil when it is missing.
        func media() -> [String: URL?]
        /// Where missing media of this name goes; nil when the name makes no sense.
        func mediaTarget(_ name: String) -> URL?
        func mediaArrived(_ name: String)
        func mediaTrouble(_ name: String, _ what: Trouble)
        /// State, people or `canEdit` changed.
        func roomChanged()
        func ended(_ why: End)
        var playhead: Double { get }
        var selection: [String] { get }
    }

    /// In the project's folder: which hosted project this is a copy of, and how it was when we left.
    nonisolated static let fileName = "live.json"
    private static let maxChange = 600_000               // the host refuses messages over 1 MB
    private static let silence = 60.0                    // the host speaks at least every 20 s

    let link: LanLink
    private let folder: URL
    private weak var screen: Screen?

    private(set) var state = State.connecting
    private(set) var canEdit: Bool
    private(set) var people: [Person] = []
    private var myId = ""

    /// The shared map, as the host has it.
    private(set) var confirmed: LiveMap = [:]
    /// My changes the host has not confirmed, oldest first.
    private var pending: [(number: Int, set: LiveMap)] = []
    /// The editor's project as it was when last looked at.
    private var shadow: LiveMap = [:]
    /// confirmed + pending, as last put into the editor.
    private var shown: LiveMap = [:]
    private var nextNumber = 1

    private var line: LanLink.Line?
    private var generation = 0, retries = 0
    private var ready = false, needApply = false, dirty = false, applyPosted = false
    private var lastHeard = Date(), lastLook = Date()
    private var lastHere = Data()
    private var mediaBusy: Set<String> = [], mediaFailed: Set<String> = []
    private var mediaTail: Task<Void, Never>?
    private var ticker: Task<Void, Never>?

    private struct Change { var forward: LiveMap, back: LiveMap }
    /// What each undo step changed. The step is kept alive, so its identity stays its own.
    private var steps: [ObjectIdentifier: (step: AnyObject, change: Change)] = [:]
    /// My changes since the last undo step that went out before their step was recorded (typing in a sheet: the step comes when it closes).
    private var loose = Change(forward: [:], back: [:])

    init(link: LanLink, folder: URL, screen: Screen) {
        self.link = link
        self.folder = folder
        self.screen = screen
        canEdit = link.canEdit
    }

    var isOn: Bool { state != .ended }
    /// Nothing of mine is waiting and I see everything the others did (for tests).
    var isSettled: Bool { state == .live && ready && pending.isEmpty && !needApply }
    /// The host's project has been on screen.
    private var shared: Bool { !confirmed.isEmpty }

    // MARK: start / leave

    private nonisolated static func load(_ folder: URL) -> LiveMap? {
        (try? Data(contentsOf: folder.appendingPathComponent(fileName))).flatMap { LiveValue.parse($0)?.object }
    }

    private nonisolated static func save(_ folder: URL, _ o: LiveMap) throws {
        try LiveValue.object(o).data.write(to: folder.appendingPathComponent(fileName), options: .atomic)
    }

    /// The id of the hosted project that the project in `folder` is a copy of, or nil.
    nonisolated static func linkedId(_ folder: URL) -> String? { load(folder)?["id"]?.string }

    /// Marks a new, empty project as the copy of a hosted one.
    nonisolated static func link(_ folder: URL, to link: LanLink) throws { try save(folder, ["v": .number(1), "id": .string(link.id)]) }

    func start() {
        shadow = flat()
        shown = shadow
        if canEdit, let was = Self.load(folder), was["id"]?.string == link.id, let base = was["base"]?.object {
            // What I did while away, for a room that went on without me.
            var since = LiveDoc.diff(base, shadow)
            LiveDoc.completeObjects(&since, mine: shadow, shared: base)
            queue(Self.merge(was["unsent"]?.object ?? [:], since))
        }
        screen?.roomChanged()
        ticker = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(500))
                guard let self, self.isOn else { return }
                self.tick()
            }
        }
        connect()
    }

    /// Two changes as one. A clip the later one removes takes its fields out of the earlier one.
    private static func merge(_ a: LiveMap, _ b: LiveMap) -> LiveMap {
        let gone = Set(b.filter { $0.value.isNull && LiveDoc.isItem($0.key) }.keys)
        var out = gone.isEmpty ? a : a.filter { k, _ in LiveDoc.itemOf(k).map { !gone.contains($0) } ?? true }
        out.merge(b) { $1 }
        return out
    }

    /// Leaves the room. The project stays here as a copy that can join again.
    func leave() { end(.left) }

    private func end(_ why: End) {
        guard isOn else { return }
        if shared { applyIfNeeded(); capture() }              // what arrived together with the goodbye is not on screen yet
        remember()
        generation += 1
        line?.close()                                          // what is waiting goes out before the goodbye
        line = nil
        mediaTail?.cancel()
        ticker?.cancel()
        state = .ended
        people = []
        steps = [:]
        screen?.ended(why)
    }

    /// Writes down how things are, so that coming back (after the app was closed, too) sends only what I changed.
    func remember() { memo()?() }

    /// The same for a save that writes the timeline's file in the background: it must be written together with that file.
    func memo() -> (() -> Void)? {
        guard isOn, shared else { return nil }                 // nothing came yet: what is written from the last time still holds
        let o: LiveMap = ["v": .number(1), "id": .string(link.id), "base": .object(shadow), "unsent": .object(pending.reduce([:]) { Self.merge($0, $1.set) })]
        return { [folder] in try? Self.save(folder, o) }
    }

    /// The app is on screen again: iOS may have cut the connection without a word.
    func wake() {
        guard isOn, state != .connecting, line == nil || Date().timeIntervalSince(lastHeard) > 25 else { return }
        retries = 0
        drop()
    }

    // MARK: connection

    private func connect() {
        generation += 1
        let g = generation
        ready = false
        lastHeard = Date()
        link.openRoom(
            opened: { [weak self] l in if let self, g == self.generation { self.line = l } else { l.abort() } },
            text: { [weak self] m in if let self, g == self.generation { self.heard(m) } },
            gone: { [weak self] status in if let self, g == self.generation { self.lost(status) } })
    }

    private func lost(_ status: Int) {
        if status == 401 || status == 503 { end(.restarted); return }   // hosting ended or was started again: only the new code lets us in
        line = nil
        generation += 1
        ready = false
        people = []
        state = shared ? .reconnecting : .connecting
        screen?.roomChanged()
        let g = generation, wait = min(30, pow(2, Double(min(retries, 5)))) + .random(in: 0...0.5)
        retries += 1
        Task { [weak self] in
            try? await Task.sleep(for: .seconds(wait))
            if let self, g == self.generation { self.connect() }
        }
    }

    private func drop() { line?.abort(); lost(0) }

    private func heard(_ m: LiveMap) {
        lastHeard = Date()
        switch m["t"]?.string {
        case "welcome":
            myId = m["you"]?.string ?? ""
            setCanEdit(m["canEdit"]?.bool ?? false)
            if !shared { state = .waiting; screen?.roomChanged() }
        case "role": setCanEdit(m["canEdit"]?.bool ?? false)
        case "state": if let s = m["state"]?.object { gotState(s) }
        case "op":
            guard let set = m["set"]?.object else { return drop() }
            LiveDoc.apply(&confirmed, set)
            if m["from"]?.string == myId, let n = m["n"]?.number { pending.removeAll { Double($0.number) == n } }
            soon()
        case "peers":
            people = (m["peers"]?.list ?? []).compactMap { $0.object }.compactMap { p in
                guard let id = p["id"]?.string, let name = p["name"]?.string else { return nil }
                let shown = LanLink.clean(name, 40)
                return Person(id: id, name: shown.hasPrefix("@") ? shown : "@" + shown, canEdit: p["canEdit"]?.bool ?? false, me: id == myId, host: p["host"]?.bool ?? false)
            }
            screen?.roomChanged()
        case "error":
            switch m["code"]?.string {
            case "too_fast": drop()
            case "host_left": end(.hostLeft)
            case "no_access": end(.noAccess)
            case "too_large": end(.tooLarge)
            default: end(.error)
            }
        default: break
        }
    }

    private func setCanEdit(_ edit: Bool) {
        if canEdit && !edit { pending = [] }
        if canEdit != edit { canEdit = edit; screen?.roomChanged() }
        soon()
    }

    private func gotState(_ all: LiveMap) {
        confirmed = all
        retries = 0
        state = .live
        if !ready {
            ready = true
            if canEdit { for p in pending { sendChange(p.number, p.set) } }   // made while away
        }
        mediaBusy.subtract(mediaFailed)                        // what failed before the connection came back is tried again
        mediaFailed = []
        needApply = true
        applyIfNeeded()
        shareMedia()
        screen?.roomChanged()
    }

    /// Several changes that arrive together are drawn once.
    private func soon() {
        needApply = true
        guard !applyPosted else { return }
        applyPosted = true
        DispatchQueue.main.async { [weak self] in
            self?.applyPosted = false
            self?.applyIfNeeded()
        }
    }

    private func tick() {
        if line != nil, Date().timeIntervalSince(lastHeard) > Self.silence { drop(); return }
        if needApply { applyIfNeeded() }
        else if dirty || Date().timeIntervalSince(lastLook) > 3 { capture() }   // not every edit announces itself
        guard state == .live, people.count >= 2, let screen else { return }
        let e = JSONEncoder()
        e.outputFormatting = .sortedKeys
        let here = LiveValue.object(["t": .string("here"), "playhead": .number(screen.playhead), "sel": .array(screen.selection.prefix(50).map { .string($0) })])
        if let d = try? e.encode(here), d != lastHere { lastHere = d; line?.send(d) }
    }

    private func sendChange(_ number: Int, _ set: LiveMap) {
        line?.send(LiveValue.object(["t": .string("op"), "n": .number(Double(number)), "set": .object(set)]).data)
    }

    // MARK: my changes

    private func flat() -> LiveMap {
        guard let screen else { return shadow }
        return LiveDoc.flatten(timeline: screen.timelineJSON(), settings: screen.settingsJSON())
    }

    /// Something was probably edited (a step was carried out, the project was saved).
    func touched() { dirty = true }

    /// Compares the project with how it was and queues the difference; nil when nothing changed.
    /// `step`: an undo step was just carried out or is about to be taken back, which often happens before the finger counts as lifted.
    @discardableResult private func capture(step: Bool = false) -> Change? {
        guard shared, let screen, step || !screen.busy else { return nil }
        dirty = false
        lastLook = Date()
        let now = flat()
        var set = LiveDoc.diff(shadow, now).filter { $0.key.utf16.count <= 512 && !$0.key.unicodeScalars.contains { $0.properties.generalCategory == .control } }
        if set.isEmpty { return nil }
        if !canEdit {                                          // only watching: put it back
            shadow = now
            shown = now
            soon()
            return nil
        }
        LiveDoc.completeObjects(&set, mine: now, shared: shown)
        let change = Change(forward: set, back: LiveDoc.diff(now, shadow))
        shadow = now
        LiveDoc.apply(&shown, set)
        queue(set)
        shareMedia()
        loose.forward.merge(change.forward) { $1 }
        loose.back.merge(change.back) { old, _ in old }
        return change
    }

    private func queue(_ set: LiveMap) {
        var part: LiveMap = [:], chars = 0
        for k in set.keys.sorted(by: { $0.utf8.lexicographicallyPrecedes($1.utf8) }) {   // sorted, so a clip's own key is sent before its fields
            let size = k.utf8.count + set[k]!.data.count + 8
            if chars + size > Self.maxChange, !part.isEmpty { queuePart(part); part = [:]; chars = 0 }
            part[k] = set[k]
            chars += size
        }
        if !part.isEmpty { queuePart(part) }
    }

    private func queuePart(_ part: LiveMap) {
        pending.append((nextNumber, part))
        if ready { sendChange(nextNumber, part) }
        nextNumber += 1
    }

    // MARK: everybody's changes

    private func applyIfNeeded() {
        guard isOn, needApply, shared, let screen, !screen.busy else { return }   // the tick comes back to it when the finger is lifted
        capture()
        needApply = false
        var target = confirmed
        for p in pending { LiveDoc.apply(&target, p.set) }
        put(target)
        fetchMedia()
    }

    /// Makes the editor show `target`; only what differs is touched.
    private func put(_ target: LiveMap) {
        let changed = LiveDoc.diff(shown, target).filter { !$0.key.hasPrefix("m/") }
        shown = target
        if changed.isEmpty { return }
        screen?.show(LiveDoc.build(target), clips: LiveDoc.clipsOf(changed), changed: changed)
        shadow = flat()
    }

    // MARK: undo, only what I did

    /// An undo step was carried out (not undone or redone).
    func stepDone(_ step: AnyObject) {
        let before = loose, own = capture(step: true)
        loose = Change(forward: [:], back: [:])
        guard var c = own else {
            if !before.forward.isEmpty { steps[ObjectIdentifier(step)] = (step, before) }   // all of it was sent already
            return
        }
        // The rest of the same edit: earlier changes of the clips and tracks this step changed (not of those it added or removed).
        let items = Set(c.forward.keys.compactMap(LiveDoc.itemOf)).filter { c.forward[$0] == nil }
        for (k, v) in before.forward where c.forward[k] == nil && LiveDoc.itemOf(k).map(items.contains) == true { c.forward[k] = v }
        for (k, v) in before.back where LiveDoc.itemOf(k).map(items.contains) == true { c.back[k] = v }
        steps[ObjectIdentifier(step)] = (step, c)
    }

    /// Takes back what a step changed, or does it again.
    /// False when it is not known what the step changed: then the step itself has to do it.
    func replay(_ step: AnyObject, back: Bool) -> Bool {
        capture(step: true)
        guard canEdit else { return true }
        guard let c = steps[ObjectIdentifier(step)]?.change else { dirty = true; return false }
        let before = shown
        var target = shown
        LiveDoc.apply(&target, back ? c.back : c.forward)
        put(target)
        let sent = LiveDoc.diff(before, target)
        if !sent.isEmpty { queue(sent) }
        fetchMedia()
        return true
    }

    // MARK: media

    /// One transfer after the other.
    private func transfer(_ key: String, _ name: String, _ work: @escaping @MainActor () async throws -> Void) {
        let before = mediaTail
        mediaTail = Task { [weak self] in
            await before?.value
            guard !Task.isCancelled, self?.isOn == true else { return }
            do { try await work() }
            catch {
                guard let self, self.isOn else { return }
                self.mediaFailed.insert(key)
                let status: Int = if case LanError.refused(let s) = error { s } else { 0 }
                self.screen?.mediaTrouble(name, status == 404 ? .noFile : status == 507 ? .diskFull : status == 403 ? .noAccess : .lost)
            }
        }
    }

    /// Files the project uses that the host lacks.
    private func shareMedia() {
        guard ready, canEdit, let screen else { return }
        for (name, file) in screen.media() {
            let key = "m/" + name
            guard let file, confirmed[key] == nil, key.utf16.count <= 512, mediaBusy.insert(key).inserted else { continue }
            transfer(key, name) { [weak self, link] in
                let entry = LiveValue.object(try await link.upload(file))
                guard let self, self.isOn, self.canEdit else { return }
                LiveDoc.apply(&self.shown, [key: entry])
                self.queue([key: entry])
            }
        }
    }

    /// Files the others added that this phone lacks.
    private func fetchMedia() {
        guard let screen else { return }
        for (name, file) in screen.media() where file == nil {
            guard let entry = shown["m/" + name]?.object, let target = screen.mediaTarget(name) else { continue }
            let key = "get " + name + (entry["sha256"]?.string ?? "")
            guard mediaBusy.insert(key).inserted else { continue }
            transfer(key, name) { [weak self, link] in
                try await link.download(entry, to: target)
                if let self, self.isOn { self.screen?.mediaArrived(name) }
            }
        }
    }
}
