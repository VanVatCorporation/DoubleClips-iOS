import Foundation
import Observation
import StoreKit

// NOTE: this file deliberately does not import SwiftUI, so `Transaction` means StoreKit's Transaction here.

// MARK: - Catalog (ids only, never prices)

enum PlanTier: String, CaseIterable, Identifiable {
    case personal, pro, business
    var id: String { rawValue }
    /// Higher = bigger tier. Mirrors the App Store group levels (business > pro > personal).
    var rank: Int {
        switch self {
        case .personal: return 1
        case .pro: return 2
        case .business: return 3
        }
    }
}

enum PlanInterval: String, CaseIterable {
    case month, year

    init(_ api: StoreState.Interval) { self = api == .month ? .month : .year }
}

/// `vv.openeditz.<planKey>.<month|year>`. Six products, one subscription group "OpenEditz".
enum StoreCatalog {
    static func productID(_ tier: PlanTier, _ interval: PlanInterval) -> String {
        "vv.openeditz.\(tier.rawValue).\(interval.rawValue)"
    }

    static var allProductIDs: [String] {
        PlanTier.allCases.flatMap { tier in PlanInterval.allCases.map { productID(tier, $0) } }
    }

    static func parse(_ productID: String) -> (tier: PlanTier, interval: PlanInterval)? {
        let parts = productID.split(separator: ".").map(String.init)
        guard parts.count == 4, parts[0] == "vv", parts[1] == "openeditz",
              let tier = PlanTier(rawValue: parts[2]), let interval = PlanInterval(rawValue: parts[3]) else { return nil }
        return (tier, interval)
    }
}

// MARK: - Manager

/// StoreKit 2 purchases for the account tiers.
///
/// Rules:
///  - the UI shows what `GET /store/me` says; StoreKit entitlements are only ever *sent* to the server;
///  - `appAccountToken` = the account UUID, so the server can attach the purchase;
///  - a transaction is finished only after the server answered 200; anything else stays unfinished and is retried
///    (next launch, next time the app becomes active, or the Restore button).
@MainActor @Observable
final class PlanStore {
    /// Whether the app shows plans to buy. Debug builds only, until the pay server that accepts OpenEditz purchases is live and the
    /// products exist in App Store Connect: before that a purchase would be refused after the customer paid.
    #if DEBUG
    static let isEnabled = true
    #else
    static let isEnabled = false
    #endif

    static let shared = PlanStore(api: makeAPI())

    #if DEBUG
    static let usesFakePay = ProcessInfo.processInfo.arguments.contains("-FakePay")
    #endif

    struct Notice: Identifiable {
        let id = UUID()
        let title: String
        let message: String
        /// Set after `already_subscribed`: the alert then also offers Apple's refund sheet for this transaction.
        var refundTransactionID: UInt64? = nil
    }

    struct PendingChange {
        let tier: PlanTier
        let interval: PlanInterval
        let date: Date?
    }

    enum BuyLabel: Equatable { case subscribe, upgrade, downgrade, switchToMonthly, switchToYearly }

    enum CardAction: Equatable {
        case current
        case buy(BuyLabel)
        case unavailable      // server state or the store product is not loaded yet
        case none             // this account can't buy here right now (already subscribed elsewhere, pending, grace...)
    }

    // What the screens read
    private(set) var products: [String: Product] = [:]
    private(set) var productsFailed = false
    private(set) var state: StoreState?
    private(set) var stateFailed = false
    private(set) var tiers: [TierLimits] = []
    /// The yearly offer the server announces. 0 = no offer.
    private var offeredFreeMonths = 0
    /// "N months free" with yearly billing: the server's offer, but never more than the App Store prices really give.
    var yearlyFreeMonths: Int {
        let real = PlanTier.allCases.compactMap { tier -> Int? in
            guard let month = products[StoreCatalog.productID(tier, .month)]?.price, month > 0,
                  let year = products[StoreCatalog.productID(tier, .year)]?.price else { return nil }
            return Int((12.05 - NSDecimalNumber(decimal: year / month).doubleValue).rounded(.down))   // .05: price points like 19.99 for 10 x 1.99
        }
        guard let least = real.min() else { return 0 }
        return max(0, min(offeredFreeMonths, least))
    }
    private(set) var pendingChange: PendingChange?
    private(set) var isBusy = false
    private(set) var purchasingID: String?
    /// True while the plans sheet is open, so only one place shows the notice alert.
    var plansOpen = false
    var notice: Notice?
    /// Drives `.refundRequestSheet` (see `storeNotice`).
    var refundTransactionID: UInt64 = 0
    var refundSheetShown = false
    @ObservationIgnored var onEntitlementChanged: (() async -> Void)?

