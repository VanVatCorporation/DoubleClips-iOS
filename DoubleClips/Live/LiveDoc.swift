import Foundation

// MARK: - Live editing: the project as a flat map
//
// The form live editing sends around, the same as Desktop's and Android's LiveDoc: `c/<clip>` and `t/<track>` say that a clip / track exists,
// `c/<clip>/@track` where it sits, `c/<clip>/videoProperties.valuePosX` one field of it, `t/<track>/order` and `/muted`, `s/<field>` a video
// setting, `m/<clip name>` a media file's entry on the host. A change is a set of keys (.null = remove). Lists (keyframes, masks) are one value.

typealias LiveValue = EditingView.JSONValue
typealias LiveMap = [String: LiveValue]

nonisolated extension EditingView.JSONValue {
    /// JSONSerialization is much faster than decoding this enum case by case: a whole project goes through here.
    static func parse(_ data: Data) -> LiveValue? {
        (try? JSONSerialization.jsonObject(with: data, options: .fragmentsAllowed)).map(from)
    }

    private static func from(_ any: Any) -> LiveValue {
        switch any {
        case let v as NSNumber: return CFGetTypeID(v) == CFBooleanGetTypeID() ? .bool(v.boolValue) : .number(v.doubleValue)
        case let v as String: return .string(v)
        case let v as [Any]: return .array(v.map(from))
        case let v as [String: Any]: return .object(v.mapValues(from))
        default: return .null
        }
    }

    var data: Data { (try? JSONEncoder().encode(self)) ?? Data("null".utf8) }
    var text: String { String(decoding: data, as: UTF8.self) }
    var object: LiveMap? { if case .object(let v) = self { return v } else { return nil } }
    var list: [LiveValue]? { if case .array(let v) = self { return v } else { return nil } }
    var string: String? { if case .string(let v) = self { return v } else { return nil } }
    var number: Double? { if case .number(let v) = self { return v } else { return nil } }
    var bool: Bool? { if case .bool(let v) = self { return v } else { return nil } }
    var isNull: Bool { self == .null }
}

