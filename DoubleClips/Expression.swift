import Foundation

// The expression language of Advanced editing (experimental): a formula that returns ONE value for a property such as a text, a position,
// a scale or an opacity, from variables the editor provides (frame, time, ...). Same rules as Expression.java on Android / Desktop;
// both run the shared test vectors in expression-tests.tsv.
//
// Python-flavoured, but NOT Python: no statements, loops, attributes, lists, files or network. The only things a formula can touch are its
// variables and the whitelisted functions; it is stopped by hard limits (source length, nesting, evaluation steps, text length).
// Deterministic: same variables, same result, so preview == export.
//
//   literals   12  3.5  1e3  "text"  'text'  True  False  None
//   operators  **  - (unary)  * / // %  + -  == != < <= > >=  not  and  or  a if cond else b
//   functions  abs min max round floor ceil sqrt sin cos tan atan2 pow clamp lerp smoothstep random str int float len upper lower pad format substr
//   constants  pi

/// An object a script can reach (v2). Values crossing this boundary are ExprValue; throw ExprError (no column) for anything unknown or read-only.
protocol ExprHost: AnyObject {
    var hostType: String { get }
    func get(_ name: String) throws -> ExprValue
    func set(_ name: String, _ value: ExprValue) throws
    func call(_ name: String, _ args: [ExprValue]) throws -> ExprValue
}

enum ExprValue: Equatable {
    case number(Double)
    case string(String)
    case bool(Bool)
    case none
    case object(ExprHost)

    static func == (l: ExprValue, r: ExprValue) -> Bool {
        switch (l, r) {
        case (.number(let a), .number(let b)): return a == b
        case (.string(let a), .string(let b)): return a == b
        case (.bool(let a), .bool(let b)): return a == b
        case (.none, .none): return true
        case (.object(let a), .object(let b)): return a === b
        default: return false
        }
    }
}

struct ExprError: Error, CustomStringConvertible {
    let message: String
    let column: Int   // 0-based, -1 when unknown
    init(_ message: String, _ column: Int = -1) { self.message = message; self.column = column }
    var description: String { column >= 0 ? "\(message) (at \(column + 1))" : message }
}

final class Expression {
    static let maxSource = 1000
    static let maxNodes = 400
    static let maxDepth = 40
    static let maxSteps = 20_000
    static let maxString = 1000

    let source: String
    /// Variable names the formula uses (so the editor can say "unknown name 'frme'" before running).
    let names: [String]
    private let root: Node

    private init(source: String, root: Node, names: [String]) { self.source = source; self.root = root; self.names = names }

    static func compile(_ source: String) throws -> Expression {
        if source.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { throw ExprError("The formula is empty.") }
        if source.unicodeScalars.count > maxSource { throw ExprError("The formula is longer than \(maxSource) characters.") }
        let p = try Parser(source)
        let root = try p.parseAll()
        return Expression(source: source, root: root, names: p.names)
    }

    func eval(_ vars: [String: ExprValue]) throws -> ExprValue {
        let c = Ctx(vars, nil)
        return try root.eval(c)
    }

    /// A step budget shared by every expression of one script run.
    final class Budget {
        let max: Int
        var used = 0
        init(_ max: Int) { self.max = max }
    }

    /// Same, but the steps count against a budget shared with the rest of a script.
    func eval(_ vars: [String: ExprValue], budget: Budget) throws -> ExprValue {
        return try root.eval(Ctx(vars, budget))
    }

    func evalNumber(_ vars: [String: ExprValue]) throws -> Double {
        let v = try eval(vars)
        switch v {
        case .number(let d):
            if d.isNaN || d.isInfinite { throw ExprError("The result is not a finite number.") }
            return d
        case .bool(let b): return b ? 1 : 0
        default: throw ExprError("This formula must return a number, not \(Expression.typeName(v)).")
        }
    }

    func evalString(_ vars: [String: ExprValue]) throws -> String {
        let v = try eval(vars)
        if case .string(let s) = v { return s }
        return Expression.str(v)
    }

