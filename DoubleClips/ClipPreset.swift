import Foundation

// MARK: - Clip presets
//
// One or more clips saved to be used again in any project, and shared as a community asset (kind "preset"). A JSON file with everything
// the clips' own JSON holds (look, keyframes, animations, effects, a text's words and style ...) except what belongs to the project it
// came from: a video, image or audio clip keeps its settings but not its file. The file layout and every rule here are those of
// ClipPreset.java (Android and Desktop), which explains them; a preset saved on one opens on the others.

struct ClipPreset {
    static let format = "openeditz-clip-preset"
    static let version = 1
    /// What a preset file's name ends with: this is how it is told from the other .json assets.
    static let suffix = ".preset.json"
    static let maxBytes = 16 * 1024 * 1024
    private static let maxClips = 300, maxTrack = 100
    private static let maxLength = 6.0 * 3600
    static let standInSeconds = 300.0

    struct Failure: LocalizedError {
        let text: String
        var errorDescription: String? { L(text) }
    }

    private(set) var json: [String: Any]

    var name: String { Self.str(json, "name") }
    var clips: [[String: Any]] { json["clips"] as? [[String: Any]] ?? [] }

    func data() throws -> Data {
        try JSONSerialization.data(withJSONObject: json, options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes])
    }

    // MARK: making one

    /// A clip to save: its project-file JSON and the seconds of footage it plays at its speed.
    struct Source {
        let clip: [String: Any]
        let seconds: Double
    }

    static func make(name: String, sources: [Source], width: Int, height: Int, frameRate: Int, now: Date = Date()) throws -> ClipPreset {
        guard !sources.isEmpty else { throw Failure(text: "Select a clip first.") }
        let start = sources.map { num($0.clip, "startTime") ?? 0 }.min() ?? 0
        let top = sources.map { Int(num($0.clip, "trackIndex") ?? 0) }.min() ?? 0
        var media: [String: String] = [:]
        for s in sources where isMedia(s.clip) {
            let key = str(s.clip, "type") + "|" + str(s.clip, "clipName")
            if media[key] == nil { media[key] = "media-\(media.count + 1)" }
        }
        let clips: [[String: Any]] = sources.map { source in
            var c = source.clip
            let at = num(c, "startTime") ?? 0
            c["startTime"] = at - start
            c["trackIndex"] = Int(num(c, "trackIndex") ?? 0) - top
            if var transition = c["endTransition"] as? [String: Any] {
                transition["startTime"] = (num(transition, "startTime") ?? at) - start
                if var effect = transition["effect"] as? [String: Any] {      // repeats it: "startTime" on Desktop, "offset" on Android
                    for key in ["startTime", "offset"] {
                        if let mirrored = num(effect, key), mirrored >= start, start > 0 { effect[key] = mirrored - start }
                    }
                    transition["effect"] = effect
                }
                c["endTransition"] = transition
            }
            if isMedia(c) {
                c["clipName"] = media[str(c, "type") + "|" + str(c, "clipName")]
                c["originalDuration"] = max(0.05, source.seconds)
            }
            if var tracking = c["motionTracking"] as? [String: Any] {          // it names the file it was tracked in
                if let target = media["VIDEO|" + str(tracking, "target")] {
                    tracking["target"] = target
                    c["motionTracking"] = tracking
                } else {
                    c["motionTracking"] = nil                                  // the movement itself is in the clip's keyframes
                }
            }
            return c
        }
        let all: [String: Any] = ["format": format, "version": version, "name": cleanName(name),
                                  "savedAt": Int64(now.timeIntervalSince1970 * 1000),
                                  "canvas": ["width": width, "height": height, "frameRate": frameRate], "clips": clips]
        return try parse(JSONSerialization.data(withJSONObject: all))          // the same cleaning a shared file gets
    }

    func renamed(_ newName: String) -> ClipPreset {
        var copy = self
        copy.json["name"] = Self.cleanName(newName)
        return copy
    }

    // MARK: reading one

    static func parse(_ data: Data) throws -> ClipPreset {
        guard data.count <= maxBytes else { throw Failure(text: "This preset file is too big.") }
        let wrong = Failure(text: "This file is not a clip preset.")
        guard var o = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              str(o, "format") == format, let list = o["clips"] as? [Any] else { throw wrong }
        if (num(o, "version") ?? 1) > Double(version) {
            throw Failure(text: "This preset was made with a newer version of the app. Update the app to use it.")
        }
        guard !list.isEmpty else { throw Failure(text: "This preset has no clips.") }
        guard list.count <= maxClips else { throw Failure(text: "This preset file is too big.") }
        o["clips"] = try list.map { element -> [String: Any] in
            guard let c = element as? [String: Any], let cleaned = cleanClip(c) else { throw wrong }
            return cleaned
        }
        o["name"] = cleanName(str(o, "name"))
        return ClipPreset(json: o)
    }

    /// What stays with the project (or could harm one): ids, files, commands, what was measured on the old file.
    private static let dropped = ["uid", "id", "templateGroup", "additionalFFmpegCommand", "reversedCopy", "removeBackgroundStrokes", "textureClipName"]
    /// Free text and data: kept as it is.
    private static let freeText: Set<String> = ["textContent", "sceneConfig", "data", "name", "author"]

    private static func cleanClip(_ source: [String: Any]) -> [String: Any]? {
        guard var c = clean(source, key: "", depth: 0) as? [String: Any] else { return nil }
        for key in dropped { c[key] = nil }
        let type = str(c, "type"), start = num(c, "startTime") ?? 0, length = num(c, "duration") ?? 0
        guard !type.isEmpty, start >= 0, start <= maxLength, length > 0, length <= maxLength else { return nil }
        c["trackIndex"] = Int(max(0, min(Double(maxTrack), num(c, "trackIndex") ?? 0)))
        if isMedia(c) {
            let media = str(c, "clipName")
            if media.range(of: "^media-[0-9]{1,4}$", options: .regularExpression) == nil { c["clipName"] = "media-1" }
            c["startClipTrim"] = 0
            c["endClipTrim"] = 0
            let footage = num(c, "originalDuration") ?? length
            c["originalDuration"] = footage > 0 && footage <= maxLength * 100 ? footage : length
            c["audioNormalizeDb"] = 0
        } else if c["clipName"] == nil {
            c["clipName"] = type
        }
        startAtOrigin(&c, "valuePosX", "posX")
        startAtOrigin(&c, "valuePosY", "posY")
        return c
    }

    /// Where a clip sat belongs to the canvas it was made on: from a preset it starts at 0, 0 like any new clip. A position that is
    /// animated keeps its movement: the whole path is shifted so that its first keyframe is at 0.
    private static func startAtOrigin(_ c: inout [String: Any], _ key: String, _ channel: String) {
        func zeroed(_ value: Any?, _ key: String) -> Any? {
            guard var o = value as? [String: Any], let old = num(o, key), old != 0 else { return value }
            o[key] = 0
            return o
        }
        c["videoProperties"] = zeroed(c["videoProperties"], key)
        c["motionTracking"] = zeroed(c["motionTracking"], "base" + key.dropFirst("value".count))
        guard var animated = c["keyframes"] as? [String: Any], let list = animated["keyframes"] as? [Any] else { return }
        /// The value of a keyframe that animates the property. No list of channels = it animates all of them.
        func held(_ keyframe: Any) -> [String: Any]? {
            guard let k = keyframe as? [String: Any], let value = k["value"] as? [String: Any] else { return nil }
            guard let channels = k["channels"] as? [Any] else { return value }
            return channels.contains { $0 as? String == channel } ? value : nil
        }
        let first = list.compactMap { k in held(k).map { (num(k as! [String: Any], "time") ?? 0, num($0, key) ?? 0) } }.min { $0.0 < $1.0 }?.1 ?? 0
        animated["keyframes"] = list.map { keyframe -> Any in
            guard var k = keyframe as? [String: Any] else { return keyframe }
            if var value = held(k) {
                guard first != 0 else { return keyframe }
                value[key] = (num(value, key) ?? 0) - first
                k["value"] = value
            } else {
                k["value"] = zeroed(k["value"], key)            // only a copy of the clip's own position
            }
            return k
        }
        c["keyframes"] = animated
    }

    /// Nil: leave it out. (Foundation itself refuses JSON nested deeper than 512; a clip needs a handful.)
    private static func clean(_ value: Any, key: String, depth: Int) -> Any? {
        guard depth <= 24 else { return nil }
        if let o = value as? [String: Any] {
            var out: [String: Any] = [:]
            for (k, v) in o { if let kept = clean(v, key: k, depth: depth + 1) { out[k] = kept } }
            return out
        }
        if let a = value as? [Any] { return a.compactMap { clean($0, key: key, depth: depth + 1) } }
        if let s = value as? String, !freeText.contains(key), !isPlain(s) { return nil }
        return value
    }

    /// A setting's text (an id, a colour, a font's file name): nothing that could end a quoted argument or name a path outside the project.
    static func isPlain(_ s: String) -> Bool {
        if s.utf16.count > 300 || s.contains("..") || s.hasPrefix("/") || s.hasPrefix("~") { return false }
        return !s.unicodeScalars.contains { $0.value < 0x20 || "\"'`\\;[]{}|<>$".unicodeScalars.contains($0) }
    }

    // MARK: using one

    /// A file the preset's clips played: what the user is asked to replace.
    struct Media: Hashable {
        let id: String
        /// VIDEO, IMAGE or AUDIO.
        let type: String
        /// 1, 2 ... among the media of its type.
        let number: Int

        /// The file of the app's own resources that stands in for it.
        var standIn: (name: String, ext: String) {
            switch type {
            case "VIDEO": return ("preset_placeholder_video", "mp4")
            case "IMAGE": return ("preset_placeholder_image", "png")
            default: return ("preset_placeholder_audio", "m4a")
            }
        }

        /// The stand-in's name in the project: "My look - video 1.mp4".
        func fileName(_ presetName: String) -> String {
            var clean = presetName.components(separatedBy: CharacterSet(charactersIn: "\\/:*?\"'<>|%;$`#")).joined(separator: "_")
            while clean.hasPrefix(".") || clean.hasPrefix(" ") { clean.removeFirst() }
            return "\(clean) - \(type.lowercased()) \(number).\(standIn.ext)"
        }
    }

    var media: [Media] {
        var found: [Media] = [], numbers: [String: Int] = [:]
        for c in clips where Self.isMedia(c) {
            let type = Self.str(c, "type"), id = Self.str(c, "clipName")
            if found.contains(where: { $0.type == type && $0.id == id }) { continue }
            numbers[type, default: 0] += 1
            found.append(Media(id: id, type: type, number: numbers[type]!))
        }
        return found
    }

    /// The clips' JSON, ready to paste. `files`: the project file made for each `Media`.
    func place(_ files: [Media: String]) -> [[String: Any]] {
        func file(_ type: String, _ id: String) -> String? { files.first { $0.key.type == type && $0.key.id == id }?.value }
        return clips.map { clip in
            var c = clip
            let type = Self.str(c, "type")
            if Self.isMedia(c) {
                if let name = file(type, Self.str(c, "clipName")) { c["clipName"] = name }
                if type != "IMAGE" {
                    var footage = Self.num(c, "originalDuration") ?? 0
                    if footage > Self.standInSeconds {         // more than the stand-in has: it plays all of it, at the clip's speed
                        c["duration"] = (Self.num(c, "duration") ?? 0) * Self.standInSeconds / footage
                        footage = Self.standInSeconds
                    }
                    c["originalDuration"] = Self.standInSeconds
                    c["endClipTrim"] = Self.standInSeconds - footage
                }
                if type == "VIDEO" { c["isClipHasAudio"] = false }     // the stand-in is silent; Replace file sets it
                if (Self.num(c, "mediaWidth") ?? 0) > 0, (Self.num(c, "mediaHeight") ?? 0) > 0 {   // a template's frame: the file's own size
                    c["mediaWidth"] = 640
                    c["mediaHeight"] = 360
                }
            }
            if var tracking = c["motionTracking"] as? [String: Any], let name = file("VIDEO", Self.str(tracking, "target")) {
                tracking["target"] = name
                c["motionTracking"] = tracking
            }
            return c
        }
    }

    /// The project font files the texts want (names inside Fonts).
    var fontFiles: Set<String> {
        var out: Set<String> = []
        for c in clips {
            let style = c["textStyle"] as? [String: Any] ?? [:]
            for f in [Self.str(c, "textFontFile"), Self.str(style, "fontFile"), Self.str(style, "fontPath")] where !f.isEmpty {
                out.insert((f as NSString).lastPathComponent)
            }
        }
        return out
    }

    // MARK: for the lists

    /// The type of the clip that says most about the preset: a text, else a picture, else whatever comes first.
    var mainType: String {
        let types = clips.map { Self.str($0, "type") }
        return ["TEXT", "VIDEO", "IMAGE"].first { types.contains($0) } ?? types.first ?? ""
    }

    private var firstText: [String: Any]? { clips.first { Self.str($0, "type") == "TEXT" } }

    /// The words of its first text, or "".
    var words: String { firstText.map { Self.str($0, "textContent").trimmingCharacters(in: .whitespacesAndNewlines) } ?? "" }

    /// "#RRGGBB" of its first text, or "".
    var wordsColor: String {
        guard let c = firstText else { return "" }
        let style = Self.str(c["textStyle"] as? [String: Any] ?? [:], "colorHex")
        let hex = style.isEmpty ? Self.str(c, "textColor") : style
        return hex.range(of: "^#[0-9A-Fa-f]{6}([0-9A-Fa-f]{2})?$", options: .regularExpression) == nil ? "" : String(hex.prefix(7))
    }

    /// Its words are dark: they need a light picture behind them.
    var hasDarkWords: Bool {
        guard !words.isEmpty, let rgb = Int(wordsColor.dropFirst(), radix: 16) else { return false }
        return 0.299 * Double(rgb >> 16 & 0xFF) + 0.587 * Double(rgb >> 8 & 0xFF) + 0.114 * Double(rgb & 0xFF) < 96
    }

    var seconds: Double { clips.map { (Self.num($0, "startTime") ?? 0) + (Self.num($0, "duration") ?? 0) }.max() ?? 0 }

    // MARK: helpers

    private static func isMedia(_ c: [String: Any]) -> Bool { ["VIDEO", "IMAGE", "AUDIO"].contains(str(c, "type")) }

    static func cleanName(_ name: String) -> String {
        let s = String(name.components(separatedBy: .controlCharacters).joined(separator: " ").trimmingCharacters(in: .whitespacesAndNewlines).prefix(80))
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return s.isEmpty ? "Preset" : s
    }

    private static func str(_ o: [String: Any], _ key: String) -> String { o[key] as? String ?? "" }

    private static func num(_ o: [String: Any], _ key: String) -> Double? {
        guard let d = (o[key] as? NSNumber)?.doubleValue, d.isFinite else { return nil }
        return d
    }
}

