import Foundation

// The shared package: ONE json file that carries any mix of clip animations, effect styles, transition styles and text animations.
// The same file installs on iOS, Android and Desktop (see PACKAGE_FORMAT.md). It holds data only: nothing in it can run.
//
//   { "schema": 1, "format": "openeditz-package", "id": "neon-pack", "name": "Neon Pack", "version": 3,
//     "author": "...", "description": "...",
//     "animations": [ ... ], "effects": [ ... ], "transitions": [ ... ],          // up to 32 each, each through its own strict parser
//     "textAnimations": [ { "id": "wave", "name": "Wave", "names": { "vi": "Sóng" }, "look": { "colorHex": "#FFD60A", "outlineWidth": 3, "outlineColorHex": "#000000" },
//                           "unit": "character", "stagger": 0.6, "order": "centerOut", "in": "pop-in", "out": "fade-out",
//                           "echoes": 3, "echoGap": 0.1, "echoFade": 0.5 } ] }      // optional ghosts that follow each unit (0-5, 0.01-0.5, 0-1)
//
// At most 64 items and 1,000,000 characters. An item id may not be that of a built-in or of anything another package installed; only the
// same package may replace its own. Nothing is registered or written unless the WHOLE package is valid; the file is written atomically.
// Removing a package deletes its file; what it registered goes at the next launch.

/// A text look + per-unit animation that came in a package.
struct PackageTextAnimation: Identifiable, Hashable {
    let id: String
    let name: String
    /// The name in other languages (StyleNames).
    var names: [String: String] = [:]
    /// The name in the app's language when the file has it.
    var title: String { StyleNames.pick(names, name) }
    let author: String?
    /// "#RRGGBB" or "#RRGGBBAA"; nil = leave the clip's own.
    let colorHex: String?
    let outlineColorHex: String?
    /// Negative = leave the clip's own.
    let outlineWidth: Float
    /// none | character | word | line
    let unit: String
    let stagger: Float
    /// forward | reverse | centerOut | random
    let order: String
    /// Ghosts of each unit that follow it, how far behind each is (a share of the animation) and how much of the one before is left.
    var echoes = 0
    var echoGap: Float = 0.1
    var echoFade: Float = 0.5
    /// The movement of its In, its Out and its Loop, or nil when it has none.
    let inId: String?
    let outId: String?
    let loopId: String?
    
    /// The animation it plays in a direction, or nil.
    func part(_ d: ClipAnimation.Direction) -> ClipAnimation? {
        ClipAnimationLoader.get(d == .in ? inId : d == .out ? outId : loopId, direction: d)
    }
    
    /// It says nothing about colours: picking it changes how the text moves and leaves the clip's own look.
    var motionOnly: Bool { colorHex == nil && outlineColorHex == nil && outlineWidth < 0 }
}

struct SharedPackageInfo: Identifiable, Hashable {
    let id: String
    let name: String
    let author: String?
    let descriptionText: String?
    let version: Int
    let animations: Int
    let effects: Int
    let transitions: Int
    let textAnimations: Int
    var itemCount: Int { animations + effects + transitions + textAnimations }
}

enum SharedPackage {

    static let supportedSchema = 1
    static let format = "openeditz-package"
    static let maxChars = 1_000_000
    static let maxPerSection = 32
    static let maxItems = 64

    private static let units: Set<String> = ["none", "character", "word", "line"]
    private static let orders: Set<String> = ["forward", "reverse", "centerOut", "random"]
    private static let sections = ["animations", "effects", "transitions", "textAnimations"]

    // MARK: Folder

