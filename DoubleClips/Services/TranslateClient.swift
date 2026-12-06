import Foundation

/// Client of the text translation service (api.vanvatcorp.com/services/translate): the account's compute quota and the limits (`me()`),
/// the languages, and `translate` for a handful of short texts. Same auth as the other clients; a `403 tos_required` shows the terms
/// popup and repeats the call once (see ServiceHTTP).
final class TranslateClient: @unchecked Sendable {
    private let http = ServiceHTTP(base: "https://api.vanvatcorp.com/services/translate")

    /// GET /me: today's compute (credits), whether the engine is up, the limits of one request and the price.
    struct Me {
        var creditsUsed = 0.0, creditsLimit = 0.0
        var ready = false
        var maxItems = 20, maxCharsPerItem = 500, maxCharsPerRequest = 1500
        var creditsPerOutputToken = 0.0, estimatedTokensPerChar = 0.6

        var remaining: Double { max(0, creditsLimit - creditsUsed) }

        /// The estimate the server reserves for this many characters (it settles with the real size afterwards).
        func estimate(chars: Int) -> Double { Double(chars) * estimatedTokensPerChar * creditsPerOutputToken }
    }

    /// What one request produced: the translations in the order sent, and what they cost.
    struct Result {
        var items: [String] = []
        var chargedCredits = 0.0
    }

    static var hasSession: Bool { ServiceHTTP.hasSession }

    func me() async throws -> Me {
        let o = try await http.send("GET", "/me")
        var m = Me()
        if let compute = o.object("compute") {
            m.creditsUsed = compute.double("used")
            m.creditsLimit = compute.double("limit")
        }
        m.ready = o.flag("ready")
        if let limits = o.object("limits") {
            m.maxItems = limits.integer("maxItems", m.maxItems)
            m.maxCharsPerItem = limits.integer("maxCharsPerItem", m.maxCharsPerItem)
            m.maxCharsPerRequest = limits.integer("maxCharsPerRequest", m.maxCharsPerRequest)
        }
        if let pricing = o.object("pricing") {
            m.creditsPerOutputToken = pricing.double("creditsPerOutputToken")
            m.estimatedTokensPerChar = pricing.double("estimatedTokensPerChar", m.estimatedTokensPerChar)
        }
        return m
    }

    func languages() async throws -> [ServiceLanguage] {
        parseLanguages(try await http.send("GET", "/languages"))
    }

    /// Translates the texts (within the limits of `Me`: items, characters per item and per request). `source` is required: the model
    /// cannot detect it. A refusal for lack of quota is a `ServiceError` with `isQuota`.
    func translate(source: String, target: String, texts: [String]) async throws -> Result {
        let body: JSONObject = ["source": source, "target": target, "texts": texts]
        let o = try await http.send("POST", "/text", json: body, timeout: 300)
        var r = Result()
        r.items = o.objects("items").map { $0.string("text") ?? "" }
        r.chargedCredits = o.object("usage")?.double("chargedCredits") ?? 0
        guard r.items.count == texts.count else {
            throw ServiceError(status: 200, code: "bad_answer", message: L("The server's answer is not what was expected."))
        }
        return r
    }
}