// MARK: - The presets on this device

/// One file each in a folder of the app's own, so every project has them (ClipPresetLibrary.java).
struct ClipPresetLibrary {
    struct Entry: Identifiable {
        let file: URL
        let preset: ClipPreset
        var id: String { file.lastPathComponent }
    }

    static let shared = ClipPresetLibrary(folder: FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        .appendingPathComponent("clip-presets", isDirectory: true))

    let folder: URL

    /// Every preset that can be read, the newest first.
    func list() -> [Entry] {
        let files = (try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: [.contentModificationDateKey])) ?? []
        return files.filter { $0.lastPathComponent.hasSuffix(ClipPreset.suffix) }
            .compactMap { file -> (Entry, Date)? in
                guard let preset = try? Self.read(file) else { return nil }        // damaged: not shown, not deleted
                let date = (try? file.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate ?? .distantPast
                return (Entry(file: file, preset: preset), date)
            }
            .sorted { $0.1 != $1.1 ? $0.1 > $1.1 : $0.0.preset.name.lowercased() < $1.0.preset.name.lowercased() }
            .map { $0.0 }
    }

    static func read(_ file: URL) throws -> ClipPreset {
        guard let data = try? Data(contentsOf: file) else { throw ClipPreset.Failure(text: "The file could not be read.") }
        return try ClipPreset.parse(data)
    }

