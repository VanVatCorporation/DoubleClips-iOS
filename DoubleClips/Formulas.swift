import Foundation

/// Formulas on clip properties (Advanced editing, experimental). A clip may carry a formula for a property (`Clip.formulas`, keyed by the
/// property name: "PosX", "ScaleX", "Opacity"...; "text" for the text content). While Advanced editing is ON, the formula's result
/// replaces the property's value (plain or keyframed) everywhere the preview and the export resolve it, so they match. While it is OFF,
/// or when a formula fails, the property keeps its plain value. Same rules as Formulas.java (Desktop / Android).
///
/// Variables: time (seconds into the clip), frame (time x fps), duration, progress (time / duration, 0..1), fps, value (the property without the formula).
enum Formulas {
    static let enabledKey = "advanced_editing"
    static let unlockedKey = "advanced_editing_unlocked"
    static let warnedKey = "advanced_editing_warned"
    static let text = "text"

    /// The render thread reads these, so they sit behind a lock.
    private static let lock = NSLock()
    private static var _enabled: Bool = UserDefaults.standard.bool(forKey: Formulas.enabledKey)
    private static var _fps: Int = 30
    private static var cache: [String: Expression?] = [:]

    /// Advanced editing switch (Settings). Off = no formula is ever run.
    static var enabled: Bool {
        get { lock.lock(); defer { lock.unlock() }; return _enabled }
        set {
            lock.lock(); _enabled = newValue; lock.unlock()
            UserDefaults.standard.set(newValue, forKey: enabledKey)
        }
    }
    /// The project's frame rate (for the "frame" and "fps" variables); set when a project opens.
    static var fps: Int {
        get { lock.lock(); defer { lock.unlock() }; return _fps }
        set { lock.lock(); _fps = max(1, newValue); lock.unlock() }
    }

    private static func compiled(_ source: String) -> Expression? {
        lock.lock(); defer { lock.unlock() }
        if let c = cache[source] { return c }
        if cache.count >= 512 { cache.removeAll() }
        let e = try? Expression.compile(source)
        cache[source] = .some(e)
        return e
    }

    static func get(_ formulas: [String: String]?, _ key: String) -> String? {
        guard let f = formulas?[key], !f.trimmingCharacters(in: .whitespaces).isEmpty else { return nil }
        return f
    }

    static func hasAny(_ formulas: [String: String]?) -> Bool { !(formulas ?? [:]).isEmpty }

    /// Sets (or, with nil / blank, removes) a formula.
    static func set(_ formulas: inout [String: String]?, _ key: String, _ source: String?) {
        let t = source?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if t.isEmpty {
            formulas?[key] = nil
            if formulas?.isEmpty == true { formulas = nil }
            return
        }
        if formulas == nil { formulas = [:] }
        formulas?[key] = t
    }

    private static func variables(startTime: Float, duration: Float, at globalTime: Float, value: Double) -> [String: ExprValue] {
        let time = Double(max(0, globalTime - startTime))
        let dur = Double(duration)
        let f = fps
        return [
            "time": .number(time),
            "frame": .number((time * Double(f)).rounded(.toNearestOrAwayFromZero)),
            "duration": .number(dur),
            "progress": .number(dur > 0 ? max(0, min(1, time / dur)) : 0),
            "fps": .number(Double(f)),
            "value": .number(value),
        ]
    }

    /// The property's value at this (global) time: the formula's result, or `plain` (no formula, the setting is off, or it fails).
    static func number(_ formulas: [String: String]?, key: String, startTime: Float, duration: Float,
                       at globalTime: Float, plain: Float) -> Float {
        guard enabled, let src = get(formulas, key), let e = compiled(src) else { return plain }
        guard let d = try? e.evalNumber(variables(startTime: startTime, duration: duration, at: globalTime, value: Double(plain))) else { return plain }
        return Float(d)
    }

    /// The text at this (global) time: the formula's text, or `plain`.
    static func text(_ formulas: [String: String]?, startTime: Float, duration: Float, at globalTime: Float, plain: String) -> String {
        guard enabled, let src = get(formulas, text), let e = compiled(src) else { return plain }
        return (try? e.evalString(variables(startTime: startTime, duration: duration, at: globalTime, value: 0))) ?? plain
    }

    /// Checks a formula the way the editor runs it (a trial run at the clip's start). nil = fine, else a message for the user.
    static func check(key: String, source: String, startTime: Float, duration: Float) -> String? {
        let t = source.trimmingCharacters(in: .whitespacesAndNewlines)
        if t.isEmpty { return nil }
        do {
            let e = try Expression.compile(t)
            let known: Set<String> = ["time", "frame", "duration", "progress", "fps", "value"]
            for n in e.names where !known.contains(n) {
                return "Unknown name '\(n)'. Use time, frame, duration, progress, fps or value."
            }
            let v = variables(startTime: startTime, duration: duration, at: startTime, value: 0)
            if key == text { _ = try e.evalString(v) } else { _ = try e.evalNumber(v) }
            return nil
        } catch {
            return (error as? ExprError)?.description ?? "The formula can't be run."
        }
    }
}
