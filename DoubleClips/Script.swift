import Foundation

// Advanced editing, script language v2 (experimental): a few statements around the formula expressions of Expression.swift.
// Python-flavoured, not Python: indentation blocks, if / elif / else, for name in range(...), name = value, object.property = value,
// object.method(...) as a statement, pass, # comments. No def, class, import, while, lists, files or network.
// Mirrors Script.java (Desktop/Android); script-tests.txt is the shared set of test vectors.

struct ScriptError: Error, CustomStringConvertible {
    let detail: String
    let line: Int   // 1-based, 0 when not known
    init(_ detail: String, _ line: Int = 0) { self.detail = detail; self.line = line }
    var description: String { line > 0 ? "Line \(line): \(detail)" : detail }
}

final class Script {
    static let maxSource = 20_000
    static let maxLines = 500
    static let maxNest = 8
    static let maxSteps = 50_000
    static let maxWrites = 1_000
    static let maxLoop = 1_000

    fileprivate indirect enum Stmt {
        case pass(Int)
        case expr(Expression, Int)
        case assign(local: String?, receiver: Expression?, attr: String, op: String, value: Expression, line: Int)
        case ifs(tests: [Expression], blocks: [[Stmt]], otherwise: [Stmt]?, line: Int)
        case loop(name: String, from: Expression?, to: Expression, body: [Stmt], line: Int)
    }

    private let program: [Stmt]
    private let expressions: [Expression]
    private let locals: Set<String>

    private init(program: [Stmt], expressions: [Expression], locals: Set<String>) {
        self.program = program; self.expressions = expressions; self.locals = locals
    }

    /// Runs the script. vars: numbers, text, booleans and objects (the names are read-only inside the script).
    func run(_ vars: [String: ExprValue]) throws {
        let r = Run(vars)
        try r.runAll(program)
    }

    /// Names the script reads that are neither in `allowed` nor assigned by the script itself.
    func unknownNames(_ allowed: Set<String>) -> [String] {
        var out: [String] = []
        for e in expressions {
            for n in e.names where !allowed.contains(n) && !locals.contains(n) && !out.contains(n) { out.append(n) }
        }
        return out
    }

    // MARK: running

    private final class Run {
        var scope: [String: ExprValue]
        let readOnly: Set<String>
        let budget = Expression.Budget(Script.maxSteps)
        var writes = 0

        init(_ vars: [String: ExprValue]) { scope = vars; readOnly = Set(vars.keys) }

        func step(_ line: Int) throws {
            budget.used += 1
            if budget.used > budget.max { throw ScriptError("The script is too long to run.", line) }
        }

        func write(_ line: Int) throws {
            writes += 1
            if writes > Script.maxWrites { throw ScriptError("A script may change at most \(Script.maxWrites) values per run.", line) }
        }

        func eval(_ e: Expression, _ line: Int) throws -> ExprValue {
            do { return try e.eval(scope, budget: budget) }
            catch let ex as ExprError { throw ScriptError(ex.description, line) }
        }

        func setLocal(_ name: String, _ v: ExprValue, _ line: Int) throws {
            if readOnly.contains(name) { throw ScriptError("'\(name)' is read-only.", line) }
            scope[name] = v
        }

        func runAll(_ block: [Stmt]) throws { for s in block { try run(s) } }