    /// Adds a preset; a taken name gets " (1)". Returns it as stored.
    @discardableResult
    func add(_ preset: ClipPreset) throws -> Entry {
        let stored = preset.renamed(freeName(preset.name, mine: nil))
        return try write(stored, replacing: nil)
    }

    @discardableResult
    func rename(_ entry: Entry, to newName: String) throws -> Entry {
        try write(entry.preset.renamed(freeName(ClipPreset.cleanName(newName), mine: entry.file)), replacing: entry.file)
    }

    func delete(_ entry: Entry) { try? FileManager.default.removeItem(at: entry.file) }

    private func freeName(_ wanted: String, mine: URL?) -> String {
        let taken = Set(((try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? [])
            .filter { $0 != mine?.lastPathComponent }.map { $0.lowercased() })
        var name = wanted, i = 1
        while taken.contains(Self.fileName(name).lowercased()) {
            name = "\(wanted) (\(i))"
            i += 1
        }
        return name
    }

    /// A preset's file name, safe on every system.
    static func fileName(_ presetName: String) -> String {
        let s = presetName.components(separatedBy: CharacterSet(charactersIn: "\\/:*?\"<>|").union(.controlCharacters)).joined(separator: "_")
            .trimmingCharacters(in: CharacterSet(charactersIn: ". "))
        return (s.isEmpty ? "Preset" : s) + ClipPreset.suffix
    }

    private func write(_ preset: ClipPreset, replacing old: URL?) throws -> Entry {
        do {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            let target = folder.appendingPathComponent(Self.fileName(preset.name))
            try preset.data().write(to: target, options: .atomic)
            if let old, old.lastPathComponent != target.lastPathComponent,
               old.lastPathComponent.lowercased() != target.lastPathComponent.lowercased() || FileManager.default.fileExists(atPath: old.path) && !Self.same(old, target) {
                try FileManager.default.removeItem(at: old)
            }
            return Entry(file: target, preset: preset)
        } catch {
            throw ClipPreset.Failure(text: "The preset could not be saved.")
        }
    }

    /// "look" and "Look" are one file on a Mac, two on a phone.
    private static func same(_ a: URL, _ b: URL) -> Bool {
        let key: Set<URLResourceKey> = [.fileResourceIdentifierKey]
        guard let x = try? a.resourceValues(forKeys: key).fileResourceIdentifier, let y = try? b.resourceValues(forKeys: key).fileResourceIdentifier else { return false }
        return x.isEqual(y)
    }
}
