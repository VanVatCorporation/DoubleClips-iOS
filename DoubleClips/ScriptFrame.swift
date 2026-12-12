import Foundation

// Advanced editing (experimental): RENDER scripts. A Script clip holds a Script (Script.swift); while a frame is being computed every
// Script clip under the playhead runs, in track order, and the values it writes are kept in a throw-away table for that frame only.
// The compositor applies that table where it resolves each layer's properties, so preview and export agree and the project itself is
// never edited. A port of ScriptFrame.java (Desktop/Android): same registry, same names, same rules.
//
// The render thread must not touch the (main-thread) Clip objects, so the timeline is copied into a value-type Snapshot when the
// composition is built, like RenderLayer does.

enum ScriptFrame {
    /// Names a script sees besides the objects.
    static let names: Set<String> = ["time", "frame", "duration", "progress", "fps", "this", "timeline"]

    /// The clip properties a render script may read and write: registry name -> value type (the same names as Desktop/Android).
    static let properties: [String: EditingView.VideoProperties.ValueType] = [
        "posX": .posX, "posY": .posY, "rot": .rot, "scaleX": .scaleX, "scaleY": .scaleY, "pivotX": .pivotX, "pivotY": .pivotY,
        "opacity": .opacity, "hue": .hue, "saturation": .saturation, "brightness": .brightness, "temperature": .temperature,
    ]

    typealias Overrides = [UUID: [EditingView.VideoProperties.ValueType: Float]]

    // MARK: Snapshot

    struct ClipInfo {
        let id: UUID
        let name: String
        let type: String            // lower case: video, audio, image, text, effect, transition, scene_3d
        let track: Int
        let start: Float
        let duration: Float
        let text: String
        let base: EditingView.VideoProperties
        let keyframes: EditingView.AnimatedProperty
        let formulas: [String: String]?
    }

    struct ScriptInfo {
        let id: UUID
        let name: String
        let track: Int
        let start: Float
        let duration: Float
        let source: String
    }

    struct Snapshot {
        var tracks: [[ClipInfo]]    // drawable clips by track, in track order; Script clips are not in here
        var scripts: [ScriptInfo]   // Script clips in track order
        var duration: Float