    // Internals
    private let api: any PayAPI
    @ObservationIgnored private var sessionAccountID: String?
    @ObservationIgnored private var accountToken: UUID?
    @ObservationIgnored private var updatesTask: Task<Void, Never>?
    @ObservationIgnored private var inFlight = Set<UInt64>()
    @ObservationIgnored private var lastSync = Date.distantPast

    init(api: any PayAPI) {
        self.api = api
        // Started at launch, before any screen: purchases can arrive at any time (Ask to Buy approval, renewals,
        // a purchase interrupted by the app being killed).
        updatesTask = Task { [weak self] in
            for await result in StoreKit.Transaction.updates {
                await self?.handleUpdate(result)
            }
        }
    }

    /// Real server client, or the fake when the debug build is started with the `-FakePay` launch argument.
    /// (Optionally `-FakePayScenario none|web|apple|drive|canceled|grace`, see FakePayAPI.)
    private static func makeAPI() -> any PayAPI {
        #if DEBUG
        let args = ProcessInfo.processInfo.arguments
        if usesFakePay {
            let scenario = args.firstIndex(of: "-FakePayScenario").flatMap { i in
                args.indices.contains(i + 1) ? FakePayAPI.Scenario(rawValue: args[i + 1]) : nil
            } ?? .noPlan
            return FakePayAPI(scenario: scenario)
        }
        #endif
        return PayClient()
    }

    // MARK: - Derived state

    var isEntitled: Bool { state?.isEntitled ?? false }

    /// Upgrade/downgrade between tiers is done by the store, so it is only offered for a subscription bought in this app.
    var canChangeTier: Bool {
        guard let state, state.isSoldHere else { return false }
        return state.state == .active || state.state == .canceled
    }

    var canStartPurchase: Bool { (state?.canPurchase ?? false) || canChangeTier }

    func limits(for tier: PlanTier) -> TierLimits? { tiers.first { $0.key == tier.rawValue } }

    func displayName(for tier: PlanTier) -> String { limits(for: tier)?.name ?? tier.rawValue.capitalized }

    func action(for tier: PlanTier, interval: PlanInterval) -> CardAction {
        guard let state else { return .unavailable }
        let heldTier = state.isEntitled ? state.plan.flatMap { PlanTier(rawValue: $0) } : nil
        let heldInterval = state.isEntitled ? state.interval.map { PlanInterval($0) } : nil
        if heldTier == tier, heldInterval == interval { return .current }
        guard canStartPurchase else { return .none }
        guard products[StoreCatalog.productID(tier, interval)] != nil else { return .unavailable }
        guard let heldTier else { return .buy(.subscribe) }
        if tier == heldTier { return .buy(interval == .year ? .switchToYearly : .switchToMonthly) }
        return .buy(tier.rank > heldTier.rank ? .upgrade : .downgrade)
    }

    // MARK: - Session

    /// Called whenever the signed-in account is known (login, app start, first successful /me). Idempotent.
    func beginSession(accountID: String) {
        guard sessionAccountID != accountID else { return }
        sessionAccountID = accountID
        accountToken = UUID(uuidString: accountID)
        state = nil
        stateFailed = false
        pendingChange = nil
        Task { await bootstrap(for: accountID) }
    }

    func endSession() {
        sessionAccountID = nil
        accountToken = nil
        state = nil
        stateFailed = false
        pendingChange = nil
        notice = nil
    }

    private func bootstrap(for accountID: String) async {
        await refreshState()
        await loadProducts()
        // "Restore" at login / app start: send the current entitlements (and anything left unfinished) to the server.
        await syncEntitlements(interactive: false)
        guard sessionAccountID == accountID else { return }
        await refreshPendingChange()
        await loadTiers()
    }

    /// App came back to the foreground: retry anything that could not be verified earlier (e.g. we were offline).
    func appBecameActive() {
        guard sessionAccountID != nil, Date().timeIntervalSince(lastSync) > 60 else { return }
        Task {
            await syncEntitlements(interactive: false)
            await refreshState()
            await refreshPendingChange()
        }
    }

    /// Everything the plans screen needs; cheap when already loaded.
    func refreshAll() async {
        await refreshState()
        await loadProducts()
        await refreshPendingChange()
        await loadTiers()
    }

    // MARK: - Loading

    func refreshState() async {
        guard let sid = sessionAccountID else { return }
        do {
            let fresh = try await api.storeMe()
            guard sessionAccountID == sid else { return }
            state = fresh
            stateFailed = false
        } catch {
            if sessionAccountID == sid { stateFailed = true }
        }
    }

    func loadProducts() async {
        guard products.isEmpty else { return }
        do {
            let found = try await Product.products(for: StoreCatalog.allProductIDs)
            products = Dictionary(uniqueKeysWithValues: found.map { ($0.id, $0) })
            productsFailed = found.isEmpty
        } catch {
            productsFailed = true
        }
    }

