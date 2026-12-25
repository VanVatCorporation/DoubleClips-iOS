import Foundation

// The pay server's side of the account plans.
// Buying is in PlanStore.swift. Nothing here knows a price.

// MARK: - GET /store/me

/// What the server says about the account's subscription. The UI decides what to show from this,
/// never from the device's StoreKit entitlements.
struct StoreState: Decodable, Sendable, Equatable {
    /// WALLET | PADDLE | CREEM | APPLE | GOOGLE. Unknown values are kept as they are.
    struct Provider: RawRepresentable, Decodable, Sendable, Hashable {
        let rawValue: String
        init(rawValue: String) { self.rawValue = rawValue }
        init(from decoder: Decoder) throws { rawValue = try decoder.singleValueContainer().decode(String.self) }

        static let wallet = Provider(rawValue: "WALLET")
        static let paddle = Provider(rawValue: "PADDLE")
        static let creem = Provider(rawValue: "CREEM")
        static let apple = Provider(rawValue: "APPLE")
        static let google = Provider(rawValue: "GOOGLE")
    }

    enum Interval: String, Decodable, Sendable { case month = "MONTH", year = "YEAR" }

    enum State: Decodable, Sendable, Equatable {
        case noPlan        // NONE
        case active, grace, pending, canceled, expired, refunded
        case unknown

        init(from decoder: Decoder) throws {
            switch try decoder.singleValueContainer().decode(String.self) {
            case "NONE": self = .noPlan
            case "ACTIVE": self = .active
            case "GRACE": self = .grace
            case "PENDING": self = .pending
            case "CANCELED": self = .canceled
            case "EXPIRED": self = .expired
            case "REFUNDED": self = .refunded
            default: self = .unknown
            }
        }
    }

    struct Manage: Decodable, Sendable, Equatable {
        let kind: String
        let url: String?
        init(kind: String, url: String?) { self.kind = kind; self.url = url }
    }

    /// `personal` | `pro` | `business`; nil when there is no plan.
    let plan: String?
    let interval: Interval?
    let provider: Provider?
    let state: State
    let periodEnd: Date?
    let autoRenew: Bool
    let canPurchase: Bool
    /// `already_subscribed` | `pending` when `canPurchase` is false.
    let reason: String?
    let manage: Manage?
    /// The app that sold a store subscription: `drive` | `openeditz`. Nil for other providers and from an older server.
    let app: String?

    /// ACTIVE, GRACE and CANCELED all still grant the plan (CANCELED until `periodEnd`). PENDING does not.
    var isEntitled: Bool { state == .active || state == .grace || state == .canceled }

    /// Bought in the App Store through this app. Only then can this app switch the plan: for one bought in VanVat Drive it would
    /// start a second, separately charged subscription. No `app` (an older server) counts as not ours.
    var isSoldHere: Bool { provider == .apple && app == "openeditz" }

    init(plan: String? = nil, interval: Interval? = nil, provider: Provider? = nil, state: State = .noPlan,
                periodEnd: Date? = nil, autoRenew: Bool = false, canPurchase: Bool = true,
                reason: String? = nil, manage: Manage? = nil, app: String? = nil) {
        self.plan = plan; self.interval = interval; self.provider = provider; self.state = state
        self.periodEnd = periodEnd; self.autoRenew = autoRenew; self.canPurchase = canPurchase
        self.reason = reason; self.manage = manage; self.app = app
    }

    private enum CodingKeys: String, CodingKey {
        case plan, interval, provider, state, periodEnd, autoRenew, canPurchase, reason, manage, app
    }

    /// Tolerant on purpose: a missing or unknown field never fails the whole screen. A missing `canPurchase` means "no".
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        plan = try? c.decodeIfPresent(String.self, forKey: .plan)
        interval = try? c.decodeIfPresent(Interval.self, forKey: .interval)
        provider = try? c.decodeIfPresent(Provider.self, forKey: .provider)
        state = (try? c.decode(State.self, forKey: .state)) ?? .unknown
        periodEnd = try? c.decodeIfPresent(Date.self, forKey: .periodEnd)
        autoRenew = (try? c.decodeIfPresent(Bool.self, forKey: .autoRenew)) ?? false
        canPurchase = (try? c.decodeIfPresent(Bool.self, forKey: .canPurchase)) ?? false
        reason = try? c.decodeIfPresent(String.self, forKey: .reason)
        manage = try? c.decodeIfPresent(Manage.self, forKey: .manage)
        app = try? c.decodeIfPresent(String.self, forKey: .app)
    }
}

// MARK: - Errors

