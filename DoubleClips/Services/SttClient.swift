import Foundation

/// Client of the speech-to-text service (api.vanvatcorp.com/services/speech-to-text): the account's compute quota and prices (`me()`),
/// the languages, and the audio jobs (send audio, poll the segments, cancel). Same auth as the Drive client. A `403 tos_required`
/// shows the terms popup and repeats the call once (see ServiceHTTP).
final class SttClient: @unchecked Sendable {
    private let http = ServiceHTTP(base: "https://api.vanvatcorp.com/services/speech-to-text")

    /// GET /me: the account's compute quota (in credits), the engine state, the limits and the prices.
    struct Me {
        var planName = ""
        var creditsUsed = 0.0, creditsLimit = 0.0
        var ready = false, translateReady = false
        var maxUploadBytes: Int64 = 0
        var maxAudioSeconds = 0
        var creditsPerAudioMinute = 0.0, minBilledSeconds = 0.0, autoDetectSurchargeCredits = 0.0, wordTimestampsMultiplier = 1.0
        var translateCreditsPerAudioMinute = 0.0

        var remaining: Double { max(0, creditsLimit - creditsUsed) }
    }

    struct Segment {
        let id: Int
        let start: Double
        let end: Double
        let text: String
        /// When each word is said, or nil when word timestamps weren't asked for.
        let words: [Word]?
    }

    /// One spoken word, in seconds of the audio that was sent.
    struct Word {
        let start: Double
        let end: Double
        let text: String
    }

    /// One translated segment: `id` is the id of the `Segment` it translates.
    struct TranslatedItem {
        let id: Int
        let text: String
    }

    /// The translation part of a job that asked for `translateTo`. `state`: pending | running | done | skipped | failed | canceled.
    /// `skipReason` (when skipped): same_language | unknown_source | no_speech. A failed translation never fails the job: the transcript
    /// stays. `items` holds only the NEW ones since the `translationSince` that was asked.
    struct Translation {
        var target = "", state = ""
        var skipReason: String?
        var errorCode: String?, errorMessage: String?
        var done = 0, total = 0, count = 0
        var items: [TranslatedItem] = []

        var isSkipped: Bool { state == "skipped" }
        var isFailed: Bool { state == "failed" }
    }

    /// One job as the server shows it. `segments` holds only the NEW ones since the `since` that was asked.
    struct Job {
        var id = "", status = "", phase = ""
        var position = 0
        var progress = 0.0, audioSeconds = 0.0, costCredits = 0.0, chargedCredits = 0.0
        var errorCode: String?, errorMessage: String?
        var language: String?
        var segments: [Segment] = []
        /// nil unless the job was sent with a translateTo.
        var translation: Translation?

        var isOver: Bool { status == "done" || status == "failed" || status == "canceled" }
        var isFailed: Bool { status == "failed" }
    }

    static var hasSession: Bool { ServiceHTTP.hasSession }

    // MARK: - Calls

    func me() async throws -> Me {
        let o = try await http.send("GET", "/me")
        var m = Me()
        m.planName = o.object("plan")?.string("name") ?? ""
        if let compute = o.object("compute") {
            m.creditsUsed = compute.double("used")
            m.creditsLimit = compute.double("limit")
        }
        m.ready = o.flag("ready")
        if let limits = o.object("limits") {
            m.maxUploadBytes = Int64(limits.double("maxUploadBytes"))
            m.maxAudioSeconds = limits.integer("maxAudioSeconds")
        }
        if let pricing = o.object("pricing") {
            m.creditsPerAudioMinute = pricing.double("creditsPerAudioMinute")
            m.minBilledSeconds = pricing.double("minBilledSeconds")
            m.autoDetectSurchargeCredits = pricing.double("autoDetectSurchargeCredits")
            m.wordTimestampsMultiplier = pricing.double("wordTimestampsMultiplier", 1)
        }
        if let translate = o.object("translate") {
            m.translateReady = translate.flag("ready")
            m.translateCreditsPerAudioMinute = translate.double("estimatedCreditsPerAudioMinute")
        }
        return m
    }

    func languages() async throws -> [ServiceLanguage] {
        parseLanguages(try await http.send("GET", "/languages"))
    }

    /// Sends the audio and starts a job. The price is the server's own measurement of the audio; a refusal for lack of quota is a
    /// `ServiceError` with `isQuota`. `language`: an ISO code, or nil for auto-detect. `translateTo`: an ISO code, or nil for none.
    func submit(audio: URL, language: String?, wordTimestamps: Bool, translateTo: String?) async throws -> Job {
        var fields: [(name: String, value: String)] = [
            ("language", (language ?? "").isEmpty ? "auto" : language!),
            ("wordTimestamps", wordTimestamps ? "true" : "false"),
        ]
        if let translateTo, !translateTo.isEmpty { fields.append(("translateTo", translateTo)) }
        let file = try Data(contentsOf: audio)
        let o = try await http.send("POST", "/jobs", multipart: ServiceHTTP.Multipart(fields: fields, file: file), timeout: 600)
        return Self.job(o)
    }

    /// The job now. `since` = how many segments the caller already has and `translationSince` = how many translated ones: only the newer
    /// ones come back. A 404 (`not_found`) means the job expired or the server restarted.
    func job(id: String, since: Int, translationSince: Int) async throws -> Job {
        let q = [("since", String(max(0, since))), ("translationSince", String(max(0, translationSince)))]
        return Self.job(try await http.send("GET", "/jobs/" + Self.escape(id), query: q))
    }

    /// Cancel a running job (the unprocessed part is refunded), or forget a finished one.
    func cancel(id: String) async throws {
        _ = try await http.send("DELETE", "/jobs/" + Self.escape(id))
    }

    // MARK: - Reading a job

    private static func escape(_ s: String) -> String {
        s.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed.subtracting(CharacterSet(charactersIn: "/"))) ?? s
    }

    private static func job(_ envelope: JSONObject) -> Job {
        var job = Job()
        guard let j = envelope.object("job") else { return job }
        job.id = j.string("id") ?? ""
        job.status = j.string("status") ?? ""
        job.phase = j.string("phase") ?? ""
        job.position = j.integer("position")
        job.progress = j.double("progress")
        job.audioSeconds = j.double("audioSeconds")
        job.costCredits = j.double("costCredits")
        job.chargedCredits = j.double("chargedCredits")
        if let err = j.object("error") {
            job.errorCode = err.string("code")
            job.errorMessage = err.string("message")
        }
        if let tr = j.object("translation") {
            var t = Translation()
            t.target = tr.string("target") ?? ""
            t.state = tr.string("state") ?? ""
            t.skipReason = tr.string("skipReason")
            t.done = tr.integer("done")
            t.total = tr.integer("total")
            t.count = tr.integer("count")
            if let te = tr.object("error") {
                t.errorCode = te.string("code")
                t.errorMessage = te.string("message")
            }
            t.items = tr.objects("items").map { TranslatedItem(id: $0.integer("id", -1), text: $0.string("text") ?? "") }
            job.translation = t
        }
        if let result = j.object("result") {
            job.language = result.string("language")
            var heard: [Segment] = []
            for s in result.objects("segments") {
                let words = s.objects("words").map { Word(start: $0.double("start"), end: $0.double("end"), text: $0.string("text") ?? "") }
                heard.append(Segment(id: s.integer("id", heard.count), start: s.double("start"), end: s.double("end"), text: s.string("text") ?? "", words: words.isEmpty ? nil : words))
            }
            job.segments = heard
        }
        return job
    }
}