        func run(_ s: Stmt) throws {
            switch s {
            case .pass(let line):
                try step(line)
            case .expr(let e, let line):
                try step(line)
                _ = try eval(e, line)
            case .assign(let local, let receiver, let attr, let op, let value, let line):
                try step(line)
                if let name = local {
                    var v = try eval(value, line)
                    if op != "=" {
                        guard let cur = scope[name] else { throw ScriptError("Unknown name '\(name)'.", line) }
                        v = try Script.combine(op, cur, v, line)
                    }
                    try setLocal(name, v, line)
                    return
                }
                let target = try eval(receiver!, line)
                guard case .object(let h) = target else { throw ScriptError("Cannot set .\(attr) on \(Script.typeName(target)).", line) }
                var v = try eval(value, line)
                do {
                    if op != "=" { v = try Script.combine(op, try h.get(attr), v, line) }
                    try write(line)
                    try h.set(attr, v)
                } catch let e as ExprError { throw ScriptError(e.message, line) }
            case .ifs(let tests, let blocks, let otherwise, let line):
                try step(line)
                for i in 0..<tests.count {
                    if Expression.truthy(try eval(tests[i], line)) { try runAll(blocks[i]); return }
                }
                if let o = otherwise { try runAll(o) }
            case .loop(let name, let from, let to, let body, let line):
                try step(line)
                let a = try from.map { try Script.whole(try eval($0, line), line) } ?? 0
                let b = try Script.whole(try eval(to, line), line)
                if b - a > Script.maxLoop { throw ScriptError("A loop may repeat at most \(Script.maxLoop) times.", line) }
                var i = a
                while i < b {
                    try setLocal(name, .number(Double(i)), line)
                    try runAll(body)
                    i += 1
                }
            }
        }
    }

    fileprivate static func whole(_ v: ExprValue, _ line: Int) throws -> Int {
        switch v {
        case .bool(let b): return b ? 1 : 0
        case .number(let d):
            if d.isNaN || abs(d) > 1e9 { throw ScriptError("range() value is out of range.", line) }
            return Int(d.rounded(.down))
        default: throw ScriptError("range() needs numbers.", line)
        }
    }

    fileprivate static func typeName(_ v: ExprValue) -> String {
        switch v {
        case .none: return "None"
        case .bool: return "a boolean"
        case .string: return "a string"
        case .object(let h): return "an object (\(h.hostType))"
        case .number: return "a number"
        }
    }

    fileprivate static func combine(_ op: String, _ l: ExprValue, _ r: ExprValue, _ line: Int) throws -> ExprValue {
        do { return try Expression.compile("l \(op) r").eval(["l": l, "r": r]) }
        catch let e as ExprError { throw ScriptError(e.message, line) }
    }

    // MARK: compiling

    private struct Line { let no: Int; let indent: Int; let text: String }

    static func compile(_ source: String) throws -> Script {
        if source.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { throw ScriptError("The script is empty.") }
        if source.unicodeScalars.count > maxSource { throw ScriptError("The script is longer than \(maxSource) characters.") }
        let raw = source.replacingOccurrences(of: "\r\n", with: "\n").replacingOccurrences(of: "\r", with: "\n").components(separatedBy: "\n")
        if raw.count > maxLines { throw ScriptError("The script has more than \(maxLines) lines.") }
        var lines: [Line] = []
        for (i, r) in raw.enumerated() {
            let t = stripComment(r)
            if t.trimmingCharacters(in: .whitespaces).isEmpty { continue }
            let chars = Array(t)
            var ind = 0
            while ind < chars.count && chars[ind] == " " { ind += 1 }
            if ind < chars.count && chars[ind] == "\t" { throw ScriptError("Indent with spaces, not tabs.", i + 1) }
            lines.append(Line(no: i + 1, indent: ind, text: t.trimmingCharacters(in: .whitespaces)))
        }
        if lines.isEmpty { throw ScriptError("The script is empty.") }
        if lines[0].indent != 0 { throw ScriptError("The first line must not be indented.", lines[0].no) }
        let c = Compiler(lines)
        let prog = try c.block(0, 0)
        if c.i < lines.count { throw ScriptError("Unexpected indentation.", lines[c.i].no) }
        return Script(program: prog, expressions: c.exprs, locals: c.locals)
    }

    fileprivate static func stripComment(_ s: String) -> String {
        let chars = Array(s)
        var q: Character? = nil
        var i = 0
        while i < chars.count {
            let c = chars[i]
            if let quote = q { if c == "\\" { i += 1 } else if c == quote { q = nil } }
            else if c == "\"" || c == "'" { q = c }
            else if c == "#" { return String(chars[0..<i]) }
            i += 1
        }
        return s
    }

    private final class Compiler {
        let lines: [Line]
        var exprs: [Expression] = []
        var locals = Set<String>()
        var i = 0
        init(_ lines: [Line]) { self.lines = lines }

