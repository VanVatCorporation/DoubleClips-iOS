import Foundation

// MARK: - Translated names in style files
//
// A style file may carry its name in other languages next to "name", so whoever makes an animation, effect, transition or text
// animation also says what it is called there. The same rules as StyleNames.java:
//
//     "name": "Bad Signal",
//     "names": { "vi": "Băng hỏng" },                                    // optional
//     "intensity": { "label": "Strength", "labels": { "vi": "Cường độ" } }   // effects: the slider's label, the same way
//
// The keys are language codes ("vi", "pt-br"). A language that isn't there shows "name".

enum StyleNames {
    static let maxLanguages = 32

    /// Reads `object[key]`; empty when the file doesn't have it.
    static func read(_ object: [String: Any], _ key: String, _ path: String, _ maxChars: Int) throws -> [String: String] {
        guard object[key] != nil else { return [:] }
        let at = "\(path).\(key)"
        let raw = try ClipAnimationLoader.asObject(object[key], at)
        guard raw.count <= maxLanguages else { throw ClipAnimationFormatError("\(at): more than \(maxLanguages) languages") }
        var out: [String: String] = [:]
        for code in raw.keys {
            guard code.range(of: "^[a-z]{2,3}(-[a-z0-9]{2,8})?$", options: .regularExpression) != nil else {
                throw ClipAnimationFormatError("\(at).\(code): use a language code such as \"vi\" or \"pt-br\"")
            }
            let name = try ClipAnimationLoader.reqString(raw, code, at, maxChars).trimmingCharacters(in: .whitespacesAndNewlines)
            guard !name.isEmpty else { throw ClipAnimationFormatError("\(at).\(code): required") }
            out[code] = name
        }
        return out
    }

    /// The name in the app's language, or nil when the file doesn't translate it.
    static func translated(_ names: [String: String]) -> String? {
        if names.isEmpty { return nil }
        let code = AppLanguage.currentCode.lowercased()
        return names[code] ?? names[String(code.prefix { $0 != "-" })]
    }

    /// The name in the app's language, else `name`.
    static func pick(_ names: [String: String], _ name: String) -> String { translated(names) ?? name }
}
