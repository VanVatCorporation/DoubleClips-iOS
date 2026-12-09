//
//  DoubleClipsApp.swift
//  DoubleClips
//
//  Created by Nguyen Viet on 5/1/26.
//

import SwiftUI

@main
struct DoubleClipsApp: App {
    @AppStorage("theme_mode") private var themeMode: String = "system"
    /// "system" or a language code (AppLanguage.swift): the whole UI follows it at once.
    @AppStorage(AppLanguage.storageKey) private var appLanguage: String = AppLanguage.system
    @AppStorage("ads_popup") private var adsPopup: Bool = true
    @AppStorage("early_access_issues_notification") private var earlyAccessNotification: Bool = true
    
    @State private var showAdsPopup: Bool = false
    @State private var showEarlyAccessPopup: Bool = false

    init() {
        // Before anything else: a tap on a reminder that launched the app is delivered to this delegate.
        AppNotifications.shared.activate()
    }
    
    var colorScheme: ColorScheme? {
        switch themeMode {
        case "dark":
            return .dark
        case "light":
            return .light
        default:
            return nil // System default
        }
    }
    
    var body: some Scene {
        WindowGroup {
            ContentView()
                .preferredColorScheme(colorScheme)
                .environment(\.locale, AppLanguage.locale(for: appLanguage))
                // "Open in DoubleClips" from Files / Mail / AirDrop: see IncomingFiles.swift
                .onOpenURL { url in IncomingFileCenter.shared.receive(url) }
                .onAppear {
                    // Delay slightly so the UI is ready, matching Android's onCreate behavior
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) {
                        if earlyAccessNotification {
                            showEarlyAccessPopup = true
                        } else if adsPopup {
                            showAdsPopup = true
                        }
                    }
                }
                .sheet(isPresented: $showEarlyAccessPopup, onDismiss: {
                    // After early access popup is dismissed, show ads popup if enabled
                    if adsPopup {
                        DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) {
                            showAdsPopup = true
                        }
                    }
                }) {
                    EarlyAccessPopup()
                }
                .sheet(isPresented: $showAdsPopup) {
                    AdsConsentPopup()
                }
        }
    }
}

