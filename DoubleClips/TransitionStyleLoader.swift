import Foundation

// MARK: - Transition styles as JSON (iOS only)
//
// A transition style is a DATA file in `animations/transitions/<id>.json`, built from the same channels and the
// same three curve kinds as a clip animation (ClipAnimationLoader), so nothing in it can execute anything:
//
//   {
//     "schema": 1,
//     "id": "glitchblur",              // [a-z0-9_-]{1,64}: the transition's style key (what the knot stores)
//     "name": "Glitch Blur",
//     "names": { "vi": "Nhiễu mờ" },    // optional, the name in other languages (StyleNames)
//     "description": "...",            // optional, 256 characters at most
//     "defaultDuration": 1.1,          // optional, seconds, (0, 30]; default 0.5
//     "cut": 0.76,                     // where A is replaced by B, 0.05 ... 0.95 of the window (default 0.5)
//     "mode": "cut",                   // optional: "cut" (default) draws ONE picture, A before the cut and B after it;
//                                      //   "layers" draws BOTH for the whole window, B over A (slides, cross fades); `cut` is ignored;
//                                      //   "crop" draws ONE picture through a mask shape, A before `cut` and B after, the rest black (circle / rect crop);
//                                      //   "mask" draws both and reveals B through a mask: "mask": { "shape": "wipe", "reveal": curve, ... }
//                                      //   (shapes and parameters in EditingView+TransitionMask.swift); `from` / `to` are then optional
//     "top": "from",                   // optional, mode "layers" only: which picture lies on top, "to" (default) or "from"
//     "referenceFrames": 100,          // only needed by "frames" knots
//     "from": { "channels": { ... } }, // the look of A, curves over the WHOLE window (p = 0 ... 1); A is drawn for p < cut
//     "to":   { "channels": { ... } }  // the look of B, same p; B is drawn for p >= cut
//   }
//
// In mode "cut" there is no cross dissolve: one of the two pictures is drawn at any moment, each through the normal clip
// pipeline with its side's channels applied on top of the clip's own properties AND its In / Out animation
// (additive channels add, multiplicative ones multiply: ClipAnimationFrame.merged). So a style is just "what
// happens to A before the cut, what happens to B after it".
//
// Validation is the clip-animation one (strict JSON, bounded size, unknown keys / channels rejected, values inside
// the channel's range). A bad file throws `ClipAnimationFormatError` and registers nothing.

final class TransitionStyle {
    let id: String
    /// The "name" of the file, in English.
    let baseName: String
    /// The name in other languages (StyleNames); set by the loader.
    var names: [String: String] = [:]
    /// The name in the app's language when the file has it.
    var name: String { StyleNames.pick(names, baseName) }
    let defaultDuration: Float
    /// Window progress at which the picture switches from A to B.
    let cut: Double
    /// The look of A (evaluated over the whole window).
    let from: ClipAnimation
    /// The look of B (evaluated over the whole window).
    let to: ClipAnimation
    /// true = mode "layers": A and B are both drawn for the whole window (B over A) instead of switching at `cut`.
    let layers: Bool
    /// mode "layers": A lies over B (A leaves and uncovers B) instead of B over A.
    let fromOnTop: Bool
    /// mode "mask": the shape that reveals B over A.
    let mask: EffectFilter?
    /// mode "crop": the mask's shape is the window onto the picture (A before `cut`, B after), the rest is black.
    let crop: Bool
    
    /// Where a picker's still picture is taken: a hard cut just before it (at the cut it is often all black or white),
    /// else with both pictures showing. Same rule as Android and desktop.
    var stillProgress: Double { layers ? 0.4 : (mask == nil || crop ? cut * 0.72 : 0.5) }
    
    init(id: String, name: String, defaultDuration: Float, cut: Double, from: ClipAnimation, to: ClipAnimation,
         layers: Bool = false, mask: EffectFilter? = nil, crop: Bool = false, fromOnTop: Bool = false) {
        self.id = id
        self.baseName = name
        self.defaultDuration = defaultDuration
        self.cut = cut
        self.from = from
        self.to = to
        self.layers = layers
        self.fromOnTop = fromOnTop
        self.mask = mask
        self.crop = crop
    }
}

enum TransitionStyleLoader {
    
    /// Folder inside the bundled `animations` folder.
    static let assetFolder = "transitions"
    