enum PayError: Error, Sendable, Equatable {
    case invalidToken          // invalid_token: the signed transaction does not verify
    case wrongAccount          // wrong_account: appAccountToken is not this account's UUID
    case alreadySubscribed     // already_subscribed (409): another provider is active, nothing was granted
    case pending               // pending (Google only)
    case unknownProduct        // unknown_product
    case unavailable           // not_available / provider_error (503): the server or the store is not reachable, retry later
    case unauthorized          // 401
    case offline               // no connection / timeout
    case server(status: Int, message: String)

    init(status: Int, code: String?, message: String) {
        switch code {
        case "invalid_token": self = .invalidToken
        case "wrong_account": self = .wrongAccount
        case "already_subscribed": self = .alreadySubscribed
        case "pending": self = .pending
        case "unknown_product": self = .unknownProduct
        case "not_available", "provider_error": self = .unavailable
        default: self = status == 401 ? .unauthorized : .server(status: status, message: message)
        }
    }
}

// MARK: - Calls

protocol PayAPI: Sendable {
    func storeMe() async throws -> StoreState
    /// `signedTransaction` is the signed JWS string of the verified transaction.
    func verifyApple(signedTransaction: String) async throws -> StoreState
    /// `GET /store/plans`: limits of every public tier (the free tier included), no prices.
    func storePlans() async throws -> StorePlans
}

/// The real server, with the same bearer token as the Drive API.
struct PayClient: PayAPI {
    private static let base = URL(string: "https://pay.vanvatcorp.com/api/v2/pay")!
    /// A purchase must not hang on a dead connection: 25 seconds, then it is retried later.
    private static let session: URLSession = {
        let c = URLSessionConfiguration.ephemeral
        c.httpShouldSetCookies = false            // Bearer only; never mix with the browser cookie
        c.httpCookieAcceptPolicy = .never
        c.waitsForConnectivity = false
        c.timeoutIntervalForRequest = 25
        c.timeoutIntervalForResource = 25
        return URLSession(configuration: c)
    }()

    func storeMe() async throws -> StoreState { try await call(StoreState.self, "/store/me") }
    func storePlans() async throws -> StorePlans { try await call(StorePlans.self, "/store/plans") }
    func verifyApple(signedTransaction: String) async throws -> StoreState {
        try await call(StoreState.self, "/store/apple/verify", body: ["signedTransaction": signedTransaction])
    }

    private func call<T: Decodable>(_ type: T.Type, _ path: String, body: [String: String]? = nil) async throws -> T {
        var request = URLRequest(url: URL(string: Self.base.absoluteString + path)!)
        if let token = DoubleClipsDrive.sessionToken() { request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization") }
        if let body {
            request.httpMethod = "POST"
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.httpBody = try JSONEncoder().encode(body)
        }
        let data: Data, response: URLResponse
        do { (data, response) = try await Self.session.data(for: request) }
        catch is URLError { throw PayError.offline }
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        guard (200..<300).contains(status) else {
            let object = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
            // The pay server names the code `error` (the Drive API says `code`).
            throw PayError(status: status, code: object?["error"] as? String, message: object?["message"] as? String ?? "")
        }
        do { return try JSONDecoder.drive.decode(type, from: data) }
        catch { throw PayError.server(status: status, message: error.localizedDescription) }
    }
}

// MARK: - Tier limits (GET /store/plans, no prices)

struct StorePlans: Decodable, Sendable {
    let plans: [TierLimits]
    /// "N months free" next to yearly billing. 0 or missing = no offer.
    let yearlyFreeMonths: Int?
}

/// One tier's limits. The price always comes from the store, never from here.
struct TierLimits: Decodable, Sendable, Equatable, Identifiable {
    let key: String            // free | personal | pro | business
    let name: String
    let sortOrder: Int?
    let storageBytes: Int64?
    let maxFileBytes: Int64?
    let uploadBytesPerDay: Int64?
    let downloadBytesPerDay: Int64?
    let computeCreditsPerDay: Double?
    var id: String { key }

    init(key: String, name: String, sortOrder: Int? = nil, storageBytes: Int64? = nil, maxFileBytes: Int64? = nil,
                uploadBytesPerDay: Int64? = nil, downloadBytesPerDay: Int64? = nil, computeCreditsPerDay: Double? = nil) {
        self.key = key; self.name = name; self.sortOrder = sortOrder; self.storageBytes = storageBytes
        self.maxFileBytes = maxFileBytes; self.uploadBytesPerDay = uploadBytesPerDay
        self.downloadBytesPerDay = downloadBytesPerDay; self.computeCreditsPerDay = computeCreditsPerDay
    }
}
