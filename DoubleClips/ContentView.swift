//
//  ContentView.swift
//  DoubleClips
//
//  Created by Nguyen Viet on 5/1/26.
//

import SwiftUI

enum Tab: Hashable, CaseIterable {
   case home, template, assets, storage, profile
}

struct ContentView: View {
    @State private var selection: Tab = .home
    @State private var isBlockingGestures: Bool = false // Prevents tabs swipe when in Editor
    @ObservedObject private var incoming = IncomingFileCenter.shared
    @ObservedObject private var notifications = AppNotifications.shared
    /// Shared between HomeView ("Back up" context-menu shortcut) and StorageView (full Storage tab).
    @StateObject private var storageModel = StorageModel()
    
    // Ordered list of tabs for swipe navigation
    private let tabOrder: [Tab] = [.home, .template, .assets, .storage, .profile]
    
    var body: some View {
        TabView(selection: $selection) {
            HomeView(isBlockingGestures: $isBlockingGestures)
                .environmentObject(storageModel)
                .tabItem {
                    Label("Home", systemImage: "house")
                }
                .tag(Tab.home)
            
            TemplateView()
                .tabItem {
                    Label("Template", systemImage: "tray")
                }
                .tag(Tab.template)
            
            // Community assets (videos, effects, fonts, ...) shared from Van Vat Drive; see Assets/
            AssetsView()
                .tabItem {
                    Label("Assets", systemImage: "square.grid.2x2")
                }
                .tag(Tab.assets)
            
            StorageView()
                .environmentObject(storageModel)
                .tabItem {
                    Label("Storage", systemImage: "server.rack")
                }
                .tag(Tab.storage)
            
            ProfileView()
                .tabItem {
                    Label("Profile", systemImage: "person")
                }
                .tag(Tab.profile)
        }
        // A download blocks the whole app (tab bar included) until it ends or is cancelled.
        .overlay { DownloadPopup(model: storageModel) }
        // The OpenEditz Terms of Service popup (sign-in / saved session / new terms): see Auth/OpenEditzTerms.swift.
        .openEditzTerms()
        // A saved session is restored here: the account is read again, and the terms popup follows if there is something to accept.
        .task {
            _ = AuthRepository.shared      // creates the network client, which loads the saved login cookies
            if DoubleClipsDrive.sessionToken() != nil { AuthRepository.shared.checkSession { _ in } }
        }
        .planSessions { await storageModel.refreshQuota() }
        // A project ZIP opened from Files is imported by HomeView: make sure it is on screen.
        .onChange(of: incoming.pendingZip) { _, newValue in
            if newValue != nil { selection = .home }
        }
        // A project to open (a tapped reminder, or a filled template opened for editing): HomeView opens it, so show HomeView.
        .onChange(of: notifications.pendingProjectPath) { _, newValue in
            if newValue != nil { selection = .home }
        }
        // Swipe left/right to change tabs, just like Android ViewPager.
        // We use a simultaneous DragGesture so vertical scrolling inside
        // child views (ScrollView, List, etc.) is NOT blocked.
        .gesture(
            (isBlockingGestures || storageModel.downloadProgress != nil) ? nil : DragGesture(minimumDistance: 30, coordinateSpace: .local)
                .onEnded { value in
                    // Only trigger on clearly horizontal swipes
                    // (horizontal translation must be > 2x the vertical)
                    let horizontal = value.translation.width
                    let vertical = value.translation.height
                    guard abs(horizontal) > abs(vertical) * 2 else { return }
                    
                    guard let currentIndex = tabOrder.firstIndex(of: selection) else { return }
                    
                    if horizontal < -30, currentIndex < tabOrder.count - 1 {
                        // Swipe left → next tab
                        withAnimation(.easeInOut(duration: 0.2)) {
                            selection = tabOrder[currentIndex + 1]
                        }
                    } else if horizontal > 30, currentIndex > 0 {
                        // Swipe right → previous tab
                        withAnimation(.easeInOut(duration: 0.2)) {
                            selection = tabOrder[currentIndex - 1]
                        }
                    }
                }
        )
    }
}

#Preview {
    ContentView()
}