        func expr(_ text: String, _ line: Int) throws -> Expression {
            do { let e = try Expression.compile(text); exprs.append(e); return e }
            catch let ex as ExprError { throw ScriptError(ex.description, line) }
        }

        func block(_ indent: Int, _ depth: Int) throws -> [Stmt] {
            if depth > Script.maxNest { throw ScriptError("Blocks are nested too deeply (at most \(Script.maxNest)).", lines[min(i, lines.count - 1)].no) }
            var out: [Stmt] = []
            while i < lines.count && lines[i].indent == indent { out.append(try statement(indent, depth)) }
            if i < lines.count && lines[i].indent > indent { throw ScriptError("Unexpected indentation.", lines[i].no) }
            return out
        }

        func body(_ head: Line, _ indent: Int, _ depth: Int) throws -> [Stmt] {
            if i >= lines.count || lines[i].indent <= indent { throw ScriptError("Expected an indented block after '\(head.text)'.", head.no) }
            return try block(lines[i].indent, depth + 1)
        }

        func statement(_ indent: Int, _ depth: Int) throws -> Stmt {
            let l = lines[i]; i += 1
            let t = l.text
            if Compiler.word(t, "if") {
                var tests = [try expr(try Compiler.header(t, "if", l), l.no)]
                var blocks = [try body(l, indent, depth)]
                var otherwise: [Stmt]? = nil
                while i < lines.count && lines[i].indent == indent && Compiler.word(lines[i].text, "elif") {
                    let e = lines[i]; i += 1
                    tests.append(try expr(try Compiler.header(e.text, "elif", e), e.no))
                    blocks.append(try body(e, indent, depth))
                }
                if i < lines.count && lines[i].indent == indent && lines[i].text == "else:" {
                    let e = lines[i]; i += 1
                    otherwise = try body(e, indent, depth)
                }
                return .ifs(tests: tests, blocks: blocks, otherwise: otherwise, line: l.no)
            }
            if Compiler.word(t, "elif") || t == "else:" { throw ScriptError("'\(t.hasPrefix("elif") ? "elif" : "else")' without a matching 'if'.", l.no) }
            if Compiler.word(t, "for") {
                let h = try Compiler.header(t, "for", l)
                guard let inRange = h.range(of: " in ") else { throw ScriptError("Write: for name in range(...):", l.no) }
                let name = String(h[h.startIndex..<inRange.lowerBound]).trimmingCharacters(in: .whitespaces)
                let rng = String(h[inRange.upperBound...]).trimmingCharacters(in: .whitespaces)
                if !Compiler.ident(name) { throw ScriptError("'\(name)' is not a valid name.", l.no) }
                if !rng.hasPrefix("range(") || !rng.hasSuffix(")") { throw ScriptError("Loops only work over range(...).", l.no) }
                let inner = String(rng.dropFirst(6).dropLast(1))
                let args = Compiler.splitTop(inner)
                if args.count < 1 || args.count > 2 { throw ScriptError("range() takes 1 or 2 numbers.", l.no) }
                let from: Expression? = args.count == 2 ? try expr(args[0], l.no) : nil
                let to = try expr(args[args.count - 1], l.no)
                locals.insert(name)
                return .loop(name: name, from: from, to: to, body: try body(l, indent, depth), line: l.no)
            }
            if t == "pass" { return .pass(l.no) }
            for kw in ["while", "def", "class", "import", "return", "from", "lambda"] where Compiler.word(t, kw) {
                throw ScriptError("'\(kw)' is not supported in scripts.", l.no)
            }
            let chars = Array(t)
            let eq = Compiler.assignAt(chars)
            if eq < 0 { return .expr(try expr(t, l.no), l.no) }
            var op = "="
            var lhsEnd = eq
            if eq > 0 && "+-*/".contains(chars[eq - 1]) { op = String(chars[eq - 1]); lhsEnd = eq - 1 }
            let lhs = String(chars[0..<lhsEnd]).trimmingCharacters(in: .whitespaces)
            let rhs = String(chars[(eq + 1)...]).trimmingCharacters(in: .whitespaces)
            if rhs.isEmpty { throw ScriptError("Nothing after '='.", l.no) }
            if Compiler.ident(lhs) {
                locals.insert(lhs)
                return .assign(local: lhs, receiver: nil, attr: "", op: op, value: try expr(rhs, l.no), line: l.no)
            }
            let lchars = Array(lhs)
            let dot = Compiler.lastTopDot(lchars)
            if dot < 0 { throw ScriptError("Cannot assign to '\(lhs)'.", l.no) }
            let attr = String(lchars[(dot + 1)...]).trimmingCharacters(in: .whitespaces)
            if !Compiler.ident(attr) { throw ScriptError("Cannot assign to '\(lhs)'.", l.no) }
            return .assign(local: nil, receiver: try expr(String(lchars[0..<dot]), l.no), attr: attr, op: op, value: try expr(rhs, l.no), line: l.no)
        }

