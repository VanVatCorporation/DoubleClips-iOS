import Foundation

/// "Copy keys" / "Paste keys": a clip's keyframes as pasteboard text, `{"keyframes":[...]}`, the same on Android, desktop and iOS.
/// Pasting replaces the target's keyframes. Clips and tracks on the pasteboard are not keyframes: `parse` returns nil for them.
nonisolated enum KeyframeClipboard {
    /// The keyframes in the text, or nil when it holds none. Also reads a bare list, what the desktop's Export writes.
    static func parse(_ text: String) -> [EditingView.Keyframe]? {
        guard text.contains("\"time\""), let data = text.data(using: .utf8),
              var root = try? JSONSerialization.jsonObject(with: data) else { return nil }
        if let object = root as? [String: Any] {
            guard object["clipName"] == nil, object["type"] == nil, object["clips"] == nil, let list = object["keyframes"] else { return nil }
            root = list
        }
        guard let list = root as? [[String: Any]], !list.isEmpty, list.allSatisfy({ $0["time"] != nil && $0["value"] is [String: Any] }),
              let json = try? JSONSerialization.data(withJSONObject: list),
              let keys = try? JSONDecoder().decode([EditingView.Keyframe].self, from: json) else { return nil }
        // A keyframe that only holds properties this app doesn't know holds nothing here.
        let known = keys.filter { !($0.channels?.isEmpty ?? false) }
        return known.isEmpty ? nil : known
    }
    
    /// What the clip's keyframes become: the pasted ones, on the project's frame grid. Keyframes past the end of a shorter clip stay,
    /// as they do after a trim, so the motion up to the end is the same.
    static func pasted(_ keys: [EditingView.Keyframe], frameRate: Int) -> EditingView.AnimatedProperty {
        var out = EditingView.AnimatedProperty(keyframes: keys)
        out.sortKeyframes()
        out.reassignKeyframes(frameRate: frameRate)
        return out
    }
}