    private func loadTiers() async {
        // Asked every time the plans open, so an offer the server ended disappears without restarting the app.
        guard let list = try? await api.storePlans() else { return }
        tiers = list.plans
        offeredFreeMonths = list.yearlyFreeMonths ?? 0
    }

    /// The change the App Store has scheduled for the next renewal (downgrade, or month/year switch). Display only.
    func refreshPendingChange() async {
        guard state?.isSoldHere == true,
              let group = products.values.compactMap({ $0.subscription?.subscriptionGroupID }).first,
              let statuses = try? await Product.SubscriptionInfo.status(for: group),
              let current = statuses.first(where: { $0.state == .subscribed || $0.state == .inGracePeriod }),
              case .verified(let renewal) = current.renewalInfo,
              case .verified(let transaction) = current.transaction else {
            pendingChange = nil
            return
        }
        if renewal.willAutoRenew, let next = renewal.autoRenewPreference, next != transaction.productID,
           let parsed = StoreCatalog.parse(next) {
            pendingChange = PendingChange(tier: parsed.tier, interval: parsed.interval, date: transaction.expirationDate)
        } else {
            pendingChange = nil
        }
    }

    // MARK: - Purchase

    func purchase(_ product: Product) async {
        guard !isBusy else { return }
        guard sessionAccountID != nil else {
            post("Sign in required", "Please sign in again to subscribe.")
            return
        }
        guard let token = accountToken else {
            post("Can't subscribe", "This account can't be linked to an App Store purchase. Please sign out and sign in again.")
            return
        }
        guard canStartPurchase else { return }

        isBusy = true
        purchasingID = product.id
        defer { isBusy = false; purchasingID = nil }

        do {
            switch try await product.purchase(options: [.appAccountToken(token)]) {
            case .success(let result):
                if let fresh = await verifyAndFinish(result, interactive: true) {
                    // "Confirmed" only for an entitled state; PENDING is "waiting"; anything else is a failure.
                    switch fresh.state {
                    case .active, .grace, .canceled:
                        post("Subscription", "Thank you! Your plan is now active.")
                        await refreshPendingChange()
                    case .pending:
                        post("Waiting for payment", "Your payment is still being processed. Your plan will activate once it is confirmed.")
                    default:
                        post("Couldn't activate plan", "Something went wrong while activating your plan. It will be retried automatically.")
                        await refreshState()
                    }
                }
            case .pending:
                // Ask to Buy / SCA: the transaction arrives later through Transaction.updates.
                post("Waiting for approval", "Your purchase is waiting for approval. Your plan will activate as soon as it is approved.")
            case .userCancelled:
                break
            @unknown default:
                break
            }
        } catch let error as StoreKitError {
            switch error {
            case .userCancelled:
                break
            case .networkError:
                post("No connection", "The App Store couldn't be reached, so the purchase wasn't completed. Please try again when you're online.")
            default:
                post("Purchase failed", Lf("The purchase couldn't be completed: %@", error.localizedDescription))
            }
        } catch {
            post("Purchase failed", Lf("The purchase couldn't be completed: %@", error.localizedDescription))
        }
    }

    // MARK: - Restore

    /// The visible "Restore purchases" button: refresh from the App Store, then re-verify the current entitlements.
    func restore() async {
        guard sessionAccountID != nil, !isBusy else { return }
        isBusy = true
        defer { isBusy = false }

        do {
            try await AppStore.sync()
        } catch StoreKitError.userCancelled {
            return
        } catch {
            post("Restore failed", Lf("Purchases couldn't be restored: %@", error.localizedDescription))
            return
        }
        await syncEntitlements(interactive: true)
        await refreshState()
        await refreshPendingChange()
        if notice == nil {
            if isEntitled {
                post("Purchases restored", "Your subscription is active.")
            } else {
                post("Nothing to restore", "No active subscription was found for this Apple Account.")
            }
        }
    }

    // MARK: - Verification (client -> server)

    private func handleUpdate(_ result: VerificationResult<StoreKit.Transaction>) async {
        // No signed-in account yet: leave it unfinished. It is replayed after login (see syncEntitlements).
        guard sessionAccountID != nil else { return }
        if await verifyAndFinish(result, interactive: false) != nil {
            await refreshPendingChange()
        }
    }

    /// Current entitlements plus anything left unfinished (e.g. the app was killed mid-purchase), deduplicated.
    private func syncEntitlements(interactive: Bool) async {
        guard sessionAccountID != nil else { return }
        lastSync = Date()
        var results: [VerificationResult<StoreKit.Transaction>] = []
        var seen = Set<UInt64>()
        for await result in StoreKit.Transaction.currentEntitlements { results.append(result) }
        for await result in StoreKit.Transaction.unfinished { results.append(result) }
        for result in results {
            let id: UInt64
            switch result {
            case .verified(let t): id = t.id
            case .unverified(let t, _): id = t.id
            }
            guard seen.insert(id).inserted else { continue }
            _ = await verifyAndFinish(result, interactive: interactive)
        }
    }