        static func word(_ t: String, _ w: String) -> Bool {
            guard t.hasPrefix(w) else { return false }
            let rest = Array(t.dropFirst(w.count))
            guard let c = rest.first else { return false }
            return c == " " || c == "(" || c == ":"
        }

        static func header(_ t: String, _ kw: String, _ l: Line) throws -> String {
            if !t.hasSuffix(":") { throw ScriptError("'\(kw)' needs a ':' at the end.", l.no) }
            let h = String(t.dropFirst(kw.count).dropLast(1)).trimmingCharacters(in: .whitespaces)
            if h.isEmpty { throw ScriptError("Nothing after '\(kw)'.", l.no) }
            return h
        }

        static func ident(_ s: String) -> Bool {
            let c = Array(s)
            guard let f = c.first, f.isLetter || f == "_" else { return false }
            for ch in c.dropFirst() where !(ch.isLetter || ch.isNumber || ch == "_") { return false }
            return s != "True" && s != "False" && s != "None" && s != "pi"
        }

        /// Index of the assignment '=' (not ==, !=, <=, >=), or -1. Ignores text and brackets.
        static func assignAt(_ t: [Character]) -> Int {
            var q: Character? = nil
            var depth = 0
            var k = 0
            while k < t.count {
                let c = t[k]
                if let quote = q { if c == "\\" { k += 1 } else if c == quote { q = nil }; k += 1; continue }
                if c == "\"" || c == "'" { q = c }
                else if c == "(" { depth += 1 }
                else if c == ")" { depth -= 1 }
                else if c == "=" && depth == 0 {
                    let prev: Character = k > 0 ? t[k - 1] : " "
                    let next: Character = k + 1 < t.count ? t[k + 1] : " "
                    if next == "=" { k += 2; continue }
                    if prev == "!" || prev == "<" || prev == ">" { k += 1; continue }
                    return k
                }
                k += 1
            }
            return -1
        }

        static func lastTopDot(_ t: [Character]) -> Int {
            var q: Character? = nil
            var depth = 0, last = -1, k = 0
            while k < t.count {
                let c = t[k]
                if let quote = q { if c == "\\" { k += 1 } else if c == quote { q = nil }; k += 1; continue }
                if c == "\"" || c == "'" { q = c }
                else if c == "(" { depth += 1 }
                else if c == ")" { depth -= 1 }
                else if c == "." && depth == 0 && !(k > 0 && t[k - 1].isNumber && k + 1 < t.count && t[k + 1].isNumber) { last = k }
                k += 1
            }
            return last
        }

        static func splitTop(_ s: String) -> [String] {
            let t = Array(s)
            var out: [String] = []
            var q: Character? = nil
            var depth = 0, start = 0, k = 0
            while k < t.count {
                let c = t[k]
                if let quote = q { if c == "\\" { k += 1 } else if c == quote { q = nil }; k += 1; continue }
                if c == "\"" || c == "'" { q = c }
                else if c == "(" { depth += 1 }
                else if c == ")" { depth -= 1 }
                else if c == "," && depth == 0 { out.append(String(t[start..<k]).trimmingCharacters(in: .whitespaces)); start = k + 1 }
                k += 1
            }
            out.append(String(t[start...]).trimmingCharacters(in: .whitespaces))
            return out
        }
    }
}