        /// nil when the timeline has no Script clip with a script (nothing to run).
        static func make(from timeline: EditingView.Timeline) -> Snapshot? {
            var tracks: [[ClipInfo]] = []
            var scripts: [ScriptInfo] = []
            for track in timeline.tracks.sorted(by: { $0.timelineIndex < $1.timelineIndex }) {
                var infos: [ClipInfo] = []
                for c in track.clips {
                    if c.type == .script {
                        if let s = c.scriptSource, !s.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                            scripts.append(ScriptInfo(id: c.id, name: c.clipName, track: c.trackIndex, start: c.startTime, duration: c.duration, source: s))
                        }
                        continue
                    }
                    infos.append(ClipInfo(id: c.id, name: c.clipName, type: c.type.rawValue.lowercased(), track: c.trackIndex,
                                          start: c.startTime, duration: c.duration, text: c.textContent ?? "",
                                          base: c.videoProperties, keyframes: c.keyframes, formulas: c.formulas))
                }
                tracks.append(infos)
            }
            if scripts.isEmpty { return nil }
            return Snapshot(tracks: tracks, scripts: scripts, duration: timeline.duration)
        }
    }

    // MARK: Errors and compiled scripts

    private static let lock = NSLock()
    private static var _errors: [UUID: String] = [:]
    private static var cache: [String: Script] = [:]

    /// The last error of each Script clip (cleared when it runs fine), for the editor to show.
    static var errors: [UUID: String] {
        lock.lock(); defer { lock.unlock() }
        return _errors
    }

    private static func setError(_ id: UUID, _ message: String?) {
        lock.lock(); defer { lock.unlock() }
        _errors[id] = message
    }

    private static func compiled(_ source: String) throws -> Script {
        lock.lock()
        if let s = cache[source] { lock.unlock(); return s }
        lock.unlock()
        let s = try Script.compile(source)
        lock.lock()
        if cache.count >= 64 { cache.removeAll() }
        cache[source] = s
        lock.unlock()
        return s
    }

    /// Checks a script against the registry without a project: syntax and unknown names. nil when fine, else the message.
    static func check(_ source: String) -> String? {
        do {
            let s = try Script.compile(source)
            let unknown = s.unknownNames(names)
            if let first = unknown.first { return "Unknown name '\(first)'. Use time, frame, duration, progress, fps, this or timeline." }
            return nil
        } catch { return "\(error)" }
    }

    // MARK: Running

    /// Runs every Script clip under t, in track order, and returns what they wrote (empty when Advanced editing is off).
    /// A script that fails writes nothing at all (all or nothing); its error goes to `errors`.
    static func overrides(_ snapshot: Snapshot, at t: Float) -> Overrides {
        guard Formulas.enabled else { return [:] }
        let run = Run(snapshot, t)
        for s in snapshot.scripts where t >= s.start && t < s.start + s.duration { run.runOne(s) }
        return run.committed
    }

    /// Runs one script at t and returns its error, or nil. Nothing is kept (a script never writes to the project).
    static func dryRun(_ snapshot: Snapshot, scriptID: UUID, source: String, start: Float, duration: Float, at t: Float) -> String? {
        let run = Run(snapshot, t)
        run.runOne(ScriptInfo(id: scriptID, name: "Script", track: 0, start: start, duration: duration, source: source))
        return errors[scriptID]
    }

    private static func err(_ m: String) -> ExprError { ExprError(m) }

    private static func number(_ a: [ExprValue], _ i: Int, _ fn: String) throws -> Double {
        if i < a.count, case .number(let d) = a[i] { return d }
        throw err("\(fn)() needs a number.")
    }

    fileprivate final class Run {
        let snapshot: Snapshot
        let t: Float
        var committed: Overrides = [:]
        var pending: Overrides?
        var clipHosts: [UUID: ClipHost] = [:]
        var trackHosts: [Int: TrackHost] = [:]
        var timelineHost: TimelineHost?

        init(_ snapshot: Snapshot, _ t: Float) { self.snapshot = snapshot; self.t = t }

        func override(_ id: UUID, _ type: EditingView.VideoProperties.ValueType) -> Float? {
            if let v = pending?[id]?[type] { return v }
            return committed[id]?[type]
        }

        func clipHost(_ info: ClipInfo) -> ClipHost {
            if let h = clipHosts[info.id] { return h }
            let h = ClipHost(self, info); clipHosts[info.id] = h; return h
        }

        func trackHost(_ i: Int) -> TrackHost {
            if let h = trackHosts[i] { return h }
            let h = TrackHost(self, i); trackHosts[i] = h; return h
        }

        func timelineHostObject() -> TimelineHost {
            if let h = timelineHost { return h }
            let h = TimelineHost(self); timelineHost = h; return h
        }

        func runOne(_ s: ScriptInfo) {
            pending = [:]
            defer { pending = nil }
            do {
                let script = try ScriptFrame.compiled(s.source)
                let fps = Double(max(1, Formulas.fps))
                let local = Double(max(0, t - s.start)), dur = Double(s.duration)
                var vars: [String: ExprValue] = [:]
                vars["time"] = .number(local)
                vars["frame"] = .number((local * fps).rounded())
                vars["duration"] = .number(dur)
                vars["progress"] = .number(dur > 0 ? max(0, min(1, local / dur)) : 0)
                vars["fps"] = .number(fps)
                vars["this"] = .object(ScriptSelfHost(self, s))
                vars["timeline"] = .object(timelineHostObject())
                try script.run(vars)
                for (id, m) in pending ?? [:] {
                    var cur = committed[id] ?? [:]
                    for (k, v) in m { cur[k] = v }
                    committed[id] = cur
                }
                ScriptFrame.setError(s.id, nil)
            } catch {
                ScriptFrame.setError(s.id, "\(error)")
            }
        }
    }

    // MARK: The property registry: objects a script can reach

    fileprivate static let onlyListed = "Only the listed properties of a clip can be changed."

    fileprivate final class TimelineHost: ExprHost {
        unowned let run: Run
        init(_ run: Run) { self.run = run }
        var hostType: String { "timeline" }
        func get(_ name: String) throws -> ExprValue {
            switch name {
            case "time": return .number(Double(run.t))
            case "duration": return .number(Double(run.snapshot.duration))
            case "trackCount": return .number(Double(run.snapshot.tracks.count))
            default: throw ScriptFrame.err("timeline has no property '\(name)'.")
            }
        }
        func set(_ name: String, _ value: ExprValue) throws { throw ScriptFrame.err(ScriptFrame.onlyListed) }
        func call(_ name: String, _ args: [ExprValue]) throws -> ExprValue {
            if name == "track" {
                let i = Int((try ScriptFrame.number(args, 0, "track")).rounded(.down))
                if i < 0 || i >= run.snapshot.tracks.count {
                    throw ScriptFrame.err("There is no track \(i) (tracks count from 0, there are \(run.snapshot.tracks.count)).")
                }
                return .object(run.trackHost(i))
            }
            if name == "clipNamed" {
                guard args.count == 1, case .string(let n) = args[0] else { throw ScriptFrame.err("clipNamed() needs a name.") }
                for track in run.snapshot.tracks { for c in track where c.name == n { return .object(run.clipHost(c)) } }
                return .none
            }
            throw ScriptFrame.err("timeline has no method '\(name)'.")
        }
    }

    fileprivate final class TrackHost: ExprHost {
        unowned let run: Run
        let index: Int
        init(_ run: Run, _ index: Int) { self.run = run; self.index = index }
        var hostType: String { "track" }
        private var clips: [ClipInfo] { run.snapshot.tracks[index] }
        func get(_ name: String) throws -> ExprValue {
            switch name {
            case "index": return .number(Double(index))
            case "count": return .number(Double(clips.count))
            default: throw ScriptFrame.err("track has no property '\(name)'.")
            }
        }
        func set(_ name: String, _ value: ExprValue) throws { throw ScriptFrame.err(ScriptFrame.onlyListed) }
        func call(_ name: String, _ args: [ExprValue]) throws -> ExprValue {
            if name == "clipAt" {
                let t = Float(try ScriptFrame.number(args, 0, "clipAt"))
                for c in clips where t >= c.start && t < c.start + c.duration { return .object(run.clipHost(c)) }
                return .none
            }
            if name == "clip" {
                let i = Int((try ScriptFrame.number(args, 0, "clip")).rounded(.down))
                let sorted = clips.sorted { $0.start < $1.start }
                if i < 0 || i >= sorted.count {
                    throw ScriptFrame.err("There is no clip \(i) on this track (clips count from 0, there are \(sorted.count)).")
                }
                return .object(run.clipHost(sorted[i]))
            }
            throw ScriptFrame.err("track has no method '\(name)'.")
        }
    }

    fileprivate static let readOnlyNames: Set<String> = ["name", "start", "duration", "end", "track", "type", "localTime", "progress", "text"]

    fileprivate final class ClipHost: ExprHost {
        unowned let run: Run
        let info: ClipInfo
        init(_ run: Run, _ info: ClipInfo) { self.run = run; self.info = info }
        var hostType: String { "clip" }
        func get(_ name: String) throws -> ExprValue {
            let t = run.t
            switch name {
            case "name": return .string(info.name)
            case "start": return .number(Double(info.start))
            case "duration": return .number(Double(info.duration))
            case "end": return .number(Double(info.start + info.duration))
            case "track": return .number(Double(info.track))
            case "type": return .string(info.type)
            case "localTime": return .number(Double(t - info.start))
            case "progress": return .number(info.duration > 0 ? Double(max(0, min(1, (t - info.start) / info.duration))) : 0)
            case "text": return .string(info.text)
            default: break
            }
            guard let vt = ScriptFrame.properties[name] else { throw ScriptFrame.err("clip has no property '\(name)'.") }
            if let o = run.override(info.id, vt) { return .number(Double(o)) }
            let plain = info.keyframes.value(for: vt, base: info.base, clipStartTime: info.start, at: t)
            let v = info.formulas == nil ? plain
                : Formulas.number(info.formulas, key: vt.formulaKey, startTime: info.start, duration: info.duration, at: t, plain: plain)
            return .number(Double(v))
        }
        func set(_ name: String, _ value: ExprValue) throws {
            guard let vt = ScriptFrame.properties[name] else {
                if ScriptFrame.readOnlyNames.contains(name) { throw ScriptFrame.err("'\(name)' is read-only.") }
                throw ScriptFrame.err("clip has no property '\(name)'.")
            }
            guard case .number(let d) = value else { throw ScriptFrame.err("\(name) must be a number.") }
            if d.isNaN || d.isInfinite { throw ScriptFrame.err("\(name) must be a finite number.") }
            guard run.pending != nil else { throw ScriptFrame.err("Nothing can be changed here.") }
            var m = run.pending?[info.id] ?? [:]
            m[vt] = Float(d)
            run.pending?[info.id] = m
        }
        func call(_ name: String, _ args: [ExprValue]) throws -> ExprValue { throw ScriptFrame.err("clip has no method '\(name)'.") }
    }

    /// `this`: the Script clip itself. It has no media properties; it can be read for its timing only.
    fileprivate final class ScriptSelfHost: ExprHost {
        unowned let run: Run
        let info: ScriptInfo
        init(_ run: Run, _ info: ScriptInfo) { self.run = run; self.info = info }
        var hostType: String { "script clip" }
        func get(_ name: String) throws -> ExprValue {
            let t = run.t
            switch name {
            case "name": return .string(info.name)
            case "start": return .number(Double(info.start))
            case "duration": return .number(Double(info.duration))
            case "end": return .number(Double(info.start + info.duration))
            case "track": return .number(Double(info.track))
            case "type": return .string("script")
            case "localTime": return .number(Double(t - info.start))
            case "progress": return .number(info.duration > 0 ? Double(max(0, min(1, (t - info.start) / info.duration))) : 0)
            case "text": return .string("")
            default:
                if ScriptFrame.readOnlyNames.contains(name) { throw ScriptFrame.err("'\(name)' is read-only.") }
                throw ScriptFrame.err("script clip has no property '\(name)'.")
            }
        }
        func set(_ name: String, _ value: ExprValue) throws {
            if ScriptFrame.readOnlyNames.contains(name) { throw ScriptFrame.err("'\(name)' is read-only.") }
            throw ScriptFrame.err("script clip has no property '\(name)'.")
        }
        func call(_ name: String, _ args: [ExprValue]) throws -> ExprValue { throw ScriptFrame.err("script clip has no method '\(name)'.") }
    }
}
