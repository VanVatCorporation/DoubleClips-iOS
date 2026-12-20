import Foundation
import Network
import CryptoKit

// MARK: - Live editing: the way to the host
//
// Joining a project somebody hosts on the local network from DoubleClips on a computer (Desktop's LanHost): the code, the media files, and
// the live room (a WebSocket). It speaks HTTP over plain connections on purpose: the host has no certificate, and this way the app's other
// connections keep App Transport Security (HTTPS only) without an exception.

nonisolated enum LanError: Error, Equatable {
    /// The host said no. 401 wrong code / not hosting any more, 403 watching only, 404 no such file, 429 too many tries, 507 disk full.
    case refused(Int)
    case unreachable
    case notAHost
    case badFile
}

nonisolated final class LanLink: @unchecked Sendable {
    static let defaultPort: UInt16 = 17650
    private static let maxReply = 16 * 1024 * 1024

    let endpoint: NWEndpoint
    private let token: String
    let id: String, project: String, host: String
    let canEdit: Bool

    private init(_ endpoint: NWEndpoint, _ o: LiveMap) throws {
        guard let token = o["token"]?.string, let id = o["id"]?.string, let project = o["project"]?.string, let host = o["host"]?.string, let edit = o["canEdit"]?.bool,
              token.range(of: "^[\\x21-\\x7e]{1,500}$", options: .regularExpression) != nil,
              id.range(of: "^[A-Za-z0-9_-]{1,100}$", options: .regularExpression) != nil else { throw LanError.notAHost }
        self.endpoint = endpoint
        self.token = token
        self.id = id
        self.project = Self.clean(project, 100)
        self.host = Self.clean(host, 40)
        canEdit = edit
    }

    /// Text from another device, for the screen: one line, no control or direction characters.
    static func clean(_ s: String, _ max: Int) -> String {
        let t = s.replacingOccurrences(of: "[\\p{Cc}\\p{Cf}\\u2028\\u2029]+", with: " ", options: .regularExpression).trimmingCharacters(in: .whitespacesAndNewlines)
        return t.count <= max ? t : String(t.prefix(max - 1)).trimmingCharacters(in: .whitespaces) + "…"
    }

    /// "192.168.1.20", "192.168.1.20:17650", "anna-mac.local", "[fe80::1]:17650"; nil when it is none of these.
    static func endpoint(_ typed: String) -> NWEndpoint? {
        var t = typed.trimmingCharacters(in: .whitespacesAndNewlines)
        t = t.replacingOccurrences(of: "^(?i)(http|ws)://", with: "", options: .regularExpression).replacingOccurrences(of: "/+$", with: "", options: .regularExpression)
        guard t.range(of: "^(\\[[0-9A-Fa-f:.%a-z]+\\]|[A-Za-z0-9._-]+)(:[0-9]{1,5})?$", options: .regularExpression) != nil else { return nil }
        var name = t, port = defaultPort
        if let colon = t.lastIndex(of: ":"), t.lastIndex(of: "]").map({ $0 < colon }) ?? true {
            guard let p = UInt16(t[t.index(after: colon)...]), p > 0 else { return nil }
            name = String(t[..<colon])
            port = p
        }
        return .hostPort(host: NWEndpoint.Host(name.trimmingCharacters(in: CharacterSet(charactersIn: "[]"))), port: NWEndpoint.Port(rawValue: port)!)
    }

    /// Asks the host to let us in.
    @concurrent static func join(_ endpoint: NWEndpoint, code: String, name: String) async throws -> LanLink {
        let body = LiveValue.object(["code": .string(code), "name": .string(name)]).data
        let r = try await call(endpoint, "POST", "/v1/join", token: nil, headers: "Content-Type: application/json\r\n", body: .data(body), stall: 15)
        defer { r.pipe.close() }
        guard r.status == 200 else { throw LanError.refused(r.status) }
        guard let o = LiveValue.parse(try await r.all(maxReply))?.object else { throw LanError.notAHost }
        return try LanLink(endpoint, o)
    }

    // MARK: files

    /// The names of the media files the host has.
    private func media() async throws -> Set<String> {
        let r = try await Self.call(endpoint, "GET", "/v1/list/media", token: token, stall: 30)
        defer { r.pipe.close() }
        guard r.status == 200 else { throw LanError.refused(r.status) }
        return Set((LiveValue.parse(try await r.all(Self.maxReply))?.list ?? []).compactMap { $0.object?["name"]?.string })
    }

    /// Downloads the file of a media entry {file, sha256, size} to `dest`, after checking its content against the entry's hash.
    @concurrent func download(_ entry: LiveMap, to dest: URL) async throws {
        guard let file = entry["file"]?.string, let wanted = entry["sha256"]?.string, !file.contains("/"), !file.contains("\\") else { throw LanError.badFile }
        let fm = FileManager.default
        try fm.createDirectory(at: dest.deletingLastPathComponent(), withIntermediateDirectories: true)
        let tmp = dest.appendingPathExtension("incoming")
        defer { try? fm.removeItem(at: tmp) }
        let r = try await Self.call(endpoint, "GET", "/v1/file/media/" + Self.encode(file), token: token, stall: 60)
        defer { r.pipe.close() }
        guard r.status == 200 else { throw LanError.refused(r.status) }
        guard fm.createFile(atPath: tmp.path, contents: nil) else { throw LanError.badFile }
        let out = try FileHandle(forWritingTo: tmp)
        defer { try? out.close() }
        var sha = SHA256(), left = r.length
        while left > 0 {
            let part = try await r.pipe.some(min(left, 1 << 18))
            try out.write(contentsOf: part)
            sha.update(data: part)
            left -= part.count
        }
        guard Self.hex(sha.finalize()) == wanted.lowercased() else { throw LanError.badFile }
        if !fm.fileExists(atPath: dest.path) { try fm.moveItem(at: tmp, to: dest) }
    }

    /// Puts one media file on the host (unless it has its content already) and returns its entry {file, sha256, size}.
    @concurrent func upload(_ file: URL) async throws -> LiveMap {
        let input = try FileHandle(forReadingFrom: file)
        defer { try? input.close() }
        var sha = SHA256(), size = 0
        while let part = try input.read(upToCount: 1 << 20), !part.isEmpty { try Task.checkCancellation(); sha.update(data: part); size += part.count }
        let hash = Self.hex(sha.finalize())
        let name = file.lastPathComponent.precomposedStringWithCanonicalMapping.replacingOccurrences(of: "[\\\\/:*?\"<>|\\p{Cc}]", with: "_", options: .regularExpression)
        let remote = hash.prefix(16) + "-" + (name.isEmpty ? "file" : name)
        if !(try await media().contains(String(remote))) {
            let r = try await Self.call(endpoint, "PUT", "/v1/file/media/" + Self.encode(String(remote)), token: token, body: .file(file, size), stall: 60)
            defer { r.pipe.close() }
            guard r.status == 200 else { throw LanError.refused(r.status) }
        }
        return ["file": .string(String(remote)), "sha256": .string(hash), "size": .number(Double(size))]
    }

    private static func hex<D: Sequence>(_ d: D) -> String where D.Element == UInt8 { d.map { String(format: "%02x", $0) }.joined() }

    private static func encode(_ s: String) -> String {
        s.addingPercentEncoding(withAllowedCharacters: CharacterSet(charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-_.~")) ?? ""
    }

    // MARK: HTTP

    private nonisolated enum Body { case data(Data), file(URL, Int) }

    private nonisolated struct Reply {
        let pipe: Pipe, status: Int, headers: [String: String], length: Int
        func all(_ max: Int) async throws -> Data {
            guard length <= max else { throw LanError.notAHost }
            return try await pipe.exactly(length)
        }
    }

    private static func call(_ endpoint: NWEndpoint, _ method: String, _ path: String, token: String?, headers: String = "", body: Body? = nil, stall: Double) async throws -> Reply {
        let pipe = Pipe(endpoint, stall: stall)
        do {
            try await pipe.open()
            var host = "doubleclips.local"
            if case .hostPort(let h, let p) = endpoint { host = "\(h):\(p)".replacingOccurrences(of: "%.*$", with: "", options: .regularExpression) }
            var head = "\(method) \(path) HTTP/1.1\r\nHost: \(host)\r\n" + headers
            if !headers.hasPrefix("Connection: ") { head += "Connection: close\r\n" }
            if let token { head += "Authorization: Bearer \(token)\r\n" }
            switch body {
            case .none: try await pipe.send(Data((head + "\r\n").utf8))
            case .data(let d): try await pipe.send(Data((head + "Content-Length: \(d.count)\r\n\r\n").utf8) + d)
            case .file(let url, let size):
                try await pipe.send(Data((head + "Content-Length: \(size)\r\n\r\n").utf8))
                let input = try FileHandle(forReadingFrom: url)
                defer { try? input.close() }
                var left = size
                while left > 0 {
                    guard let part = try input.read(upToCount: min(left, 1 << 18)), !part.isEmpty else { throw LanError.badFile }   // it changed while it was sent
                    do { try await pipe.send(part) } catch { break }   // a host that refuses a file answers before it took all of it
                    left -= part.count
                }
            }
            let first = try await pipe.line()
            guard first.range(of: "^HTTP/1\\.[01] [0-9]{3}", options: .regularExpression) != nil, let status = Int(first.dropFirst(9).prefix(3)) else { throw LanError.notAHost }
            var got: [String: String] = [:]
            while true {
                let l = try await pipe.line()
                if l.isEmpty { break }
                guard got.count < 100 else { throw LanError.notAHost }
                if let colon = l.firstIndex(of: ":") { got[l[..<colon].lowercased()] = l[l.index(after: colon)...].trimmingCharacters(in: .whitespaces) }
            }
            guard let length = Int(got["content-length"] ?? "0"), length >= 0 else { throw LanError.notAHost }
            return Reply(pipe: pipe, status: status, headers: got, length: length)
        } catch { pipe.close(); throw error }
    }

    /// One connection, read and written with async calls. It closes itself when nothing moves for `stall` seconds.
    fileprivate nonisolated final class Pipe: @unchecked Sendable {
        private static let queue = DispatchQueue(label: "doubleclips.lan")
        private let c: NWConnection
        private let stall: Double
        private var buffer = Data(), last = Date(), closed = false, busy = 0   // buffer: the one reader; the rest: on `queue`

        init(_ endpoint: NWEndpoint, stall: Double) {
            let tcp = NWProtocolTCP.Options()
            tcp.noDelay = true
            tcp.connectionTimeout = 8
            let p = NWParameters(tls: nil, tcp: tcp)
            p.preferNoProxies = true
            c = NWConnection(to: endpoint, using: p)
            self.stall = stall
        }

        func open() async throws {
            let once = Once()
            try await withTaskCancellationHandler {
                try await withCheckedThrowingContinuation { (k: CheckedContinuation<Void, Error>) in
                    c.stateUpdateHandler = { s in
                        switch s {
                        case .ready: once.run { k.resume() }
                        case .failed, .cancelled: once.run { k.resume(throwing: LanError.unreachable) }
                        default: break
                        }
                    }
                    c.start(queue: Self.queue)
                    Self.queue.asyncAfter(deadline: .now() + 8) { [weak self] in once.run { self?.c.cancel(); k.resume(throwing: LanError.unreachable) } }   // also: local network access denied
                }
            } onCancel: { c.cancel() }
            Self.queue.async { self.last = Date(); self.watch() }
        }

        private func watch() {
            guard !closed else { return }
            if busy > 0, Date().timeIntervalSince(last) > stall { closed = true; c.forceCancel(); return }
            Self.queue.asyncAfter(deadline: .now() + 2) { [weak self] in self?.watch() }
        }

        private func begin() { Self.queue.async { self.busy += 1; self.last = Date() } }
        private func done() { busy -= 1; last = Date() }   // on `queue`, like every callback of the connection

        func send(_ d: Data) async throws {
            begin()
            try await withTaskCancellationHandler {
                try await withCheckedThrowingContinuation { (k: CheckedContinuation<Void, Error>) in
                    c.send(content: d, completion: .contentProcessed { e in self.done(); if e == nil { k.resume() } else { k.resume(throwing: LanError.unreachable) } })
                }
            } onCancel: { c.cancel() }
        }

        private func more() async throws {
            begin()
            let d: Data = try await withTaskCancellationHandler {
                try await withCheckedThrowingContinuation { k in
                    c.receive(minimumIncompleteLength: 1, maximumLength: 1 << 18) { d, _, _, _ in
                        self.done()
                        if let d, !d.isEmpty { k.resume(returning: d) } else { k.resume(throwing: LanError.unreachable) }
                    }
                }
            } onCancel: { c.cancel() }
            buffer.append(d)
        }

        private func take(_ n: Int) -> Data {
            let d = Data(buffer.prefix(n))
            buffer = buffer.count == n ? Data() : Data(buffer.dropFirst(n))
            return d
        }

        func some(_ max: Int) async throws -> Data { if buffer.isEmpty { try await more() }; return take(min(max, buffer.count)) }
        func exactly(_ n: Int) async throws -> Data { while buffer.count < n { try await more() }; return take(n) }

        func line() async throws -> String {
            while true {
                if let nl = buffer.firstIndex(of: 10) {
                    let d = take(buffer.distance(from: buffer.startIndex, to: nl) + 1)
                    return String(decoding: d, as: UTF8.self).trimmingCharacters(in: .newlines)
                }
                guard buffer.count < 16_384 else { throw LanError.notAHost }
                try await more()
            }
        }

        func close() { Self.queue.async { self.closed = true; self.c.cancel() } }

        private nonisolated final class Once: @unchecked Sendable { private var ran = false; func run(_ f: () -> Void) { if !ran { ran = true; f() } } }   // on `queue`
    }

    // MARK: the live room

    /// A connection to the live room. Sending never blocks; what is sent goes out in order.
    nonisolated final class Line: @unchecked Sendable {
        private let pipe: Pipe
        private let out: AsyncStream<Data>.Continuation
        private let sender: Task<Void, Never>

        fileprivate init(_ pipe: Pipe) {
            self.pipe = pipe
            let (stream, out) = AsyncStream<Data>.makeStream()
            self.out = out
            sender = Task.detached {
                for await d in stream { do { try await pipe.send(d) } catch { break } }
                pipe.close()                                     // `close` ended the stream, or the connection is gone: the reader notices
            }
        }

        func send(_ text: Data) { out.yield(Self.frame(1, text)) }
        fileprivate func pong(_ d: Data) { out.yield(Self.frame(10, d)) }

        /// Sends what is waiting, says goodbye and hangs up.
        func close() { out.yield(Self.frame(8, Data([3, 0xE8]))); out.finish() }
        func abort() { sender.cancel(); out.finish(); pipe.close() }

        private static func frame(_ op: UInt8, _ data: Data) -> Data {
            var f = Data([0x80 | op])
            switch data.count {
            case ..<126: f.append(0x80 | UInt8(data.count))
            case ..<65536: f.append(contentsOf: [0x80 | 126, UInt8(data.count >> 8), UInt8(data.count & 255)])
            default: f.append(0x80 | 127); for i in stride(from: 56, through: 0, by: -8) { f.append(UInt8(truncatingIfNeeded: data.count >> i)) }
            }
            let mask = (0..<4).map { _ in UInt8.random(in: 0...255) }
            f.append(contentsOf: mask)
            var hidden = [UInt8](data)
            for i in hidden.indices { hidden[i] ^= mask[i & 3] }
            f.append(contentsOf: hidden)
            return f
        }
    }

    /// Connects to the live room. `opened` once, `text` for every message, then `gone` once, with the HTTP status when the host refused it, else 0.
    func openRoom(opened: @escaping @MainActor (Line) -> Void, text: @escaping @MainActor (LiveMap) -> Void, gone: @escaping @MainActor (Int) -> Void) {
        Task.detached { [endpoint, token] in
            var status = 0, line: Line?, reply: Reply?
            do {
                let key = Data((0..<16).map { _ in UInt8.random(in: 0...255) }).base64EncodedString()
                let r = try await Self.call(endpoint, "GET", "/v1/live", token: token, headers: "Connection: Upgrade\r\nUpgrade: websocket\r\nSec-WebSocket-Version: 13\r\nSec-WebSocket-Key: \(key)\r\n", stall: 60)
                reply = r
                let accept = Data(Insecure.SHA1.hash(data: Data((key + "258EAFA5-E914-47DA-95CA-C5AB0DC85B11").utf8))).base64EncodedString()
                if r.status != 101 { status = r.status }
                else if r.headers["sec-websocket-accept"] == accept {
                    let l = Line(r.pipe)
                    line = l
                    await opened(l)
                    try await Self.listen(r.pipe, l, text)
                }
            } catch { /* gone */ }
            line?.abort()
            reply?.pipe.close()
            await gone(status)
        }
    }

    private static func listen(_ pipe: Pipe, _ line: Line, _ text: @escaping @MainActor (LiveMap) -> Void) async throws {
        var message = Data()
        while true {
            let h = [UInt8](try await pipe.exactly(2)), op = h[0] & 15
            guard h[1] & 128 == 0 else { return }                // a host never masks
            var n = Int(h[1])
            if n >= 126 { n = try await pipe.exactly(n == 126 ? 2 : 8).reduce(0) { $0 << 8 | Int($1) } }
            guard n >= 0, n + message.count <= 80 * 1024 * 1024 else { return }
            let data = try await pipe.exactly(n)
            switch op {
            case 8: return
            case 9: line.pong(data)
            case 10: break
            case 0, 1:
                message.append(data)
                guard h[0] & 128 != 0 else { continue }
                guard let m = LiveValue.parse(message)?.object else { return }
                message = Data()
                await text(m)
            default: return
            }
        }
    }
}
