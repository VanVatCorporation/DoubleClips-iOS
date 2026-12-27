import SwiftUI
import StoreKit

// The in-app plans screen. It never shows a price of its own: prices are `Product.displayPrice`.
// It never links to a website. Limits come from the public tier list, entitlement from `GET /store/me`.

@MainActor struct PlansView: View {
    @Environment(\.dismiss) private var dismiss
    @State private var interval: PlanInterval = .year
    @State private var showManage = false
    @Environment(\.colorScheme) private var scheme

    private var billing: PlanStore { .shared }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    SubscriptionStatusView(showManage: $showManage)
                        .padding()
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background { statusGlow.clipShape(RoundedRectangle(cornerRadius: 14)) }
                        .background(.background.secondary, in: RoundedRectangle(cornerRadius: 14))

                    Picker("Billing period", selection: $interval) {
                        Text("Monthly").tag(PlanInterval.month)
                        Text("Yearly").tag(PlanInterval.year)
                    }
                    .pickerStyle(.segmented)

                    if interval == .year, billing.yearlyFreeMonths > 0 {
                        Label { Text(verbatim: Lf("%lld months free", billing.yearlyFreeMonths)) } icon: { Image(systemName: "gift") }
                            .font(.footnote.weight(.semibold))
                            .foregroundStyle(.green)
                    }

                    if billing.productsFailed {
                        Text("Prices couldn't be loaded. Check your connection and try again.")
                            .font(.footnote).foregroundStyle(.secondary)
                        Button("Try again") { Task { await billing.loadProducts() } }
                    }

                    ForEach(PlanTier.allCases) { tier in card(tier) }

                    if let s = billing.state, !billing.canStartPurchase, s.reason != "plan_managed" {
                        Text("To change your plan, use the place where you subscribed.")
                            .font(.footnote).foregroundStyle(.secondary)
                    }