    static var directory: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("assets", isDirectory: true).appendingPathComponent("packages", isDirectory: true)
    }

    // MARK: Text animation registry (what the style picker reads)

    private static let lock = NSLock()
    private static var texts: [String: PackageTextAnimation] = [:]

    static func textAnimations() -> [PackageTextAnimation] {
        lock.lock(); defer { lock.unlock() }
        return texts.values.filter { !$0.id.hasPrefix("~") }.sorted { $0.title.localizedCaseInsensitiveCompare($1.title) == .orderedAscending }
    }

    /// The text animation the package editor is previewing (no file can have this id, and `textAnimations` leaves it out).
    static let draftTextID = "~draft-text"
    static func putDraft(_ t: PackageTextAnimation) { lock.lock(); texts[draftTextID] = t; lock.unlock() }
    
    /// The ones that have an In, an Out or a Loop: what that picker of a text clip offers.
    static func textAnimations(_ direction: ClipAnimation.Direction) -> [PackageTextAnimation] {
        textAnimations().filter { $0.part(direction) != nil }
    }
    
    static func textAnimation(_ id: String?) -> PackageTextAnimation? {
        guard let id else { return nil }
        lock.lock(); defer { lock.unlock() }
        return texts[id]
    }

    // MARK: The bundled text animations (animations/text/*.json: an item of "textAnimations" as a file of its own, with "schema")

    /// The in / out animations they name must be registered already. Returns one message per bad file.
    static func loadBuiltInTexts() -> [String] {
        var errors: [String] = []
        for url in ClipAnimationStore.bundledFiles(.text, folder: "text") {
            let label = "text/\(url.lastPathComponent)"
            do {
                var top = try ClipAnimationLoader.parseObject(try String(contentsOf: url, encoding: .utf8))
                let schema = try ClipAnimationLoader.reqNumber(top, "schema", "$")
                guard schema == Double(supportedSchema) else { throw ClipAnimationFormatError("$.schema: this app reads schema \(supportedSchema)") }
                top["schema"] = nil
                let t = try parseText(top, "$", [:])
                lock.lock(); if texts[t.id] == nil { texts[t.id] = t }; lock.unlock()
            } catch let error as ClipAnimationFormatError {
                errors.append("\(label): \(error.message)")
            } catch {
                errors.append("\(label): can't read file: \(error.localizedDescription)")
            }
        }
        return errors
    }

    // MARK: Install / load / list / remove

    private struct Parsed {
        var info: SharedPackageInfo
        var animations: [ClipAnimation] = []
        var effects: [String] = []
        var transitions: [String] = []
        var texts: [PackageTextAnimation] = []
        var ids = Set<String>()
    }

    /// Validates a package and installs it (`<id>.json`), then registers everything. Throws a ClipAnimationFormatError whose message is
    /// written for the user and changes nothing when the package is not valid.
    @discardableResult
    static func install(_ json: String, into dir: URL = directory) throws -> SharedPackageInfo {
        let packageId = try peekId(json)
        let parsed = try parse(json, owned: ownedBy(packageId, in: dir))
        let fm = FileManager.default
        do {
            try fm.createDirectory(at: dir, withIntermediateDirectories: true)
            try Data(json.utf8).write(to: dir.appendingPathComponent("\(packageId).json"), options: .atomic)
        } catch {
            throw ClipAnimationFormatError(Lf("Couldn't install the package: %@", "\(error.localizedDescription)"))
        }
        try register(parsed)
        return parsed.info
    }

    /// True when this is a valid package / item id.
    static func isValidId(_ id: String) -> Bool { ClipAnimationLoader.isValidID(id) }

    /// Validates a package exactly as `install` would, but changes nothing (the creator's "Check").
    static func check(_ json: String, into dir: URL = directory) throws -> SharedPackageInfo {
        try parse(json, owned: ownedBy(try peekId(json), in: dir)).info
    }

    /// Registers every installed package (at each launch, after the animation packs). Returns one line per package that could not load.
    @discardableResult
    static func loadInstalled(from dir: URL = directory) -> [String] {
        guard let names = try? FileManager.default.contentsOfDirectory(atPath: dir.path) else { return [] }
        var problems: [String] = []
        for name in names.sorted() where name.lowercased().hasSuffix(".json") {
            do {
                let json = try String(contentsOf: dir.appendingPathComponent(name), encoding: .utf8)
                try register(try parse(json, owned: idsOf(json)))
            } catch {
                problems.append("installed package \(name): \(error.localizedDescription)")
            }
        }
        return problems
    }

    static func list(from dir: URL = directory) -> [SharedPackageInfo] {
        guard let names = try? FileManager.default.contentsOfDirectory(atPath: dir.path) else { return [] }
        var out: [SharedPackageInfo] = []
        for name in names where name.lowercased().hasSuffix(".json") {
            if let json = try? String(contentsOf: dir.appendingPathComponent(name), encoding: .utf8),
               let top = try? parseTop(json), let info = try? header(top) {
                out.append(info)
            }
        }
        return out.sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
    }

    /// Deletes an installed package's file. What it registered goes at the next launch.
    @discardableResult
    static func remove(_ packageId: String, from dir: URL = directory) -> Bool {
        guard ClipAnimationLoader.isValidID(packageId) else { return false }
        return (try? FileManager.default.removeItem(at: dir.appendingPathComponent("\(packageId).json"))) != nil
    }

    // MARK: Parsing

    static func parseTop(_ json: String) throws -> [String: Any] {
        guard json.count <= maxChars else { throw ClipAnimationFormatError("file is larger than \(maxChars) characters") }
        return try ClipAnimationLoader.parseObject(json)
    }

    private static func peekId(_ json: String) throws -> String {
        let top = try parseTop(json)
        let id = try ClipAnimationLoader.reqString(top, "id", "$", 64)
        guard ClipAnimationLoader.isValidID(id) else {
            throw ClipAnimationFormatError("$.id: use a-z, 0-9, '-' and '_' (1 to 64 characters)")
        }
        return id
    }

    /// "section:id" of what the installed package of this id holds now (what it may replace).
    private static func ownedBy(_ packageId: String, in dir: URL) -> Set<String> {
        guard let json = try? String(contentsOf: dir.appendingPathComponent("\(packageId).json"), encoding: .utf8) else { return [] }
        return idsOf(json)
    }

    private static func idsOf(_ json: String) -> Set<String> {
        guard let top = try? parseTop(json) else { return [] }
        var ids = Set<String>()
        for section in sections {
            for item in (top[section] as? [Any]) ?? [] {
                if let m = item as? [String: Any], let id = m["id"] as? String { ids.insert("\(section):\(id)") }
            }
        }
        return ids
    }

    private static func count(_ top: [String: Any], _ key: String) -> Int { (top[key] as? [Any])?.count ?? 0 }

    private static func header(_ top: [String: Any]) throws -> SharedPackageInfo {
        let L = ClipAnimationLoader.self
        var version = 1
        if let v = top["version"] as? Double { version = Int(v) }
        return SharedPackageInfo(id: try L.reqString(top, "id", "$", 64), name: try L.reqString(top, "name", "$", 64),
                                 author: try L.optString(top, "author", "$", 64), descriptionText: try L.optString(top, "description", "$", 256),
                                 version: version, animations: count(top, "animations"), effects: count(top, "effects"),
                                 transitions: count(top, "transitions"), textAnimations: count(top, "textAnimations"))
    }

    static func section(_ top: [String: Any], _ key: String) throws -> [[String: Any]] {
        guard let raw = top[key] else { return [] }
        let list = try ClipAnimationLoader.asArray(raw, "$.\(key)")
        guard list.count <= maxPerSection else { throw ClipAnimationFormatError("$.\(key): more than \(maxPerSection) items") }
        return try list.enumerated().map { try ClipAnimationLoader.asObject($0.element, "$.\(key)[\($0.offset)]") }
    }

    static func write(_ object: [String: Any]) throws -> String {
        guard let data = try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys]),
              let text = String(data: data, encoding: .utf8) else {
            throw ClipAnimationFormatError("an item could not be read")
        }
        return text
    }

    private static func claim(_ p: inout Parsed, _ owned: Set<String>, _ section: String, _ id: String, taken: Bool, _ path: String) throws {
        let key = "\(section):\(id)"
        guard p.ids.insert(key).inserted else { throw ClipAnimationFormatError("\(path): the id '\(id)' is used twice in this package") }
        if taken && !owned.contains(key) {
            throw ClipAnimationFormatError("\(path): the id '\(id)' is already used by the app or by another package")
        }
    }

    private static func parse(_ json: String, owned: Set<String>) throws -> Parsed {
        let L = ClipAnimationLoader.self
        let top = try parseTop(json)
        try L.allowKeys(top, "$", ["schema", "format", "id", "name", "version", "author", "description",
                                   "animations", "effects", "transitions", "textAnimations"])
        guard let schema = top["schema"] as? Double, schema == Double(supportedSchema) else {
            throw ClipAnimationFormatError("$.schema: this app reads schema \(supportedSchema)")
        }
        guard top["format"] as? String == format else { throw ClipAnimationFormatError("$.format: this is not an OpenEditz package") }
        _ = try peekId(json)
        if let v = top["version"] {
            guard let d = v as? Double, d >= 1, d <= 1_000_000, d == d.rounded(.down) else {
                throw ClipAnimationFormatError("$.version: a whole number from 1")
            }
        }
        var p = Parsed(info: try header(top))
        guard p.info.itemCount > 0 else { throw ClipAnimationFormatError(AppLanguage.string("The package holds nothing.")) }
        guard p.info.itemCount <= maxItems else { throw ClipAnimationFormatError(Lf("The package holds more than %@ items.", "\(maxItems)")) }

        var mine: [String: ClipAnimation] = [:]
        for (i, item) in try section(top, "animations").enumerated() {
            let path = "animations[\(i)]"
            let a = try L.parse(try write(item), source: path, extraBases: mine, expectedDirection: nil)
            try claim(&p, owned, "animations", a.id, taken: L.get(a.id) != nil, path)
            mine[a.id] = a
            p.animations.append(a)
        }
        for (i, item) in try section(top, "effects").enumerated() {
            let path = "effects[\(i)]", text = try write(item)
            let s = try EffectStyleLoader.parse(text, source: path)
            try claim(&p, owned, "effects", s.id, taken: EffectStyleLoader.get(s.id) != nil, path)
            p.effects.append(text)
        }
        for (i, item) in try section(top, "transitions").enumerated() {
            let path = "transitions[\(i)]", text = try write(item)
            let s = try TransitionStyleLoader.parse(text, source: path)
            try claim(&p, owned, "transitions", s.id, taken: TransitionStyleLoader.get(s.id) != nil, path)
            p.transitions.append(text)
        }
        for (i, item) in try section(top, "textAnimations").enumerated() {
            let path = "textAnimations[\(i)]"
            let t = try parseText(item, path, mine)
            lock.lock(); let taken = texts[t.id] != nil; lock.unlock()
            try claim(&p, owned, "textAnimations", t.id, taken: taken, path)
            p.texts.append(t)
        }
        return p
    }

    private static func isHex(_ s: String) -> Bool {
        guard s.hasPrefix("#"), s.count == 7 || s.count == 9 else { return false }
        return s.dropFirst().allSatisfy { $0.isHexDigit }
    }

    private static func hex(_ m: [String: Any], _ key: String, _ path: String) throws -> String? {
        guard m[key] != nil else { return nil }
        let s = try ClipAnimationLoader.reqString(m, key, path, 9)
        guard isHex(s) else { throw ClipAnimationFormatError("\(path).\(key): a colour like #FFD60A") }
        return s
    }

    private static func animationRef(_ m: [String: Any], _ key: String, _ dir: ClipAnimation.Direction, _ path: String,
                                     _ mine: [String: ClipAnimation]) throws -> String? {
        guard m[key] != nil, !(m[key] is NSNull) else { return nil }
        let id = try ClipAnimationLoader.reqString(m, key, path, 64)
        let ok = mine[id].map { $0.direction == dir } ?? (ClipAnimationLoader.get(id, direction: dir) != nil)
        guard ok else { throw ClipAnimationFormatError("\(path).\(key): there is no '\(dir.rawValue)' animation '\(id)'") }
        return id
    }

    static func parseText(_ m: [String: Any], _ path: String, _ mine: [String: ClipAnimation]) throws -> PackageTextAnimation {
        let L = ClipAnimationLoader.self
        try L.allowKeys(m, path, ["id", "name", "names", "author", "look", "unit", "stagger", "order", "echoes", "echoGap", "echoFade", "in", "out", "loop"])
        let id = try L.reqString(m, "id", path, 64)
        guard L.isValidID(id) else { throw ClipAnimationFormatError("\(path).id: use a-z, 0-9, '-' and '_' (1 to 64 characters)") }
        let name = try L.reqString(m, "name", path, 64).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty else { throw ClipAnimationFormatError("\(path).name: required") }
        let author = try L.optString(m, "author", path, 64)
        var color: String?, outlineColor: String?
        var outlineWidth: Float = -1
        if m["look"] != nil {
            let look = try L.asObject(m["look"], "\(path).look")
            try L.allowKeys(look, "\(path).look", ["colorHex", "outlineWidth", "outlineColorHex"])
            color = try hex(look, "colorHex", "\(path).look")
            outlineColor = try hex(look, "outlineColorHex", "\(path).look")
            if look["outlineWidth"] != nil {
                let w = try L.reqNumber(look, "outlineWidth", "\(path).look")
                guard w >= 0, w <= 50 else { throw ClipAnimationFormatError("\(path).look.outlineWidth: 0 to 50") }
                outlineWidth = Float(w)
            }
        }
        let unit = m["unit"] != nil ? try L.reqString(m, "unit", path, 16) : "none"
        guard units.contains(unit) else { throw ClipAnimationFormatError("\(path).unit: none, character, word or line") }
        var stagger = 0.6
        if m["stagger"] != nil {
            stagger = try L.reqNumber(m, "stagger", path)
            guard stagger >= 0, stagger <= 0.95 else { throw ClipAnimationFormatError("\(path).stagger: 0 to 0.95") }
        }
        let order = m["order"] != nil ? try L.reqString(m, "order", path, 16) : "forward"
        guard orders.contains(order) else { throw ClipAnimationFormatError("\(path).order: forward, reverse, centerOut or random") }
        func ranged(_ key: String, _ otherwise: Double, _ min: Double, _ max: Double) throws -> Double {
            guard m[key] != nil else { return otherwise }
            let v = try L.reqNumber(m, key, path)
            guard v >= min, v <= max else { throw ClipAnimationFormatError("\(path).\(key): \(min) to \(max)") }
            return v
        }
        let echoes = try ranged("echoes", 0, 0, 5), echoGap = try ranged("echoGap", 0.1, 0.01, 0.5), echoFade = try ranged("echoFade", 0.5, 0, 1)
        guard echoes == echoes.rounded() else { throw ClipAnimationFormatError("\(path).echoes: a whole number") }
        guard echoes == 0 || unit != "none" else { throw ClipAnimationFormatError("\(path).echoes: needs a unit (character, word or line)") }
        var made = PackageTextAnimation(id: id, name: name, author: author, colorHex: color, outlineColorHex: outlineColor,
                                    outlineWidth: outlineWidth, unit: unit, stagger: Float(stagger), order: order,
                                    echoes: Int(echoes), echoGap: Float(echoGap), echoFade: Float(echoFade),
                                    inId: try animationRef(m, "in", .in, path, mine), outId: try animationRef(m, "out", .out, path, mine),
                                    loopId: try animationRef(m, "loop", .loop, path, mine))
        made.names = try StyleNames.read(m, "names", path, 64)
        return made
    }

    // MARK: Registering

    private static func register(_ p: Parsed) throws {
        let source = "package \(p.info.id)"
        for a in p.animations { try ClipAnimationLoader.registerParsed(a, builtIn: false, source: source) }
        for e in p.effects { try EffectStyleLoader.register(e, source: source) }
        for t in p.transitions { try TransitionStyleLoader.register(t, source: source) }
        lock.lock(); for t in p.texts { texts[t.id] = t }; lock.unlock()
    }
}