    // MARK: text of values

    /// What str() gives: whole numbers without ".0", others up to 6 decimals without trailing zeros.
    static func str(_ v: ExprValue) -> String {
        switch v {
        case .none: return "None"
        case .bool(let b): return b ? "True" : "False"
        case .string(let s): return s
        case .object(let h): return "<" + h.hostType + ">"
        case .number(let d): return number(d)
        }
    }

    static func number(_ d: Double) -> String {
        if d.isNaN { return "nan" }
        if d.isInfinite { return d > 0 ? "inf" : "-inf" }
        if d == d.rounded(.toNearestOrEven) && abs(d) < 1e15 { return String(Int64(d)) }
        return fixed(d, 6, trim: true)
    }

    /// d with exactly `decimals` decimals (half away from zero, on the shortest decimal text of d, like Java), optionally trimmed.
    static func fixed(_ d: Double, _ decimals: Int, trim: Bool) -> String {
        if d.isNaN || d.isInfinite { return number(d) }
        let neg = d < 0
        var text = "\(abs(d))"
        var exp = 0
        if let e = text.firstIndex(where: { $0 == "e" || $0 == "E" }) {
            exp = Int(text[text.index(after: e)...].replacingOccurrences(of: "+", with: "")) ?? 0
            text = String(text[..<e])
        }
        var intPart = text, fracPart = ""
        if let dot = text.firstIndex(of: ".") {
            intPart = String(text[..<dot])
            fracPart = String(text[text.index(after: dot)...])
        }
        var digits = Array((intPart + fracPart).utf8).map { Int($0) - 48 }
        var point = intPart.count + exp           // digits before the decimal point
        if point < 0 { digits = Array(repeating: 0, count: -point) + digits; point = 0 }
        if point > digits.count { digits += Array(repeating: 0, count: point - digits.count) }
        let keep = point + decimals
        var roundUp = false
        if keep < digits.count { roundUp = digits[keep] >= 5; digits = Array(digits[..<keep]) }
        else if keep > digits.count { digits += Array(repeating: 0, count: keep - digits.count) }
        if roundUp {
            var i = digits.count - 1
            while i >= 0 {
                if digits[i] == 9 { digits[i] = 0; i -= 1 } else { digits[i] += 1; break }
            }
            if i < 0 { digits.insert(1, at: 0); point += 1 }
        }
        var whole = digits[..<point].map { String($0) }.joined()
        if whole.isEmpty { whole = "0" }
        let frac = digits[point...].map { String($0) }.joined()
        var s = frac.isEmpty ? whole : whole + "." + frac
        if trim && s.contains(".") {
            while s.hasSuffix("0") { s.removeLast() }
            if s.hasSuffix(".") { s.removeLast() }
        }
        if neg && s.contains(where: { $0 != "0" && $0 != "." }) { s = "-" + s }
        return s
    }

    private static func typeName(_ v: ExprValue) -> String {
        switch v {
        case .none: return "None"
        case .bool: return "a boolean"
        case .string: return "a string"
        case .object(let h): return "an object (" + h.hostType + ")"
        case .number: return "a number"
        }
    }

    // MARK: evaluation

    public final class Ctx {
        let vars: [String: ExprValue]
        let budget: Budget?
        var steps = 0
        init(_ vars: [String: ExprValue], _ budget: Budget?) { self.vars = vars; self.budget = budget }
        func step(_ col: Int) throws {
            if let b = budget {
                b.used += 1
                if b.used > b.max { throw ExprError("The script is too long to run.", col) }
                return
            }
            steps += 1
            if steps > Expression.maxSteps { throw ExprError("The formula is too long to run.", col) }
        }
    }

