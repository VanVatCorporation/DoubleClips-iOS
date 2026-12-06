import Foundation

// The HTTP plumbing of the server-side services of the account (api.vanvatcorp.com/services/<name>): speech-to-text and translation.
// Same auth as the Drive API: `Authorization: Bearer <account jwt>` (the one the sign-in keeps in the cookie jar, see DoubleClipsDrive).
//
// A service answers `403 tos_required` when the account has not accepted the current Terms of Service. The call is then handed to
// `OpenEditzTerms` (the popup), and when the user accepts it is repeated ONCE: the refused call did nothing, so repeating is safe.

/// A refusal of a service. For a quota refusal (`quota_exceeded`, HTTP 429) it carries the numbers.
struct ServiceError: LocalizedError {
    let status: Int
    let code: String?
    let message: String
    var neededCredits = 0.0
    var remainingCredits = 0.0
    var dailyLimitCredits = 0.0
    var fitsOnAnotherDay = false

    var errorDescription: String? { message }
    var isUnauthorized: Bool { status == 401 }
    var isTosRequired: Bool { code == "tos_required" }
    /// The refusal is about the plan's compute quota: the useful next step is "Get more resources".
    var isQuota: Bool {
        if status == 429 { return true }
        guard let code else { return false }
        return ["quota_exceeded", "daily_compute_limit"].contains(code)
    }
}

/// A language the services know (`code` is what they take, `name` what the user reads).
struct ServiceLanguage: Hashable, Identifiable {
    let code: String
    let name: String
    var id: String { code }
}

/// Small readers for the JSON the services send: a missing or odd field never fails the call, it reads as empty / 0 / false.
typealias JSONObject = [String: Any]

extension Dictionary where Key == String, Value == Any {
    func object(_ key: String) -> JSONObject? { self[key] as? JSONObject }
    func objects(_ key: String) -> [JSONObject] { (self[key] as? [JSONObject]) ?? [] }
    func string(_ key: String) -> String? { self[key] as? String }
    func double(_ key: String, _ fallback: Double = 0) -> Double { (self[key] as? NSNumber)?.doubleValue ?? fallback }
    func integer(_ key: String, _ fallback: Int = 0) -> Int { (self[key] as? NSNumber)?.intValue ?? fallback }
    func flag(_ key: String) -> Bool { (self[key] as? NSNumber)?.boolValue ?? false }
}

func parseLanguages(_ o: JSONObject) -> [ServiceLanguage] {
    o.objects("languages").compactMap { l in
        guard let code = l.string("code"), !code.isEmpty else { return nil }
        let name = l.string("name") ?? ""
        return ServiceLanguage(code: code, name: name.isEmpty ? code : name)
    }
}

final class ServiceHTTP: @unchecked Sendable {
    let base: URL
    private let session: URLSession
    /// Asked on `403 tos_required`: true once the user accepted the terms (the call is then repeated once).
    var onTosRequired: (@Sendable () async -> Bool)? = { await OpenEditzTerms.shared.ensureAccepted(force: true) }

    init(base: String) {
        self.base = URL(string: base)!
        let cfg = URLSessionConfiguration.default
        cfg.httpShouldSetCookies = false          // Bearer only; never mix with the browser cookie
        cfg.httpCookieAcceptPolicy = .never
        cfg.waitsForConnectivity = false
        self.session = URLSession(configuration: cfg)
    }

    static var hasSession: Bool { DoubleClipsDrive.sessionToken() != nil }

    struct Multipart {
        var fields: [(name: String, value: String)] = []
        var fileField = "file"
        var fileName = "audio.m4a"
        var fileType = "audio/mp4"
        var file: Data
    }

