import Foundation

/// A script posted as an asset (kind "script", Advanced editing, experimental). Version 1: a set of formulas for ONE clip.
///
///   { "schema": 1, "format": "openeditz-script", "name": "Wobble", "author": "...", "description": "...",
///     "formulas": { "PosY": "20 * sin(time * 6)", "Opacity": "clamp(progress * 4, 0, 1)" } }
///
/// Data only: nothing runs until the user applies it to a clip, after the warnings, and then only as formulas (Expression).
/// Same rules as ScriptAsset.java (Desktop / Android).
struct ScriptAsset {
    static let format = "openeditz-script"
    static let maxChars = 20_000
    static let maxFormulas = 8
    static let keys = ["PosX", "PosY", "ScaleX", "ScaleY", "Rot", "Opacity", Formulas.text]

    let name: String
    let author: String
    let descriptionText: String
    /// Property key -> formula, in the canonical order.
    let formulas: [(key: String, source: String)]

    struct BadScript: Error { let message: String; init(_ m: String) { message = m } }

    static func parse(_ data: Data) throws -> ScriptAsset {
        guard data.count <= maxChars * 4 else { throw BadScript("This script file is too big.") }
        guard let any = try? JSONSerialization.jsonObject(with: data), let o = any as? [String: Any] else {
            throw BadScript("This is not a script file.")
        }
        guard (o["format"] as? String) == format else { throw BadScript("This is not an OpenEditz script file.") }
        guard let schema = o["schema"] as? Int, schema == 1 else { throw BadScript("This script needs a newer version of the app.") }
        guard let f = o["formulas"] as? [String: Any], !f.isEmpty else { throw BadScript("This script has no formulas.") }
        guard f.count <= maxFormulas else { throw BadScript("This script has too many formulas.") }
        var out: [(String, String)] = []
        for key in keys {
            guard let raw = f[key] else { continue }
            guard let text = raw as? String else { throw BadScript("The formula for \(key) is not text.") }
            let src = text.trimmingCharacters(in: .whitespacesAndNewlines)
            if src.isEmpty { throw BadScript("The formula for \(key) is empty.") }
            if let problem = Formulas.check(key: key, source: src, startTime: 1, duration: 1) { throw BadScript("\(key): \(problem)") }
            out.append((key, src))
        }
        // a key this version doesn't know is refused (it would be silently dropped otherwise)
        if let unknown = f.keys.first(where: { !keys.contains($0) }) { throw BadScript("This script drives a property this version doesn't know: \(unknown).") }
        func clean(_ s: String?, _ n: Int) -> String {
            String((s ?? "").unicodeScalars.filter { !CharacterSet.controlCharacters.contains($0) || $0 == "\n" }.prefix(n).map(Character.init)).trimmingCharacters(in: .whitespacesAndNewlines)
        }
        let name = clean(o["name"] as? String, 80)
        return ScriptAsset(name: name.isEmpty ? "Script" : name, author: clean(o["author"] as? String, 80),
                           descriptionText: clean(o["description"] as? String, 500), formulas: out)
    }

    /// The formulas of a clip as a script file (nil when it has none).
    static func json(name: String, formulas: [String: String]?) -> Data? {
        guard let formulas, !formulas.isEmpty else { return nil }
        var f: [String: String] = [:]
        for k in keys { if let v = formulas[k] { f[k] = v } }
        let o: [String: Any] = ["schema": 1, "format": format, "name": name.isEmpty ? "Script" : name, "formulas": f]
        return try? JSONSerialization.data(withJSONObject: o, options: [.prettyPrinted, .sortedKeys])
    }
}

/// Lets the Assets screens (a different part of the app) apply a script to the clip that is selected in the open editor.
/// The editor sets `provider` while it is on screen and clears it when it leaves.
final class ScriptApplyBridge {
    static let shared = ScriptApplyBridge()
    struct Target { let clipName: String; let apply: (ScriptAsset) -> Void }
    var provider: (() -> Target?)?
}