    /// Sends the signed transaction to the server; finishes it only when the server answered 200.
    /// Returns the server's state when it accepted it (HTTP 200), nil otherwise.
    @discardableResult
    private func verifyAndFinish(_ result: VerificationResult<StoreKit.Transaction>, interactive: Bool) async -> StoreState? {
        guard let sid = sessionAccountID else { return nil }

        let transaction: StoreKit.Transaction
        switch result {
        case .verified(let t):
            transaction = t
        case .unverified:
            // Failed StoreKit's own signature check: never send, never finish.
            if interactive {
                post("Couldn't verify purchase", "This purchase couldn't be verified. You haven't been subscribed. Please try again later or contact Van Vat support.")
            }
            return nil
        }
        guard StoreCatalog.parse(transaction.productID) != nil else { return nil }
        // A transaction whose appAccountToken is not this account's UUID is never sent and never finished.
        // It belongs to another account on this Apple ID and is sent when that account signs in.
        guard let token = accountToken, transaction.appAccountToken == token else {
            if interactive { report(.wrongAccount, interactive: true, transactionID: transaction.id) }
            return nil
        }
        guard inFlight.insert(transaction.id).inserted else { return nil }
        defer { inFlight.remove(transaction.id) }

        do {
            let fresh = try await api.verifyApple(signedTransaction: result.jwsRepresentation)
            await transaction.finish()
            if sessionAccountID == sid {
                state = fresh
                stateFailed = false
            }
            await onEntitlementChanged?()
            return fresh
        } catch let error as PayError {
            if error == .alreadySubscribed {
                // Definitive and permanent: finish it, so it is not replayed at every launch.
                await transaction.finish()
                await refreshState()
            }
            report(error, interactive: interactive, transactionID: transaction.id)
            return nil
        } catch {
            if interactive { post("Couldn't verify purchase", "Something went wrong while activating your plan. It will be retried automatically.") }
            return nil
        }
    }

    /// Background retries stay silent; only something the user just did (buy / restore) shows a message.
    private func report(_ error: PayError, interactive: Bool, transactionID: UInt64 = 0) {
        // `already_subscribed` is shown even for a background replay, because the user has been charged for something that was not
        // granted. Once per transaction: a finished subscription stays in `currentEntitlements` and is sent again at every launch.
        let firstRefusal = error == .alreadySubscribed && markRefusalShown(transactionID)
        guard interactive || firstRefusal else { return }
        switch error {
        case .offline:
            post("Purchase received", "Your purchase went through with Apple, but we couldn't reach Van Vat to activate it yet. It will finish automatically when you're back online.")
        case .wrongAccount:
            post("Different account", "This purchase belongs to a different Van Vat account, so it wasn't applied to this one.")
        case .alreadySubscribed:
            notice = Notice(title: L("Already subscribed"),
                            message: L("You already have an active subscription somewhere else, so this purchase wasn't applied and we've recorded it for review. You can ask Apple for a refund, or contact Van Vat support."),
                            refundTransactionID: transactionID)
        case .pending:
            post("Waiting for approval", "Your purchase is waiting for approval. Your plan will activate as soon as it is approved.")
        case .unknownProduct:
            post("Not available", "This plan isn't available yet. Please try again later.")
        case .invalidToken:
            post("Couldn't verify purchase", "We couldn't verify this purchase. It will be retried automatically; if the problem continues, please contact Van Vat support.")
        case .unauthorized:
            post("Sign in required", "Your purchase is safe. Sign in again to activate your plan.")
        case .unavailable, .server:
            post("Couldn't activate plan", "Something went wrong on our side. Your purchase is safe and will be retried automatically.")
        }
    }

    /// True the first time this transaction is reported as refused.
    private func markRefusalShown(_ transactionID: UInt64) -> Bool {
        let key = "billing.refusedTransactions"
        let id = String(transactionID)
        var shown = UserDefaults.standard.stringArray(forKey: key) ?? []
        guard !shown.contains(id) else { return false }
        shown.append(id)
        UserDefaults.standard.set(shown, forKey: key)
        return true
    }

    /// Opens Apple's refund sheet for a purchase the server refused as a duplicate (the user asks, Apple decides).
    func requestRefund(_ transactionID: UInt64) {
        refundTransactionID = transactionID
        Task {
            try? await Task.sleep(for: .milliseconds(400))      // let the alert finish dismissing first
            refundSheetShown = true
        }
    }

    private func post(_ title: String, _ message: String) {
        notice = Notice(title: L(title), message: L(message))
    }
}