nonisolated enum LiveDoc {
    /// What belongs to this phone or computer, not to the project: never sent, never taken over.
    static let localSettings: Set<String> = ["useHardwareAccel", "clipCap", "renderEngine", "renderEngineChosen", "exportFormat", "exportGifSize", "legacyPreview", "proxyPreview", "noProxyPreview", "noSnapGuides"]
    /// trackIndex is where a clip sits (@track says that); reversedCopy names a file that every device makes for itself.
    private static let localClip: Set<String> = ["uid", "trackIndex", "reversedCopy"]

    nonisolated struct TrackDoc {
        var uid: String
        var muted = false
        /// The clips' JSON, in time order; each has its "uid".
        var clips: [LiveMap] = []
    }

    nonisolated struct Project {
        var settings: LiveMap = [:]
        var tracks: [TrackDoc] = []
    }

    /// `timeline` and `settings` are what the project files hold; every track and clip must have a "uid".
    static func flatten(timeline: LiveMap, settings: LiveMap) -> LiveMap {
        var out: LiveMap = [:]
        for (k, v) in settings where !localSettings.contains(k) { put(&out, "s/" + escape(k), v) }
        for (order, t) in (timeline["tracks"]?.list ?? []).compactMap({ $0.object }).enumerated() {
            guard let uid = t["uid"]?.string else { continue }
            out["t/" + uid] = .number(1)
            out["t/" + uid + "/order"] = .number(Double(order))
            out["t/" + uid + "/muted"] = .bool(t["muted"]?.bool ?? false)
            for c in (t["clips"]?.list ?? []).compactMap({ $0.object }) {
                guard let id = c["uid"]?.string else { continue }
                out["c/" + id] = .number(1)
                out["c/" + id + "/@track"] = .string(uid)
                for (k, v) in c where !localClip.contains(k) { put(&out, "c/" + id + "/" + escape(k), v) }
            }
        }
        return out
    }

    private static func put(_ out: inout LiveMap, _ key: String, _ v: LiveValue) {
        if v.isNull { return }
        if let o = v.object, !o.isEmpty { for (k, x) in o { put(&out, key + "." + escape(k), x) } }
        else { out[key] = v }
    }

    private static func escape(_ k: String) -> String {
        guard k.utf8.contains(where: { $0 == 0x7E || $0 == 0x2E || $0 == 0x2F }) else { return k }
        return k.replacingOccurrences(of: "~", with: "~0").replacingOccurrences(of: ".", with: "~1").replacingOccurrences(of: "/", with: "~2")
    }

    private static func unescape(_ k: String) -> String {
        guard k.utf8.contains(0x7E) else { return k }
        return k.replacingOccurrences(of: "~2", with: "/").replacingOccurrences(of: "~1", with: ".").replacingOccurrences(of: "~0", with: "~")
    }

    /// "c/<id>/<field>" as (kind, id, field). Split by bytes: an id or a field may hold any characters.
    private static func parts(_ key: String) -> (kind: Character, id: String, field: String?)? {
        let u = key.utf8
        guard u.count > 2, u[u.index(after: u.startIndex)] == 0x2F, let kind = key.first else { return nil }
        let rest = u[u.index(u.startIndex, offsetBy: 2)...]
        guard let slash = rest.firstIndex(of: 0x2F) else { return (kind, String(decoding: rest, as: UTF8.self), nil) }
        return (kind, String(decoding: rest[..<slash], as: UTF8.self), String(decoding: rest[rest.index(after: slash)...], as: UTF8.self))
    }

    /// The project a map stands for. Anything that makes no sense in it (a clip on a track that is gone) is put somewhere safe, the same way everywhere.
    static func build(_ doc: LiveMap) -> Project {
        var p = Project()
        var clips: [String: LiveValue] = [:], trackOf: [String: String] = [:]
        var tracks: [String: TrackDoc] = [:], order: [String: Double] = [:]
        for k in doc.keys {
            guard let (kind, id, field) = parts(k), field == nil else { continue }
            if kind == "t" { tracks[id] = TrackDoc(uid: id) }
            if kind == "c" { clips[id] = .object(["uid": .string(id)]) }
        }
        for (k, v) in doc {
            guard let (kind, id, field) = parts(k) else { continue }
            if kind == "s" {
                let path = String(k.dropFirst(2))
                if !localSettings.contains(unescape(path)) { var o = LiveValue.object(p.settings); set(&o, path.components(separatedBy: ".")[...], v); p.settings = o.object ?? p.settings }
                continue
            }
            guard let field else { continue }
            if kind == "t", tracks[id] != nil {
                if field == "muted" { tracks[id]?.muted = v.bool ?? false }
                else if field == "order", let n = v.number { order[id] = n }
            } else if kind == "c", clips[id] != nil {
                if field == "@track" { trackOf[id] = v.string }
                else if !localClip.contains(field) { set(&clips[id]!, field.components(separatedBy: ".")[...], v) }
            }
        }
        p.tracks = tracks.values.sorted { (order[$0.uid] ?? 1e9, $0.uid) < (order[$1.uid] ?? 1e9, $1.uid) }
        if p.tracks.isEmpty { p.tracks = [TrackDoc(uid: "main")] }
        let place = Dictionary(uniqueKeysWithValues: p.tracks.enumerated().map { ($1.uid, $0) })
        for (id, c) in clips {
            guard let c = c.object, c["type"] != nil else { continue }   // half a clip: its other fields are still on their way
            p.tracks[trackOf[id].flatMap { place[$0] } ?? 0].clips.append(c)
        }
        for i in p.tracks.indices {
            p.tracks[i].clips.sort { ($0["startTime"]?.number ?? 0, $0["uid"]?.string ?? "") < ($1["startTime"]?.number ?? 0, $1["uid"]?.string ?? "") }
        }
        return p
    }

    private static func set(_ into: inout LiveValue, _ path: ArraySlice<String>, _ v: LiveValue) {
        guard let first = path.first else { return }
        var o = into.object ?? [:]
        let name = unescape(first)
        if path.count == 1 {
            // "effect" = {} next to "effect.style": the fields win, whatever comes first.
            if v.object?.isEmpty != true || o[name]?.object == nil { o[name] = v }
        } else {
            var child = o[name] ?? .object([:])
            set(&child, path.dropFirst(), v)
            o[name] = child
        }
        into = .object(o)
    }

    /// What turns `from` into `to`. A removed clip is one key, not one per field.
    static func diff(_ from: LiveMap, _ to: LiveMap) -> LiveMap {
        var out: LiveMap = [:]
        for (k, v) in to where from[k] != v { out[k] = v }
        for k in from.keys where to[k] == nil {
            if let item = itemOf(k), to[item] == nil { continue }
            out[k] = .null
        }
        return out
    }

    /// The shared map may hold a clip that was made elsewhere without an object this phone always writes. Changing one field of it here must
    /// send the whole object, or the others would see an object with that one field and nothing else.
    static func completeObjects(_ set: inout LiveMap, mine: LiveMap, shared: LiveMap) {
        dropOtherSpellings(&set, mine: mine)
        func object(_ k: String) -> String? {
            guard k.hasPrefix("c/"), let (_, id, field) = parts(k), let dot = field?.firstIndex(of: "."), let field else { return nil }
            return "c/" + id + "/" + field[..<dot]
        }
        var wanted = Set(set.filter { !$0.value.isNull }.keys.compactMap(object))
        guard !wanted.isEmpty else { return }
        for k in shared.keys { if let o = object(k) { wanted.remove(o) } }
        guard !wanted.isEmpty else { return }
        for (k, v) in mine where set[k] == nil { if let o = object(k), wanted.contains(o) { set[k] = v } }
    }

    /// Desktop writes a text's colours, font and order twice and believes these ones first. A phone that has no use for them leaves them out of
    /// its file; live, it has to take them away when it edits the style, or the desktop would keep showing the old colour.
    private static func dropOtherSpellings(_ set: inout LiveMap, mine: LiveMap) {
        let styles = Set(set.compactMap { k, v in v.isNull ? nil : k.range(of: "/textStyle.").map { String(k[..<$0.upperBound]) } })
        for style in styles where style.hasPrefix("c/") {
            for name in ["colorArgb", "outlineColorArgb", "fontPath", "order"] where mine[style + name] == nil { set[style + name] = .null }
        }
    }

    static func isItem(_ k: String) -> Bool { (k.hasPrefix("c/") || k.hasPrefix("t/")) && itemOf(k) == nil }

    static func itemOf(_ k: String) -> String? {
        let u = k.utf8
        guard u.count > 2, let first = u.first, first == 0x63 || first == 0x74 else { return nil }
        guard let slash = u[u.index(u.startIndex, offsetBy: 2)...].firstIndex(of: 0x2F) else { return nil }
        return String(decoding: u[..<slash], as: UTF8.self)
    }

    /// Carries out a change. The host does exactly the same, so everybody's map stays equal.
    static func apply(_ doc: inout LiveMap, _ set: LiveMap) {
        var gone: Set<String> = []
        for (k, v) in set where isItem(k) { if v.isNull { gone.insert(k); doc[k] = nil } else { doc[k] = v } }
        if !gone.isEmpty { doc = doc.filter { k, _ in itemOf(k).map { !gone.contains($0) } ?? true } }
        for (k, v) in set where !isItem(k) {
            if let item = itemOf(k), doc[item] == nil { continue }
            doc[k] = v.isNull ? nil : v
        }
    }

    /// The clips a change touches, by id.
    static func clipsOf(_ set: LiveMap) -> Set<String> {
        Set(set.keys.compactMap { k in parts(k).flatMap { $0.kind == "c" ? $0.id : nil } })
    }
}