    private static let lock = NSLock()
    private static var styles: [String: TransitionStyle] = [:]
    private static var builtInsLoaded = false
    
    // MARK: Lookup (thread-safe: the compositor reads it on its render queue)
    
    /// Where the package editor keeps the transition it is previewing: no file can have this id, and `list()` leaves it out.
    static let draftID = "~draft"
    static func putDraft(_ style: TransitionStyle) { lock.lock(); styles[draftID] = style; lock.unlock() }
    
    /// The data-driven style stored under this (normalized) key, or nil when the key is a hard-coded style.
    static func get(_ id: String?) -> TransitionStyle? {
        guard let id, !id.isEmpty else { return nil }
        lock.lock()
        let loaded = builtInsLoaded
        lock.unlock()
        if !loaded { ClipAnimationStore.loadAll() }       // idempotent; ends up in `loadBuiltIns()` below
        lock.lock(); defer { lock.unlock() }
        return styles[id]
    }
    
    static func list() -> [TransitionStyle] {
        lock.lock(); defer { lock.unlock() }
        return styles.filter { $0.key != draftID }.values.sorted { $0.id < $1.id }
    }
    
    // MARK: Loading the bundled files
    
    /// Reads `animations/transitions/*.json` from the app bundle. Idempotent. Returns one message per bad file.
    @discardableResult
    static func loadBuiltIns() -> [String] {
        lock.lock()
        if builtInsLoaded { lock.unlock(); return [] }
        lock.unlock()
        
        var errors: [String] = []
        let files = ClipAnimationStore.bundledFiles(.transition, folder: assetFolder)
        var fromBundle: [String] = []
        for url in files {
            let label = "transitions/\(url.lastPathComponent)"
            do {
                let text = try String(contentsOf: url, encoding: .utf8)
                try register(text, source: label)
                fromBundle.append(url.lastPathComponent)
            } catch let error as ClipAnimationFormatError {
                errors.append(error.message)               // a bad bundle file: the embedded copy below takes over
            } catch {
                errors.append("\(label): can't read file: \(error.localizedDescription)")
            }
        }
        // Embedded copies for every style the bundle didn't provide (or provided broken).
        var fromDefaults: [String] = []
        for (id, text) in TransitionStyleDefaults.json.sorted(by: { $0.key < $1.key }) {
            lock.lock(); let have = styles[id] != nil; lock.unlock()
            if have { continue }
            do {
                try register(text, source: "built-in \(id)")
                fromDefaults.append(id)
            } catch let error as ClipAnimationFormatError {
                errors.append(error.message)
            } catch {
                errors.append("built-in \(id): \(error.localizedDescription)")
            }
        }
        print("[TransitionStyles] from bundle files: \(fromBundle); from embedded copies: \(fromDefaults); problems: \(errors)")
        lock.lock(); builtInsLoaded = true; lock.unlock()
        return errors
    }
    
    /// Parses, validates and registers one file (replacing a style with the same id).
    static func register(_ json: String, source: String) throws {
        let style = try parse(json, source: source)
        lock.lock(); styles[style.id] = style; lock.unlock()
    }
    
    // MARK: Parse + validate
    
    private static let topKeys: Set<String> = [
        "schema", "id", "name", "names", "description", "author", "defaultDuration", "cut", "mode", "referenceFrames", "from", "to", "mask", "top"
    ]
    
    static func parse(_ json: String, source: String) throws -> TransitionStyle {
        do {
            return try parseInternal(json)
        } catch let error as ClipAnimationFormatError {
            throw ClipAnimationFormatError(source.isEmpty ? error.message : source + ": " + error.message)
        }
    }
    