    fileprivate indirect enum Node {
        case lit(ExprValue, Int)
        case name(String, Int)
        case unary(String, Node, Int)
        case binary(String, Node, Node, Int)
        case cond(Node, Node, Node, Int)     // then, test, otherwise
        case call(String, [Node], Int)
        case attr(Node, String, Int)
        case method(Node, String, [Node], Int)

        var col: Int {
            switch self {
            case .lit(_, let c), .name(_, let c), .unary(_, _, let c), .binary(_, _, _, let c), .cond(_, _, _, let c), .call(_, _, let c), .attr(_, _, let c), .method(_, _, _, let c): return c
            }
        }

        func eval(_ c: Ctx) throws -> ExprValue {
            switch self {
            case .lit(let v, let col):
                try c.step(col); return v
            case .name(let n, let col):
                try c.step(col)
                if n == "pi" { return .number(Double.pi) }
                guard let v = c.vars[n] else { throw ExprError("Unknown name '\(n)'.", col) }
                return v
            case .unary(let op, let a, let col):
                try c.step(col)
                let v = try a.eval(c)
                if op == "not" { return .bool(!Expression.truthy(v)) }
                return .number(-(try Expression.num(v, col)))
            case .cond(let then, let test, let other, let col):
                try c.step(col)
                return try Expression.truthy(test.eval(c)) ? then.eval(c) : other.eval(c)
            case .call(let fn, let args, let col):
                try c.step(col)
                var vals: [ExprValue] = []
                for a in args { vals.append(try a.eval(c)) }
                return try Expression.callFn(fn, vals, col)
            case .attr(let target, let name, let col):
                try c.step(col)
                let h = try Expression.hostOf(try target.eval(c), name, col)
                do { return try h.get(name) } catch let e as ExprError { throw Expression.at(e, col) }
            case .method(let target, let name, let args, let col):
                try c.step(col)
                let h = try Expression.hostOf(try target.eval(c), name, col)
                var vals: [ExprValue] = []
                for a in args { vals.append(try a.eval(c)) }
                do { return try h.call(name, vals) } catch let e as ExprError { throw Expression.at(e, col) }
            case .binary(let op, let a, let b, let col):
                try c.step(col)
                if op == "and" { let l = try a.eval(c); return try Expression.truthy(l) ? b.eval(c) : l }
                if op == "or" { let l = try a.eval(c); return try Expression.truthy(l) ? l : b.eval(c) }
                let l = try a.eval(c), r = try b.eval(c)
                return try Expression.binaryOp(op, l, r, col)
            }
        }
    }

    fileprivate static func hostOf(_ v: ExprValue, _ what: String, _ col: Int) throws -> ExprHost {
        if case .object(let h) = v { return h }
        throw ExprError("Cannot use .\(what) on \(typeName(v)).", col)
    }

    fileprivate static func at(_ e: ExprError, _ col: Int) -> ExprError {
        return e.column >= 0 ? e : ExprError(e.message, col)
    }

    static func truthy(_ v: ExprValue) -> Bool {
        switch v {
        case .object: return true
        case .none: return false
        case .bool(let b): return b
        case .string(let s): return !s.isEmpty
        case .number(let d): return d != 0
        }
    }

    private static func equal(_ l: ExprValue, _ r: ExprValue) -> Bool {
        switch (l, r) {
        case (.none, .none): return true
        case (.none, _), (_, .none): return false
        case (.bool(let a), .bool(let b)): return a == b
        case (.bool(let a), .number(let d)), (.number(let d), .bool(let a)): return d == (a ? 1 : 0)
        case (.string(let a), .string(let b)): return a.unicodeScalars.elementsEqual(b.unicodeScalars)
        case (.number(let a), .number(let b)): return a == b
        case (.object(let a), .object(let b)): return a === b
        default: return false
        }
    }

    fileprivate static func num(_ v: ExprValue, _ col: Int) throws -> Double {
        switch v {
        case .number(let d): return d
        case .bool(let b): return b ? 1 : 0
        default: throw ExprError("Expected a number but got \(typeName(v)).", col)
        }
    }

    private static func text(_ v: ExprValue, _ col: Int) throws -> String {
        if case .string(let s) = v { return s }
        throw ExprError("Expected text but got \(typeName(v)).", col)
    }

