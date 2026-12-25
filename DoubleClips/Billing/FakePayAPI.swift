#if DEBUG
import Foundation

/// Stand-in for the pay server, for trying the plans screen and local StoreKit purchases.
/// Debug builds only. Enable with the launch argument `-FakePay`; pick the starting account with
/// `-FakePayScenario none|web|apple|drive|canceled|grace` (Xcode: Edit Scheme > Run > Arguments).
///
/// The sample bodies are JSON, decoded with the real `StoreState` decoder, so this also checks that decoder.
final class FakePayAPI: PayAPI {
    enum Scenario: String {
        case noPlan = "none"    // no subscription anywhere: buy buttons shown
        case web                // active on another provider: buy buttons hidden, "Managed on Paddle"
        case apple              // pro / yearly / APPLE / ACTIVE
        case drive              // bought on Apple in VanVat Drive: no buy or switch buttons
        case canceled           // apple, auto-renew off
        case grace              // apple, payment problem
    }

    private var current: StoreState

    init(scenario: Scenario) {
        current = Self.decode(Self.json(for: scenario))
    }

    func storeMe() async throws -> StoreState {
        try? await Task.sleep(for: .milliseconds(300))
        return current
    }

    func verifyApple(signedTransaction: String) async throws -> StoreState {
        try? await Task.sleep(for: .milliseconds(500))
        guard let productID = Self.productID(inJWS: signedTransaction) else { throw PayError.invalidToken }
        let parts = productID.split(separator: ".").map(String.init)     // vv.openeditz.<plan>.<interval>
        guard parts.count == 4, parts[0] == "vv", parts[1] == "openeditz",
              ["personal", "pro", "business"].contains(parts[2]), ["month", "year"].contains(parts[3]) else {
            throw PayError.unknownProduct
        }
        // Another provider already holds the account: refuse and grant nothing.
        if current.isEntitled, !current.isSoldHere { throw PayError.alreadySubscribed }

        let isYear = parts[3] == "year"
        let end = Date().addingTimeInterval(isYear ? 365 * 86_400 : 30 * 86_400)
        current = Self.decode("""
        { "plan": "\(parts[2])", "interval": "\(isYear ? "YEAR" : "MONTH")", "provider": "APPLE", "state": "ACTIVE",
          "periodEnd": "\(ISO8601DateFormatter().string(from: end))", "autoRenew": true,
          "canPurchase": false, "reason": "already_subscribed",
          "manage": { "kind": "apple", "url": "https://apps.apple.com/account/subscriptions" }, "app": "openeditz" }
        """)
        return current
    }

    /// All numbers are made up.
    func storePlans() async throws -> StorePlans {
        try? await Task.sleep(for: .milliseconds(200))
        let json = """
        { "plans": [
          { "key": "free", "name": "Free", "sortOrder": 10, "storageBytes": 1073741824, "maxFileBytes": 1073741824,
            "uploadBytesPerDay": 1073741824, "downloadBytesPerDay": 1073741824, "computeCreditsPerDay": 100 },
          { "key": "personal", "name": "Personal", "sortOrder": 20, "storageBytes": 10737418240, "maxFileBytes": 1073741824,
            "uploadBytesPerDay": 10737418240, "downloadBytesPerDay": 10737418240, "computeCreditsPerDay": 1000 },
          { "key": "pro", "name": "Pro", "sortOrder": 30, "storageBytes": 21474836480, "maxFileBytes": 2147483648,
            "uploadBytesPerDay": 21474836480, "downloadBytesPerDay": 21474836480, "computeCreditsPerDay": 2000 },
          { "key": "business", "name": "Business", "sortOrder": 40, "storageBytes": 32212254720, "maxFileBytes": 3221225472,
            "uploadBytesPerDay": 32212254720, "downloadBytesPerDay": 32212254720, "computeCreditsPerDay": 3000 } ],
          "yearlyFreeMonths": 2 }
        """
        return try JSONDecoder().decode(StorePlans.self, from: Data(json.utf8))
    }

    // MARK: - Sample bodies

    private static func json(for scenario: Scenario) -> String {
        switch scenario {
        case .apple:
            return """
            { "plan": "pro", "interval": "YEAR", "provider": "APPLE", "state": "ACTIVE",
              "periodEnd": "2027-12-16T10:00:00Z", "autoRenew": true,
              "canPurchase": false, "reason": "already_subscribed",
              "manage": { "kind": "apple", "url": "https://apps.apple.com/account/subscriptions" }, "app": "openeditz" }
            """
        case .canceled:
            return """
            { "plan": "pro", "interval": "MONTH", "provider": "APPLE", "state": "CANCELED",
              "periodEnd": "2027-01-16T10:00:00Z", "autoRenew": false,
              "canPurchase": false, "reason": "already_subscribed",
              "manage": { "kind": "apple", "url": "https://apps.apple.com/account/subscriptions" }, "app": "openeditz" }
            """
        case .grace:
            return """
            { "plan": "personal", "interval": "MONTH", "provider": "APPLE", "state": "GRACE",
              "periodEnd": "2026-12-20T10:00:00Z", "autoRenew": true,
              "canPurchase": false, "reason": "already_subscribed",
              "manage": { "kind": "apple", "url": "https://apps.apple.com/account/subscriptions" }, "app": "openeditz" }
            """
        case .drive:
            return """
            { "plan": "personal", "interval": "MONTH", "provider": "APPLE", "state": "ACTIVE",
              "periodEnd": "2027-01-16T10:00:00Z", "autoRenew": true,
              "canPurchase": false, "reason": "already_subscribed",
              "manage": { "kind": "apple", "url": "https://apps.apple.com/account/subscriptions" }, "app": "drive" }
            """
        case .web:
            return """
            { "plan": "pro", "interval": "YEAR", "provider": "PADDLE", "state": "ACTIVE",
              "periodEnd": "2027-12-16T10:00:00Z", "autoRenew": true,
              "canPurchase": false, "reason": "already_subscribed", "manage": null }
            """
        case .noPlan:
            return """
            { "plan": null, "interval": null, "provider": null, "state": "NONE",
              "periodEnd": null, "autoRenew": false, "canPurchase": true, "reason": null, "manage": null }
            """
        }
    }

    private static func decode(_ json: String) -> StoreState {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return (try? decoder.decode(StoreState.self, from: Data(json.utf8))) ?? StoreState()
    }

    /// `productId` from the (unchecked) payload of a StoreKit JWS: the middle, base64url-encoded part.
    private static func productID(inJWS jws: String) -> String? {
        let pieces = jws.split(separator: ".")
        guard pieces.count == 3 else { return nil }
        var b64 = pieces[1].replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
        while b64.count % 4 != 0 { b64 += "=" }
        guard let data = Data(base64Encoded: b64),
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return nil }
        return object["productId"] as? String
    }
}
#endif