    /// Sends the request and returns the JSON object of the answer. `timeout` is how long the server may stay silent.
    func send(_ method: String, _ path: String, query: [(String, String)] = [], json: JSONObject? = nil,
              multipart: Multipart? = nil, timeout: TimeInterval = 60) async throws -> JSONObject {
        let request = try makeRequest(method, path, query: query, json: json, multipart: multipart, timeout: timeout)
        var (status, data) = try await once(request, upload: multipart != nil)
        if status == 403, Self.code(of: data) == "tos_required", let ask = onTosRequired, await ask() {
            (status, data) = try await once(try makeRequest(method, path, query: query, json: json, multipart: multipart, timeout: timeout),
                                            upload: multipart != nil)
        }
        if (200..<300).contains(status) {
            guard let object = Self.object(of: data) else {
                throw ServiceError(status: status, code: "bad_answer", message: L("The service sent an answer that is not JSON."))
            }
            return object
        }
        throw Self.error(status, data)
    }

    // MARK: - Plumbing

    private func makeRequest(_ method: String, _ path: String, query: [(String, String)], json: JSONObject?,
                             multipart: Multipart?, timeout: TimeInterval) throws -> URLRequest {
        guard let token = DoubleClipsDrive.sessionToken(), !token.isEmpty else {
            throw ServiceError(status: 401, code: "no_session", message: L("Sign in from the Profile tab to use this."))
        }
        guard var comps = URLComponents(url: base.appendingPathComponent(path), resolvingAgainstBaseURL: false) else {
            throw ServiceError(status: 0, code: "bad_url", message: "Bad URL")
        }
        if !query.isEmpty { comps.queryItems = query.map { URLQueryItem(name: $0.0, value: $0.1) } }
        guard let url = comps.url else { throw ServiceError(status: 0, code: "bad_url", message: "Bad URL") }

        var req = URLRequest(url: url)
        req.httpMethod = method
        req.timeoutInterval = timeout
        req.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        if let multipart {
            let boundary = "Boundary-\(UUID().uuidString)"
            req.setValue("multipart/form-data; boundary=\(boundary)", forHTTPHeaderField: "Content-Type")
            req.httpBody = Self.body(multipart, boundary: boundary)
        } else if let json {
            req.setValue("application/json", forHTTPHeaderField: "Content-Type")
            req.httpBody = try JSONSerialization.data(withJSONObject: json)
        }
        return req
    }

    private func once(_ request: URLRequest, upload: Bool) async throws -> (Int, Data) {
        let result: (Data, URLResponse)
        if upload, let body = request.httpBody {
            var bare = request
            bare.httpBody = nil
            result = try await session.upload(for: bare, from: body)
        } else {
            result = try await session.data(for: request)
        }
        return ((result.1 as? HTTPURLResponse)?.statusCode ?? 0, result.0)
    }

    private static func body(_ m: Multipart, boundary: String) -> Data {
        var out = Data()
        func add(_ s: String) { out.append(Data(s.utf8)) }
        for f in m.fields {
            add("--\(boundary)\r\nContent-Disposition: form-data; name=\"\(f.name)\"\r\n\r\n\(f.value)\r\n")
        }
        add("--\(boundary)\r\nContent-Disposition: form-data; name=\"\(m.fileField)\"; filename=\"\(m.fileName)\"\r\nContent-Type: \(m.fileType)\r\n\r\n")
        out.append(m.file)
        add("\r\n--\(boundary)--\r\n")
        return out
    }

    private static func object(of data: Data) -> JSONObject? {
        (try? JSONSerialization.jsonObject(with: data)) as? JSONObject
    }

    private static func code(of data: Data) -> String? { object(of: data)?.string("code") }

    private static func error(_ status: Int, _ data: Data) -> ServiceError {
        var message = status == 401 ? L("Your session expired. Please sign in again.")
            : status == 429 ? L("You do not have enough compute quota left for this.")
            : Lf("The service answered HTTP %lld.", status)
        let o = object(of: data)
        if let m = o?.string("message"), !m.isEmpty { message = m }
        var e = ServiceError(status: status, code: o?.string("code"), message: message)
        if let o {
            e.neededCredits = o.double("neededCredits")
            e.remainingCredits = o.double("remainingCredits")
            e.dailyLimitCredits = o.double("dailyLimitCredits")
            e.fitsOnAnotherDay = o.flag("fitsOnAnotherDay")
        }
        return e
    }
}