    private static func limit(_ s: String, _ col: Int) throws -> String {
        if s.unicodeScalars.count > maxString { throw ExprError("The text would be longer than \(maxString) characters.", col) }
        return s
    }

    private static func compareScalars(_ a: String, _ b: String) -> Int {
        let x = Array(a.unicodeScalars), y = Array(b.unicodeScalars)
        var i = 0
        while i < x.count && i < y.count {
            if x[i] != y[i] { return x[i].value < y[i].value ? -1 : 1 }
            i += 1
        }
        return x.count == y.count ? 0 : (x.count < y.count ? -1 : 1)
    }

    private static func binaryOp(_ op: String, _ l: ExprValue, _ r: ExprValue, _ col: Int) throws -> ExprValue {
        switch op {
        case "==": return .bool(equal(l, r))
        case "!=": return .bool(!equal(l, r))
        case "<", "<=", ">", ">=":
            var cmp: Int
            if case .string(let a) = l, case .string(let b) = r { cmp = compareScalars(a, b) }
            else {
                var bad = false
                switch l { case .string, .none: bad = true; default: break }
                switch r { case .string, .none: bad = true; default: break }
                if bad { throw ExprError("Can't compare \(typeName(l)) with \(typeName(r)).", col) }
                let x = try num(l, col), y = try num(r, col)
                cmp = x < y ? -1 : (x > y ? 1 : 0)
            }
            switch op {
            case "<": return .bool(cmp < 0)
            case "<=": return .bool(cmp <= 0)
            case ">": return .bool(cmp > 0)
            default: return .bool(cmp >= 0)
            }
        case "+":
            if case .string(let a) = l, case .string(let b) = r { return .string(try limit(a + b, col)) }
            if case .string = l { throw ExprError("Can't add \(typeName(l)) and \(typeName(r)); use str() to turn the number into text.", col) }
            if case .string = r { throw ExprError("Can't add \(typeName(l)) and \(typeName(r)); use str() to turn the number into text.", col) }
            return .number(try num(l, col) + num(r, col))
        case "-": return .number(try num(l, col) - num(r, col))
        case "*":
            var str: String? = nil
            var other: ExprValue = r
            if case .string(let s) = l { str = s; other = r } else if case .string(let s) = r { str = s; other = l }
            if let s = str {
                if case .string = other { throw ExprError("Can't multiply two strings.", col) }
                let times = try num(other, col)
                if times <= 0 { return .string("") }
                if times * Double(s.unicodeScalars.count) > Double(maxString) { throw ExprError("The text would be longer than \(maxString) characters.", col) }
                return .string(String(repeating: s, count: Int(times)))
            }
            return .number(try num(l, col) * num(r, col))
        case "/":
            let d = try num(r, col)
            if d == 0 { throw ExprError("Division by zero.", col) }
            return .number(try num(l, col) / d)
        case "//":
            let d = try num(r, col)
            if d == 0 { throw ExprError("Division by zero.", col) }
            return .number((try num(l, col) / d).rounded(.down))
        case "%":
            let d = try num(r, col)
            if d == 0 { throw ExprError("Division by zero.", col) }
            let x = try num(l, col)
            return .number(x - (x / d).rounded(.down) * d)
        case "**":
            let p = pow(try num(l, col), try num(r, col))
            if p.isNaN || p.isInfinite { throw ExprError("The power is not a finite number.", col) }
            return .number(p)
        default: throw ExprError("Unknown operator \(op)", col)
        }
    }

    // MARK: functions

    fileprivate static let known: Set<String> = ["abs", "min", "max", "round", "floor", "ceil", "sqrt", "sin", "cos", "tan", "atan2", "pow",
                                                 "clamp", "lerp", "smoothstep", "random", "str", "int", "float", "len", "upper", "lower",
                                                 "pad", "format", "substr"]