                    footer
                }
                .padding()
            }
            .navigationTitle("Plans")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .cancellationAction) { Button("Close") { dismiss() } } }
            .manageSubscriptionsSheet(isPresented: $showManage)
            .onChange(of: showManage) { _, shown in
                if !shown { Task { await billing.refreshAll() } }
            }
            .storeNotice(billing, inPlans: true)
            .task {
                billing.plansOpen = true
                await billing.refreshAll()
                if let s = billing.state, s.isEntitled, let i = s.interval { interval = PlanInterval(i) }
            }
            .onDisappear { billing.plansOpen = false }
        }
    }

    /// The plan the account has, on a glow of its colour.
    @ViewBuilder private var statusGlow: some View {
        if let s = billing.state, s.isEntitled, let plan = s.plan {
            LinearGradient(colors: [PlanLook.tone(plan, dark: scheme == .dark).opacity(0.24), .clear], startPoint: .leading, endPoint: .trailing)
        }
    }

    // MARK: - Tier card

    private func card(_ tier: PlanTier) -> some View {
        let action = billing.action(for: tier, interval: interval)
        let product = billing.products[StoreCatalog.productID(tier, interval)]
        let limits = billing.limits(for: tier)
        let dark = scheme == .dark
        let tone = PlanLook.tone(tier.rawValue, dark: dark)

        return VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .firstTextBaseline) {
                PlanLogo(key: tier.rawValue, name: billing.displayName(for: tier))
                Spacer()
                if action == .current {
                    Text("Current plan")
                        .font(.caption.bold())
                        .padding(.horizontal, 8).padding(.vertical, 3)
                        .foregroundStyle(tone)
                        .background(tone.opacity(0.15), in: Capsule())
                }
            }

            Text(PlanLook.about(tier)).font(.subheadline).foregroundStyle(.secondary)

            if let product {
                Text(verbatim: priceLine(product)).font(.title3.bold())
            } else {
                Text("Price unavailable").font(.subheadline).foregroundStyle(.secondary)
            }

            if let limits {
                VStack(alignment: .leading, spacing: 4) {
                    if let v = limits.storageBytes { row("Storage", StorageModel.bytes(v)) }
                    if let v = limits.maxFileBytes { row("Largest file", StorageModel.bytes(v)) }
                    if let v = limits.uploadBytesPerDay { row("Daily upload", StorageModel.bytes(v)) }
                    if let v = limits.downloadBytesPerDay { row("Daily download", StorageModel.bytes(v)) }
                    if let v = limits.computeCreditsPerDay { row("Compute credits per day", QuotaText.credits(v)) }
                }
                .font(.footnote)
            }

            if case .buy(let label) = action, let product {
                Button {
                    Task { await billing.purchase(product) }
                } label: {
                    HStack {
                        if billing.purchasingID == product.id { ProgressView() }
                        Text(buyTitle(label)).bold().foregroundStyle(PlanLook.onTone(dark: dark))
                    }
                    .frame(maxWidth: .infinity)
                }
                .buttonStyle(.borderedProminent)
                .tint(tone)
                .disabled(billing.isBusy)
            }
        }
        .padding()
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(PlanLook.tint(tier.rawValue, dark: dark), in: RoundedRectangle(cornerRadius: 14))
        .background(.background.secondary, in: RoundedRectangle(cornerRadius: 14))
        .overlay {
            if action == .current { RoundedRectangle(cornerRadius: 14).strokeBorder(tone, lineWidth: 2) }
        }
    }

    private func row(_ label: LocalizedStringKey, _ value: String) -> some View {
        HStack {
            Text(label).foregroundStyle(.secondary)
            Spacer()
            Text(verbatim: value)
        }
    }

    private func priceLine(_ product: Product) -> String {
        if product.subscription?.subscriptionPeriod.unit == .year {
            return Lf("%@ / year", product.displayPrice)
        }
        return Lf("%@ / month", product.displayPrice)
    }

    private func buyTitle(_ label: PlanStore.BuyLabel) -> LocalizedStringKey {
        switch label {
        case .subscribe: return "Subscribe"
        case .upgrade: return "Upgrade"
        case .downgrade: return "Downgrade"
        case .switchToMonthly: return "Switch to monthly"
        case .switchToYearly: return "Switch to yearly"
        }
    }

    // MARK: - Footer (auto-renew disclosure, restore, legal)

    private var footer: some View {
        VStack(alignment: .leading, spacing: 10) {
            Button {
                Task { await billing.restore() }
            } label: {
                Text("Restore purchases")
            }
            .disabled(billing.isBusy)

            Text("Subscriptions renew automatically at the end of each period until you cancel at least 24 hours before it ends. Payment is charged to your Apple Account. You can manage or cancel in your Apple Account settings. The App Store applies upgrades right away and other changes when the current period ends.")
                .font(.caption).foregroundStyle(.secondary)

            HStack(spacing: 16) {
                Link("Terms of Service", destination: OpenEditzTerms.pageURL(slug: "terms", lang: AppLanguage.currentCode))
                Link("Privacy Policy", destination: OpenEditzTerms.pageURL(slug: "privacy", lang: AppLanguage.currentCode))
            }
            .font(.caption)
        }
    }
}

// MARK: - Subscription status (plans sheet header and Account tab)

/// What the server says about the account's subscription, plus Manage for App Store subscriptions.
/// For any other provider it is plain text: "Managed on <provider>", no link.
@MainActor struct SubscriptionStatusView: View {
    @Binding var showManage: Bool

