import Foundation

/// Clips Grouping rules — the Swift twin of Desktop/Android `ClipGrouping.java`. Pure and generic (no UI): clips that
/// carry the same `groupId` are a group. A group needs two or more members; an id nobody else shares means "not grouped".
/// Selecting one member selects all, they move/clone/delete together, and copies never join the originals' group.
enum ClipGrouping {
    static func newId() -> String { "g-" + String(UUID().uuidString.lowercased().prefix(8)) }

    private static func has(_ id: String?) -> Bool { !(id ?? "").isEmpty }

    /// How many clips carry each id.
    static func counts<T>(_ all: [T], idOf: (T) -> String?) -> [String: Int] {
        var counts: [String: Int] = [:]
        for c in all { if let id = idOf(c), has(id) { counts[id, default: 0] += 1 } }
        return counts
    }

    static func isGrouped<T>(_ clip: T, counts: [String: Int], idOf: (T) -> String?) -> Bool {
        guard let id = idOf(clip), has(id) else { return false }
        return (counts[id] ?? 0) >= 2
    }

    /// The clip's whole group (in `all` order); just the clip itself when it is not in a group.
    static func membersOf<T>(_ clip: T, in all: [T], idOf: (T) -> String?) -> [T] {
        if let id = idOf(clip), has(id) {
            let list = all.filter { idOf($0) == id }
            if list.count >= 2 { return list }
        }
        return [clip]
    }

    /// `picked` plus every other member of the groups it touches (deduplicated, picked order first).
    static func expand<T: AnyObject>(_ picked: [T], in all: [T], idOf: (T) -> String?) -> [T] {
        var seen = Set<ObjectIdentifier>()
        var out: [T] = []
        for c in picked where seen.insert(ObjectIdentifier(c)).inserted { out.append(c) }
        let tally = counts(all, idOf: idOf)
        var wanted = Set<String>()
        for c in picked { if let id = idOf(c), has(id), (tally[id] ?? 0) >= 2 { wanted.insert(id) } }
        if wanted.isEmpty { return out }
        for c in all { if let id = idOf(c), wanted.contains(id), seen.insert(ObjectIdentifier(c)).inserted { out.append(c) } }
        return out
    }

    /// Group: every selected clip gets one fresh id. Needs two or more clips, else an empty plan.
    static func planGroup<T>(_ selection: [T]) -> [(clip: T, id: String?)] {
        guard selection.count >= 2 else { return [] }
        let id = newId()
        return selection.map { (clip: $0, id: id) }
    }

    /// Ungroup: the selected clips that really are in a group get no id; the rest of that group keeps its id.
    static func planUngroup<T>(_ selection: [T], all: [T], idOf: (T) -> String?) -> [(clip: T, id: String?)] {
        let tally = counts(all, idOf: idOf)
        return selection.filter { isGrouped($0, counts: tally, idOf: idOf) }.map { (clip: $0, id: nil) }
    }

    /// Copies (clone / paste) form their own groups: members that were copied together share a NEW id, a lone copy loses its id.
    static func remapForCopy<T>(_ copies: [T], idOf: (T) -> String?, setId: (T, String?) -> Void) {
        let inCopies = counts(copies, idOf: idOf)
        var fresh: [String: String] = [:]
        for c in copies {
            guard let id = idOf(c), has(id) else { continue }
            if (inCopies[id] ?? 0) < 2 { setId(c, nil); continue }
            if fresh[id] == nil { fresh[id] = newId() }
            setId(c, fresh[id])
        }
    }

    /// Cutting several clips of one group at once: for each clip being cut, the group id its RIGHT half must get — a new id
    /// shared by the right halves that came from the same group, or nil = keep the id it inherits (a lone right half stays
    /// in the group). Decided before the cut so that redo reproduces the same ids.
    static func rightHalfIds<T>(_ clipsBeingCut: [T], idOf: (T) -> String?) -> [String?] {
        let inHalves = counts(clipsBeingCut, idOf: idOf)
        var fresh: [String: String] = [:]
        return clipsBeingCut.map { c -> String? in
            guard let id = idOf(c), has(id), (inHalves[id] ?? 0) >= 2 else { return nil }
            if fresh[id] == nil { fresh[id] = newId() }
            return fresh[id]
        }
    }

    /// Stable hue (0...1) per group id — Swift's `hashValue` changes on every launch, this does not.
    static func hue(for id: String) -> Double {
        var h = 0
        for u in id.unicodeScalars { h = (h &* 31 &+ Int(u.value)) % 360 }
        return Double(h) / 360.0
    }
}