    private static func arity(_ fn: String, _ a: [ExprValue], _ lo: Int, _ hi: Int, _ col: Int) throws {
        if a.count < lo || a.count > hi {
            throw ExprError("\(fn)() takes \(lo == hi ? String(lo) : "\(lo) to \(hi)") argument\(hi == 1 ? "" : "s").", col)
        }
    }

    private static func finite(_ d: Double, _ fn: String, _ col: Int) throws -> ExprValue {
        if d.isNaN || d.isInfinite { throw ExprError("\(fn)() is not a finite number here.", col) }
        return .number(d)
    }

    private static func parseNumber(_ s: String, _ col: Int, whole: Bool) throws -> ExprValue {
        let t = s.trimmingCharacters(in: .whitespacesAndNewlines)
        let ok = t.range(of: "^[+-]?(\\d+(\\.\\d*)?|\\.\\d+)([eE][+-]?\\d+)?$", options: .regularExpression) != nil
        guard ok, let d = Double(t), !d.isInfinite else { throw ExprError("Can't turn \"\(s)\" into a number.", col) }
        return .number(whole ? (d < 0 ? d.rounded(.up) : d.rounded(.down)) : d)
    }

    /// A repeatable "random" in [0, 1): the same seed gives the same value (an integer hash, identical on every platform).
    static func random(_ seed: Double) -> Double {
        var h = UInt32(truncatingIfNeeded: Int64(seed.rounded(.down)))
        h ^= h >> 16
        h = h &* 0x7feb352d
        h ^= h >> 15
        h = h &* 0x846ca68b
        h ^= h >> 16
        return Double(h & 0xFFFFFF) / 16777216.0
    }