    private var billing: PlanStore { .shared }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            if let s = billing.state {
                content(for: s)
            } else if billing.stateFailed {
                Text("Couldn't check your subscription.")
                Button("Try again") { Task { await billing.refreshState() } }
            } else {
                ProgressView()
            }
        }
    }

    @ViewBuilder private func content(for s: StoreState) -> some View {
        if s.isEntitled {
            if let plan = s.plan { PlanLogo(key: plan, name: name(plan), size: 26) }
            Label {
                Text(s.interval == nil ? "Current plan" : s.interval == .year ? "Yearly" : "Monthly").font(.headline)
            } icon: {
                Image(systemName: s.state == .grace ? "exclamationmark.triangle.fill" : "checkmark.seal.fill")
                    .foregroundStyle(s.state == .grace ? .orange : .green)
            }
            if let line = statusLine(s) { Text(verbatim: line).font(.subheadline).foregroundStyle(.secondary) }
            if let change = billing.pendingChange {
                Text(verbatim: pendingLine(change)).font(.subheadline).foregroundStyle(.secondary)
            }
            if s.isSoldHere {
                Button("Manage subscription") { showManage = true }
            } else if s.reason == "plan_managed" {
                Text("Your plan is managed by Van Vat.").font(.subheadline).foregroundStyle(.secondary)
            } else if let provider = s.provider {
                Text(verbatim: Lf("Managed on %@", s.app == "drive" ? "VanVat Drive" : providerName(provider)))
                    .font(.subheadline).foregroundStyle(.secondary)
                // Bought in VanVat Drive: our own manage sheet only knows this app's subscriptions, Apple's page lists them all.
                if provider == .apple, let link = s.manage?.url.flatMap({ URL(string: $0) }) {
                    Link("Manage subscription", destination: link)
                }
            }
        } else if s.reason == "plan_managed" {
            Text("Your plan is managed by Van Vat.").font(.headline)
        } else if s.state == .pending {
            Text("Your purchase is waiting for approval.").font(.headline)
        } else if s.state == .expired || s.state == .refunded, let end = s.periodEnd {
            Text("No active subscription").font(.headline)
            Text(verbatim: Lf("Your last plan ended on %@", Self.date(end)))
                .font(.subheadline).foregroundStyle(.secondary)
        } else {
            Text("No active subscription").font(.headline)
        }
    }

    private func name(_ plan: String) -> String { PlanTier(rawValue: plan).map { billing.displayName(for: $0) } ?? plan.capitalized }

    private func statusLine(_ s: StoreState) -> String? {
        guard let end = s.periodEnd else { return nil }
        switch s.state {
        case .grace:
            return L("There's a problem with your payment. Update your payment method to keep your plan.")
        case .canceled:
            return Lf("Ends on %@ and won't renew", Self.date(end))
        default:
            return s.autoRenew ? Lf("Renews on %@", Self.date(end))
                               : Lf("Ends on %@ and won't renew", Self.date(end))
        }
    }

    private func pendingLine(_ change: PlanStore.PendingChange) -> String {
        let name = PlanLook.fullName(change.tier.rawValue, billing.displayName(for: change.tier))
        let period = change.interval == .year ? L("Yearly") : L("Monthly")
        let target = "\(name) · \(period)"
        guard let date = change.date else { return Lf("Changing to %@ at the end of this period", target) }
        return Lf("Changing to %@ on %@", target, Self.date(date))
    }

    private static func date(_ d: Date) -> String {
        d.formatted(Date.FormatStyle(date: .abbreviated, time: .omitted, locale: Locale(identifier: AppLanguage.currentCode)))
    }

    private func providerName(_ provider: StoreState.Provider) -> String {
        switch provider {
        case .wallet: return "VanVat Pay"
        case .paddle: return "Paddle"
        case .creem: return "Creem"
        case .google: return "Google Play"
        case .apple: return "App Store"
        default: return provider.rawValue.capitalized
        }
    }
}

// MARK: - Notice alert

extension View {
    /// One alert for PlanStore's notices. The plans sheet and the Account tab both use it; only the one that is
    /// currently in front (`plansOpen`) shows it.
    func storeNotice(_ billing: PlanStore, inPlans: Bool) -> some View {
        alert(billing.notice?.title ?? "", isPresented: Binding(
            get: { billing.notice != nil && billing.plansOpen == inPlans },
            set: { if !$0 { billing.notice = nil } }
        ), presenting: billing.notice) { notice in
            if let id = notice.refundTransactionID {
                Button("Request a refund") { billing.requestRefund(id) }
            }
            Button("OK", role: .cancel) {}
        } message: { notice in
            Text(verbatim: notice.message)
        }
        .refundRequestSheet(for: billing.refundTransactionID, isPresented: Binding(
            get: { billing.refundSheetShown && billing.plansOpen == inPlans },
            set: { billing.refundSheetShown = $0 }
        ))
    }
}
