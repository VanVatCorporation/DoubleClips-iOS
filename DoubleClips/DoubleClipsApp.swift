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
    
    @State private var showAdsPopup: Bool = false

    init() {
        // Before anything else: a tap on a reminder that launched the app is delivered to this delegate.
        AppNotifications.shared.activate()
        FreezeWatch.shared.listen()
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
                // and "Open in OpenEditz" on the web: see TemplateLinks.swift
                .onOpenURL { url in if !TemplateLinks.shared.receive(url) { IncomingFileCenter.shared.receive(url) } }
                .onAppear {
                    guard AdsConsentPopup.isAvailable, adsPopup else { return }
                    // Delay slightly so the UI is ready
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { showAdsPopup = true }
                }
                .sheet(isPresented: $showAdsPopup) {
                    AdsConsentPopup()
                }
        }
    }
}