    fileprivate static func callFn(_ fn: String, _ a: [ExprValue], _ col: Int) throws -> ExprValue {
        switch fn {
        case "abs": try arity(fn, a, 1, 1, col); return .number(abs(try num(a[0], col)))
        case "floor": try arity(fn, a, 1, 1, col); return .number((try num(a[0], col)).rounded(.down))
        case "ceil": try arity(fn, a, 1, 1, col); return .number((try num(a[0], col)).rounded(.up))
        case "sqrt":
            try arity(fn, a, 1, 1, col)
            let x = try num(a[0], col)
            if x < 0 { throw ExprError("sqrt() of a negative number.", col) }
            return .number(x.squareRoot())
        case "sin": try arity(fn, a, 1, 1, col); return .number(sin(try num(a[0], col)))
        case "cos": try arity(fn, a, 1, 1, col); return .number(cos(try num(a[0], col)))
        case "tan": try arity(fn, a, 1, 1, col); return try finite(tan(try num(a[0], col)), fn, col)
        case "atan2": try arity(fn, a, 2, 2, col); return .number(atan2(try num(a[0], col), try num(a[1], col)))
        case "pow": try arity(fn, a, 2, 2, col); return try finite(pow(try num(a[0], col), try num(a[1], col)), fn, col)
        case "min", "max":
            try arity(fn, a, 2, 16, col)
            var best = try num(a[0], col)
            for i in 1..<a.count {
                let x = try num(a[i], col)
                best = fn == "min" ? Swift.min(best, x) : Swift.max(best, x)
            }
            return .number(best)
        case "round":
            try arity(fn, a, 1, 2, col)
            let x = try num(a[0], col)
            let n = a.count == 2 ? Int(Swift.max(0, Swift.min(6, try num(a[1], col)))) : 0
            let f = pow(10.0, Double(n))
            return .number(((abs(x) * f + 0.5).rounded(.down)) / f * (x < 0 ? -1 : 1))
        case "clamp":
            try arity(fn, a, 3, 3, col)
            return .number(Swift.max(try num(a[1], col), Swift.min(try num(a[2], col), try num(a[0], col))))
        case "lerp":
            try arity(fn, a, 3, 3, col)
            let x = try num(a[0], col), y = try num(a[1], col), t = try num(a[2], col)
            return .number(x + (y - x) * t)
        case "smoothstep":
            try arity(fn, a, 3, 3, col)
            let e0 = try num(a[0], col), e1 = try num(a[1], col), x = try num(a[2], col)
            if e0 == e1 { return .number(x < e0 ? 0 : 1) }
            let t = Swift.max(0, Swift.min(1, (x - e0) / (e1 - e0)))
            return .number(t * t * (3 - 2 * t))
        case "random": try arity(fn, a, 1, 1, col); return .number(random(try num(a[0], col)))
        case "str": try arity(fn, a, 1, 1, col); return .string(try limit(str(a[0]), col))
        case "int":
            try arity(fn, a, 1, 1, col)
            if case .string(let s) = a[0] { return try parseNumber(s, col, whole: true) }
            let x = try num(a[0], col)
            return .number(x < 0 ? x.rounded(.up) : x.rounded(.down))
        case "float":
            try arity(fn, a, 1, 1, col)
            if case .string(let s) = a[0] { return try parseNumber(s, col, whole: false) }
            return .number(try num(a[0], col))
        case "len": try arity(fn, a, 1, 1, col); return .number(Double(try text(a[0], col).unicodeScalars.count))
        case "upper": try arity(fn, a, 1, 1, col); return .string(try text(a[0], col).uppercased())
        case "lower": try arity(fn, a, 1, 1, col); return .string(try text(a[0], col).lowercased())
        case "pad":
            try arity(fn, a, 2, 3, col)
            let s = str(a[0])
            let width = Int(Swift.max(0, Swift.min(Double(maxString), try num(a[1], col))))
            let fill = try (a.count == 3 ? text(a[2], col) : "0")
            if fill.unicodeScalars.count != 1 { throw ExprError("pad() fills with exactly one character.", col) }
            let missing = Swift.max(0, width - s.unicodeScalars.count)
            return .string(try limit(String(repeating: fill, count: missing) + s, col))
        case "format":
            try arity(fn, a, 2, 2, col)
            return .string(fixed(try num(a[0], col), Int(Swift.max(0, Swift.min(6, try num(a[1], col)))), trim: false))
        case "substr":
            try arity(fn, a, 2, 3, col)
            let cps = Array(try text(a[0], col).unicodeScalars)
            var start = Int(try num(a[1], col))
            if start < 0 { start = Swift.max(0, cps.count + start) }
            start = Swift.min(start, cps.count)
            let count = a.count == 3 ? Int(Swift.max(0, try num(a[2], col))) : cps.count - start
            let end = Swift.min(cps.count, start + count)
            var out = String.UnicodeScalarView()
            out.append(contentsOf: cps[start..<end])
            return .string(String(out))
        default:
            throw ExprError("Unknown function '\(fn)'.", col)
        }
    }

    // MARK: parsing

    private struct Tok {
        let kind: String   // num, str, id, op, end
        let text: String
        let value: ExprValue
        let col: Int
    }

    private final class Parser {
        let src: [Unicode.Scalar]
        var toks: [Tok] = []
        var names: [String] = []
        var pos = 0, nodes = 0, depth = 0

        init(_ source: String) throws {
            src = Array(source.unicodeScalars)
            try lex()
        }

        private func isDigit(_ c: Unicode.Scalar) -> Bool { c.value >= 48 && c.value <= 57 }
        private func isLetter(_ c: Unicode.Scalar) -> Bool { c == "_" || Character(c).isLetter }

