import SwiftUI

// Where the plans screen hooks into the app: the button that opens it, and the signed-in account the store works for.

/// "See plans" for the action row of an alert. Shows nothing while the app doesn't sell plans (PlanStore.isEnabled).
@MainActor struct SeePlansButton: View {
    @Binding var isPresented: Bool

    var body: some View {
        if PlanStore.isEnabled { Button("See plans") { isPresented = true } }
    }
}

extension View {
    func plansSheet(_ isPresented: Binding<Bool>) -> some View {
        sheet(isPresented: isPresented) { PlansView() }
    }

    /// Once, at the root: follows the signed-in account, retries unconfirmed purchases when the app comes back, and shows what the store
    /// has to say while the plans screen is closed. `onChange` runs when a purchase changed the account's plan.
    @ViewBuilder func planSessions(onChange: @escaping () async -> Void) -> some View {
        if PlanStore.isEnabled { modifier(PlanSessions(onPlanChange: onChange)) } else { self }
    }
}

@MainActor private struct PlanSessions: ViewModifier {
    let onPlanChange: () async -> Void
    @ObservedObject private var auth = AuthRepository.shared
    @Environment(\.scenePhase) private var scenePhase
    @State private var showPlans = false

    /// The account UUID (`/api/profile`), which purchases are linked to.
    private var account: String? {
        #if DEBUG
        if PlanStore.usesFakePay { return auth.currentUser?.id ?? "0190D0A8-AAAA-7BBB-8CCC-123456789ABC" }
        #endif
        return auth.currentUser?.id
    }

    func body(content: Content) -> some View {
        content
            .task(id: account) {
                PlanStore.shared.onEntitlementChanged = onPlanChange
                if let account { PlanStore.shared.beginSession(accountID: account) } else { PlanStore.shared.endSession() }
                #if DEBUG
                if PlanStore.usesFakePay { showPlans = true }      // straight to the screen, no sign-in needed
                #endif
            }
            .onChange(of: scenePhase) { _, phase in
                if phase == .active { PlanStore.shared.appBecameActive() }
            }
            .storeNotice(PlanStore.shared, inPlans: false)
            .plansSheet($showPlans)
    }
}