    private static func parseInternal(_ json: String) throws -> TransitionStyle {
        typealias L = ClipAnimationLoader
        if json.count > L.maxJSONChars {
            throw ClipAnimationFormatError("file is larger than \(L.maxJSONChars) characters")
        }
        let top = try L.parseObject(json)
        try L.allowKeys(top, "$", topKeys)
        
        let schema = try L.reqNumber(top, "schema", "$")
        guard schema == Double(L.supportedSchema) else {
            throw ClipAnimationFormatError("$.schema: unsupported schema \(L.fmt(schema)) (this app reads \(L.supportedSchema))")
        }
        let id = try L.reqString(top, "id", "$", 64)
        guard L.isValidID(id), id != "none" else {
            throw ClipAnimationFormatError("$.id: must be 1-64 characters of a-z 0-9 _ - and not 'none'")
        }
        var name = try L.optString(top, "name", "$", 64)
        if name == nil || name!.isEmpty { name = id }
        _ = try L.optString(top, "description", "$", 256)
        _ = try L.optString(top, "author", "$", 256)
        
        var duration = L.defaultDurationFallback
        if top["defaultDuration"] != nil {
            duration = try L.reqNumber(top, "defaultDuration", "$")
            guard duration > 0 && duration <= L.maxDefaultDuration else {
                throw ClipAnimationFormatError("$.defaultDuration: must be > 0 and <= \(Int(L.maxDefaultDuration)) seconds")
            }
        }
        var cut = 0.5
        if top["cut"] != nil {
            cut = try L.reqNumber(top, "cut", "$")
            guard cut >= 0.05 && cut <= 0.95 else {
                throw ClipAnimationFormatError("$.cut: must be between 0.05 and 0.95")
            }
        }
        var layers = false
        var maskMode = false
        var cropMode = false
        if top["mode"] != nil {
            let mode = try L.reqString(top, "mode", "$", 16)
            guard mode == "cut" || mode == "layers" || mode == "mask" || mode == "crop" else {
                throw ClipAnimationFormatError("$.mode: must be \"cut\", \"layers\", \"mask\" or \"crop\"")
            }
            layers = mode == "layers"
            cropMode = mode == "crop"
            maskMode = mode == "mask" || mode == "crop"
        }
        var fromOnTop = false
        if top["top"] != nil {
            let side = try L.reqString(top, "top", "$", 16)
            guard layers else { throw ClipAnimationFormatError("$.top: only allowed with \"mode\": \"layers\"") }
            guard side == "from" || side == "to" else { throw ClipAnimationFormatError("$.top: must be \"from\" or \"to\"") }
            fromOnTop = side == "from"
        }
        var referenceFrames = 0
        if top["referenceFrames"] != nil {
            let rf = try L.reqNumber(top, "referenceFrames", "$")
            guard rf == rf.rounded(), rf >= 1, rf <= 10000 else {
                throw ClipAnimationFormatError("$.referenceFrames: must be a whole number 1-10000")
            }
            referenceFrames = Int(rf)
        }
        
        func side(_ key: String, direction: ClipAnimation.Direction) throws -> ClipAnimation {
            let path = "$.\(key)"
            if top[key] == nil && maskMode {
                // Mask styles may leave a side out: that clip is drawn as it is.
                return ClipAnimation(id: "\(id).\(key)", name: name!, direction: direction, defaultDuration: Float(duration),
                                     curves: [:], reversed: false, referenceFrames: referenceFrames)
            }
            let object = try L.asObject(top[key], path)
            try L.allowKeys(object, path, ["channels"])
            let channelObjects = try L.asObject(object["channels"], "\(path).channels")
            guard !channelObjects.isEmpty else {
                throw ClipAnimationFormatError("\(path).channels: at least one channel is required")
            }
            var curves: [ClipAnimation.Channel: ClipAnimation.Curve] = [:]
            for (channelKey, value) in channelObjects {
                let channelPath = "\(path).channels.\(channelKey)"
                guard let channel = ClipAnimation.Channel.fromJSON(channelKey) else {
                    throw ClipAnimationFormatError("\(channelPath): unknown channel")
                }
                curves[channel] = try L.parseCurve(try L.asObject(value, channelPath), channel, referenceFrames, channelPath)
            }
            return ClipAnimation(id: "\(id).\(key)", name: name!, direction: direction, defaultDuration: Float(duration),
                                 curves: curves, reversed: false, referenceFrames: referenceFrames)
        }
        
        var mask: EffectFilter? = nil
        if top["mask"] != nil {
            guard maskMode else { throw ClipAnimationFormatError("$.mask: only allowed with \"mode\": \"mask\"") }
            mask = try EffectFilterOps.parseMask(top["mask"], path: "$.mask")
        } else if maskMode {
            throw ClipAnimationFormatError("$.mask: required when \"mode\" is \"mask\"")
        }
        let made = TransitionStyle(id: id, name: name!, defaultDuration: Float(duration), cut: cut,
                               from: try side("from", direction: .out), to: try side("to", direction: .in),
                               layers: layers, mask: mask, crop: cropMode, fromOnTop: fromOnTop)
        made.names = try StyleNames.read(top, "names", "$", 64)
        return made
    }
}