        func lex() throws {
            var i = 0
            let n = src.count
            while i < n {
                let c = src[i]
                if c == " " || c == "\t" || c == "\n" || c == "\r" { i += 1; continue }
                let start = i
                if isDigit(c) || (c == "." && i + 1 < n && isDigit(src[i + 1])) {
                    while i < n && isDigit(src[i]) { i += 1 }
                    if i < n && src[i] == "." { i += 1; while i < n && isDigit(src[i]) { i += 1 } }
                    if i < n && (src[i] == "e" || src[i] == "E") {
                        var j = i + 1
                        if j < n && (src[j] == "+" || src[j] == "-") { j += 1 }
                        if j < n && isDigit(src[j]) { while j < n && isDigit(src[j]) { j += 1 }; i = j }
                    }
                    var t = String(String.UnicodeScalarView(src[start..<i]))
                    if t.hasPrefix(".") { t = "0" + t }
                    if t.hasSuffix(".") { t += "0" }
                    t = t.replacingOccurrences(of: ".e", with: ".0e").replacingOccurrences(of: ".E", with: ".0E")
                    guard let d = Double(t), !d.isInfinite else { throw ExprError("This number is too large.", start) }
                    toks.append(Tok(kind: "num", text: t, value: .number(d), col: start))
                } else if c == "\"" || c == "'" {
                    var sb = String.UnicodeScalarView()
                    i += 1
                    var closed = false
                    while i < n {
                        let d = src[i]
                        if d == c { closed = true; i += 1; break }
                        if d == "\\" {
                            if i + 1 >= n { break }
                            let e = src[i + 1]
                            if e == "n" { sb.append("\n") }
                            else if e == "\\" || e == "\"" || e == "'" { sb.append(e) }
                            else { throw ExprError("Unknown escape \\\(Character(e)) in the text.", i) }
                            i += 2
                        } else { sb.append(d); i += 1 }
                        if sb.count > Expression.maxString { throw ExprError("The text is longer than \(Expression.maxString) characters.", start) }
                    }
                    if !closed { throw ExprError("The text is not closed.", start) }
                    let s = String(sb)
                    toks.append(Tok(kind: "str", text: s, value: .string(s), col: start))
                } else if isLetter(c) {
                    while i < n && (isLetter(src[i]) || isDigit(src[i]) || Character(src[i]).isNumber) { i += 1 }
                    toks.append(Tok(kind: "id", text: String(String.UnicodeScalarView(src[start..<i])), value: .none, col: start))
                } else {
                    if i + 1 < n {
                        let two = String(String.UnicodeScalarView(src[i...(i + 1)]))
                        if ["**", "//", "==", "!=", "<=", ">="].contains(two) {
                            toks.append(Tok(kind: "op", text: two, value: .none, col: start)); i += 2; continue
                        }
                    }
                    if "+-*/%<>(),.".unicodeScalars.contains(c) {
                        toks.append(Tok(kind: "op", text: String(Character(c)), value: .none, col: start)); i += 1
                    } else {
                        throw ExprError("Unexpected character '\(Character(c))'.", start)
                    }
                }
            }
            toks.append(Tok(kind: "end", text: "", value: .none, col: n))
        }

        func peek() -> Tok { toks[pos] }
        func next() -> Tok { let t = toks[pos]; pos += 1; return t }
        func isOp(_ t: String) -> Bool { let k = peek(); return k.kind == "op" && k.text == t }
        func isWord(_ t: String) -> Bool { let k = peek(); return k.kind == "id" && k.text == t }

        func count(_ n: Node) throws -> Node {
            nodes += 1
            if nodes > Expression.maxNodes { throw ExprError("The formula is too complex.", n.col) }
            return n
        }

        func enter() throws {
            depth += 1
            if depth > Expression.maxDepth { throw ExprError("The formula is nested too deeply.", peek().col) }
        }

        func parseAll() throws -> Node {
            let n = try parseCond()
            if peek().kind != "end" { throw ExprError("Unexpected '\(peek().text)'.", peek().col) }
            return n
        }

        func parseCond() throws -> Node {
            try enter(); defer { depth -= 1 }
            let then = try parseOr()
            if isWord("if") {
                let col = next().col
                let test = try parseOr()
                if !isWord("else") { throw ExprError("Expected 'else' after 'if'.", peek().col) }
                _ = next()
                let other = try parseCond()
                return try count(.cond(then, test, other, col))
            }
            return then
        }

        func parseOr() throws -> Node {
            var l = try parseAnd()
            while isWord("or") { let col = next().col; l = try count(.binary("or", l, try parseAnd(), col)) }
            return l
        }

