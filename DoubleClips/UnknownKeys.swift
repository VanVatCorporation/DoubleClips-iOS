import Foundation

// MARK: - Keys this build doesn't know, kept across a save
//
// A project is opened and saved by three apps. Desktop (ProjectGson.UnknownKeysFactory) and Android (UnknownKeysHolder) keep
// every JSON key they don't model and write it back; iOS used to drop them, so a project edited on iOS lost what only the
// others store (a track's mute switch, Desktop's legacy text fields, a newer build's keys...). The timeline, its tracks and
// its clips now keep them the same way: read into `unknownKeys` on load, written back unchanged on save. A key this build
// learns later stops being "unknown" by itself (it is in the type's CodingKeys).

/// A coding key with any name (to list or write keys outside a type's CodingKeys).
struct AnyCodingKey: CodingKey {
    let stringValue: String
    let intValue: Int? = nil

    init(_ name: String) { stringValue = name }
    init?(stringValue: String) { self.stringValue = stringValue }
    init?(intValue: Int) { return nil }
}

enum UnknownKeys {

    /// Every key of the object being decoded that `known` doesn't name, with its value. Never throws: a value that
    /// can't be read is simply not kept.
    static func read<K: CodingKey>(from decoder: Decoder, known: K.Type) -> [String: EditingView.JSONValue] {
        guard let all = try? decoder.container(keyedBy: AnyCodingKey.self) else { return [:] }
        var out: [String: EditingView.JSONValue] = [:]
        for key in all.allKeys where K(stringValue: key.stringValue) == nil {
            if let value = try? all.decode(EditingView.JSONValue.self, forKey: key) {
                out[key.stringValue] = value
            }
        }
        return out
    }

    /// Writes the kept keys next to the type's own (never over one of them).
    static func write<K: CodingKey>(_ keys: [String: EditingView.JSONValue], to encoder: Encoder, known: K.Type) throws {
        guard !keys.isEmpty else { return }
        var container = encoder.container(keyedBy: AnyCodingKey.self)
        for (name, value) in keys where K(stringValue: name) == nil {
            try container.encode(value, forKey: AnyCodingKey(name))
        }
    }
}
