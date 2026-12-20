import SwiftUI

/// Ads consent popup - equivalent of AdsConsentPopup.java + popup_asking_for_ads.xml
/// Shows when `ads_popup` setting is enabled. Lets user choose to watch rewarded,
/// interstitial, or decline ads.
struct AdsConsentPopup: View {
    /// Off until an ad SDK is in the app: buttons that show nothing are an App Review rejection (2.1). Turning it on brings the popup at
    /// start-up and its switch in Settings back.
    static let isAvailable = false

    @Environment(\.dismiss) var dismiss
    
    // Callbacks for ad actions (wired to real AdMob SDK later)
    var onRewardedAds: () -> Void = {}
    var onInterstitialAds: () -> Void = {}
    
    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 20) {
                Spacer(minLength: 24)
                
                // Title
                Text("Hey there, professional editor…")
                    .font(.system(size: 26, weight: .bold))
                    .foregroundColor(.primary)
                    .padding(.horizontal, 24)
                
                // Description
                Text("DoubleClips is free and shows ads. Pick the kind you prefer, or skip it this time. It's completely up to you.")
                    .font(.system(size: 16))
                    .foregroundColor(.secondary)
                    .multilineTextAlignment(.center)
                    .padding(.horizontal, 24)
                
                // Buttons
                VStack(spacing: 12) {
                    // Rewarded Ads button
                    Button(action: {
                        dismiss()
                        onRewardedAds()
                    }) {
                        Text("Watch a rewarded ad")
                            .font(.system(size: 15, weight: .medium))
                            .foregroundColor(.white)
                            .multilineTextAlignment(.center)
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 14)
                            .background(Color.mdPrimary)
                            .cornerRadius(12)
                    }
                    
                    // Interstitial Ads button
                    Button(action: {
                        dismiss()
                        onInterstitialAds()
                    }) {
                        Text("Show a full-screen ad")
                            .font(.system(size: 15, weight: .medium))
                            .foregroundColor(.white)
                            .multilineTextAlignment(.center)
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 14)
                            .background(Color.mdSecondary)
                            .cornerRadius(12)
                    }
                    
                    // Decline button
                    Button(action: {
                        dismiss()
                    }) {
                        Text("Not today, I have a video to finish")
                            .font(.system(size: 15, weight: .medium))
                            .foregroundColor(.white)
                            .multilineTextAlignment(.center)
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 14)
                            .background(Color.red.opacity(0.8))
                            .cornerRadius(12)
                    }
                }
                .padding(.horizontal, 24)
                
                // Tip text
                Text("Tip: you can turn this popup off in Settings. No hard feelings 😚")
                    .font(.system(size: 14))
                    .foregroundColor(.secondary)
                    .multilineTextAlignment(.center)
                    .padding(.horizontal, 24)
                
                Spacer(minLength: 32)
            }
        }
        .background(Color.mdBackground.edgesIgnoringSafeArea(.all))
        .presentationDetents([.medium, .large])
        .presentationDragIndicator(.visible)
    }
}

#Preview {
    AdsConsentPopup()
}