        func parseAnd() throws -> Node {
            var l = try parseNot()
            while isWord("and") { let col = next().col; l = try count(.binary("and", l, try parseNot(), col)) }
            return l
        }

        func parseNot() throws -> Node {
            if isWord("not") {
                let col = next().col
                try enter(); defer { depth -= 1 }
                return try count(.unary("not", try parseNot(), col))
            }
            return try parseCompare()
        }

        func parseCompare() throws -> Node {
            var l = try parseSum()
            while isOp("==") || isOp("!=") || isOp("<") || isOp("<=") || isOp(">") || isOp(">=") {
                let t = next()
                l = try count(.binary(t.text, l, try parseSum(), t.col))
            }
            return l
        }

        func parseSum() throws -> Node {
            var l = try parseTerm()
            while isOp("+") || isOp("-") { let t = next(); l = try count(.binary(t.text, l, try parseTerm(), t.col)) }
            return l
        }

        func parseTerm() throws -> Node {
            var l = try parseUnary()
            while isOp("*") || isOp("/") || isOp("//") || isOp("%") { let t = next(); l = try count(.binary(t.text, l, try parseUnary(), t.col)) }
            return l
        }

        func parseUnary() throws -> Node {
            if isOp("-") || isOp("+") {
                let t = next()
                try enter(); defer { depth -= 1 }
                let a = try parseUnary()
                return try t.text == "-" ? count(.unary("-", a, t.col)) : a
            }
            return try parsePower()
        }

        func parsePower() throws -> Node {
            let base = try parsePrimary()
            if isOp("**") {
                let t = next()
                try enter(); defer { depth -= 1 }
                return try count(.binary("**", base, try parseUnary(), t.col))
            }
            return base
        }

        func parsePrimary() throws -> Node {
            var base = try parseAtom()
            while isOp(".") {
                _ = next()
                let n = next()
                if n.kind != "id" { throw ExprError("Expected a name after '.'.", n.col) }
                if isOp("(") {
                    _ = next()
                    var args: [Node] = []
                    if !isOp(")") {
                        args.append(try parseCond())
                        while isOp(",") { _ = next(); args.append(try parseCond()) }
                    }
                    if !isOp(")") { throw ExprError("Expected ')'.", peek().col) }
                    _ = next()
                    base = try count(.method(base, n.text, args, n.col))
                } else {
                    base = try count(.attr(base, n.text, n.col))
                }
            }
            return base
        }

        func parseAtom() throws -> Node {
            let t = next()
            switch t.kind {
            case "num", "str": return try count(.lit(t.value, t.col))
            case "id":
                switch t.text {
                case "True": return try count(.lit(.bool(true), t.col))
                case "False": return try count(.lit(.bool(false), t.col))
                case "None": return try count(.lit(.none, t.col))
                case "and", "or", "not", "if", "else": throw ExprError("Unexpected '\(t.text)'.", t.col)
                default: break
                }
                if isOp("(") {
                    _ = next()
                    var args: [Node] = []
                    if !isOp(")") {
                        args.append(try parseCond())
                        while isOp(",") { _ = next(); args.append(try parseCond()) }
                    }
                    if !isOp(")") { throw ExprError("Expected ')'.", peek().col) }
                    _ = next()
                    if !Expression.known.contains(t.text) { throw ExprError("Unknown function '\(t.text)'.", t.col) }
                    return try count(.call(t.text, args, t.col))
                }
                if t.text != "pi" && !names.contains(t.text) { names.append(t.text) }
                return try count(.name(t.text, t.col))
            case "op":
                if t.text == "(" {
                    try enter(); defer { depth -= 1 }
                    let inner = try parseCond()
                    if !isOp(")") { throw ExprError("Expected ')'.", peek().col) }
                    _ = next()
                    return inner
                }
                throw ExprError("Unexpected '\(t.text)'.", t.col)
            default:
                throw ExprError("The formula ends too early.", t.col)
            }
        }
    }
}
