import SwiftUI

struct ProfileView: View {
    @ObservedObject var authRepo = AuthRepository.shared
    @State private var isLoading: Bool = false
    @State private var showLoginView: Bool = false
    @State private var showSettingsView: Bool = false
    /// Feedback: GitHub issues or an email.
    @State private var showFeedback: Bool = false
    @State private var showLegal: Bool = false
    @State private var showPlans: Bool = false
    @Environment(\.openURL) private var openURL
    /// Statistics: the phone's own numbers, plus (signed in) how the account's templates perform.
    @State private var showStatistics: Bool = false
    /// The account's Liked / Saved templates, shown full screen.
    @State private var templateCollection: TemplateFeedSource?
    /// The account's Liked / Saved assets, shown full screen.
    @State private var assetCollection: AssetsMode?
    @State private var myPage: CreatorRoute?
    
    var isLoggedIn: Bool {
        authRepo.currentUser != nil
    }
    
    var userDisplayName: String {
        authRepo.currentUser?.username ?? L("User")
    }
    var userAvatarUrl: URL {
        URL(string: "https://account.vanvatcorp.com/api/avatar/" + (authRepo.currentUser?.id ?? ""))!
    }
    
    var body: some View {
        ZStack {
            Color.mdBackground.edgesIgnoringSafeArea(.all)
            
            ScrollView {
                VStack(spacing: 24) {
                    // 1. Profile Header or Sign In Prompt
                    if isLoggedIn {
                        // Logged In: Avatar & Name
                        VStack(spacing: 16) {
                            // Avatar
                            
                            
                            AsyncImage(url: userAvatarUrl) { phase in
                                switch phase {
                                case .empty:
                                    // While loading
                                    ProgressView()
                                        .frame(width: 150, height: 150)

                                case .success(let image):
                                    // Successfully loaded remote image
                                    image
                                        .resizable()
                                        .aspectRatio(contentMode: .fill)
                                        .frame(width: 120, height: 120)
                                        .foregroundColor(.mdSecondaryContainer)
                                        .background(Color.mdSurfaceContainerHigh)
                                        .clipShape(Circle())
                                        .overlay(Circle().stroke(Color.mdOutline, lineWidth: 1))
                                        .shadow(color: Color.black.opacity(0.1), radius: 4, x: 0, y: 2)
                                    

                                case .failure(_):
                                    // Fallback to local asset when URL is invalid or fails
                                    Image(systemName: "person.crop.circle.fill") // Placeholder
                                        .resizable()
                                        .aspectRatio(contentMode: .fill)
                                        .frame(width: 120, height: 120)
                                        .foregroundColor(.mdSecondaryContainer)
                                        .background(Color.mdSurfaceContainerHigh)
                                        .clipShape(Circle())
                                        .overlay(Circle().stroke(Color.mdOutline, lineWidth: 1))
                                        .shadow(color: Color.black.opacity(0.1), radius: 4, x: 0, y: 2)

                                @unknown default:
                                    // Handle any future cases
                                    Image(systemName: "exclamationmark.triangle")
                                        .resizable()
                                        .scaledToFit()
                                        .frame(width: 150, height: 150)
                                        .foregroundColor(.red)
                                }
                            }
                            
//                            Image(systemName: "person.crop.circle.fill") // Placeholder
//                                .resizable()
//                                .aspectRatio(contentMode: .fill)
//                                .frame(width: 120, height: 120)
//                                .foregroundColor(.mdSecondaryContainer)
//                                .background(Color.mdSurfaceContainerHigh)
//                                .clipShape(Circle())
//                                .overlay(Circle().stroke(Color.mdOutline, lineWidth: 1))
//                                .shadow(color: Color.black.opacity(0.1), radius: 4, x: 0, y: 2)
                            
                            // Name
                            Text(userDisplayName)
                                .font(.system(size: 24, weight: .bold))
                                .foregroundColor(.primary)
                            // My own creator page: how others see me, and where I write my name, bio and links
                            Text("See my page").font(.system(size: 14)).foregroundColor(.mdPrimary)
                        }
                        .contentShape(Rectangle())
                        .onTapGesture { myPage = CreatorRoute(authRepo.currentUser?.username) }
                        .accessibilityAddTraits(.isButton)
                        .padding(.top, 40)
                    } else {
                        // Logged Out: Sign In Prompt
                        VStack(spacing: 16) {
                            Text("Sign in to sync your projects and access templates.")
                                .font(.system(size: 16))
                                .foregroundColor(.secondary)
                                .multilineTextAlignment(.center)
                                .padding(.horizontal, 32)
                            
                            Button(action: {
                                showLoginView = true
                            }) {
                                Text("Sign In")
                                    .font(.system(size: 16, weight: .bold))
                                    .foregroundColor(.white)
                                    .padding(.horizontal, 32)
                                    .padding(.vertical, 12)
                                    .background(Color.mdPrimary)
                                    .cornerRadius(24)
                            }
                        }
                        .padding(.top, 60)
                        .padding(.bottom, 20)
                    }
                    
                    // 2. Settings Group: General
                    VStack(alignment: .leading, spacing: 8) {
                        Text("GENERAL")
                            .font(.caption)
                            .foregroundColor(.secondary)
                            .padding(.leading, 16)
                        
                        // Liquid Glass Card
                        VStack(spacing: 0) {
                            Button(action: { showStatistics = true }) {
                                SettingsRow(icon: "chart.bar.fill", title: "Statistics", height: 50)
                            }
                            Divider().padding(.leading, 56)
                            Button(action: {
                                showSettingsView = true
                            }) {
                                SettingsRow(icon: "gearshape.fill", title: "Settings", height: 50)
                            }
                            Divider().padding(.leading, 56)
                            Button(action: { showFeedback = true }) {
                                SettingsRow(icon: "exclamationmark.bubble.fill", title: "Feedback", height: 50)
                            }
                        }
                        .background(.ultraThinMaterial)
                        .cornerRadius(16)
                    }
                    .padding(.horizontal, 16)
                    
                    // 3. Settings Group: Account
                    VStack(alignment: .leading, spacing: 8) {
                        Text("ACCOUNT")
                            .font(.caption)
                            .foregroundColor(.secondary)
                            .padding(.leading, 16)
                        
                        // Liquid Glass Card
                        VStack(spacing: 0) {
                            if isLoggedIn {
                                if PlanStore.isEnabled {
                                    Button(action: { showPlans = true }) { SettingsRow(icon: "checkmark.seal", title: "Plans", height: 50) }
                                    Divider().padding(.leading, 56)
                                }
                                Button(action: { templateCollection = .mine }) {
                                    SettingsRow(icon: "film.stack", title: "My Templates", height: 50)
                                }
                                Divider().padding(.leading, 56)
                                Button(action: { templateCollection = .liked }) {
                                    SettingsRow(icon: "heart.fill", title: "Liked Templates", height: 50)
                                }
                                Divider().padding(.leading, 56)
                                Button(action: { templateCollection = .bookmarked }) {
                                    SettingsRow(icon: "bookmark.fill", title: "Saved Templates", height: 50)
                                }
                                Divider().padding(.leading, 56)
                                Button(action: { assetCollection = .hearted }) {
                                    SettingsRow(icon: "heart.circle.fill", title: "Liked Assets", height: 50)
                                }
                                Divider().padding(.leading, 56)
                                Button(action: { assetCollection = .bookmarked }) {
                                    SettingsRow(icon: "bookmark.circle.fill", title: "Saved Assets", height: 50)
                                }
                                Divider().padding(.leading, 56)
                                Button(action: { showLegal = true }) { SettingsRow(icon: "doc.text", title: "Legal information", height: 50) }
                                
                                Divider().padding(.leading, 56)
                                // Deleting happens on the website, signed in: this opens that page itself
                                Button(action: { openURL(AccountLinks.delete) }) {
                                    SettingsRow(icon: "person.crop.circle.badge.minus", title: "Delete account", height: 50)
                                }
                                Divider().padding(.leading, 56)

                                // Log Out
                                Button(action: performLogout) {
                                    HStack(spacing: 16) {
                                        Image(systemName: "rectangle.portrait.and.arrow.right")
                                            .font(.system(size: 20))
                                            .foregroundColor(.red)
                                            .frame(width: 24)
                                        
                                        Text("Log Out")
                                            .font(.system(size: 16))
                                            .foregroundColor(.red)
                                        
                                        Spacer()
                                    }
                                    .padding(.horizontal, 16)
                                    .frame(height: 50)
                                }
                            } else {
                                // If logged out, maybe show "About" or similar, or just empty?
                                // Android structure shows these options but likely requires login to access.
                                // For visual parity with xml (it handles visibility dynamically), let's show items but protected.
                                // But keeping it simple: Android hides Log Out.
                                Button(action: { showLegal = true }) { SettingsRow(icon: "doc.text", title: "Legal information", height: 50) }
                            }
                        }
                        .background(.ultraThinMaterial)
                        .cornerRadius(16)
                    }
                    .padding(.horizontal, 16)
                    
                    Spacer(minLength: 50)
                }
            }
            .refreshable {
                checkSession()
            }
            .onAppear {
                checkSession()
            }
            .sheet(isPresented: $showLoginView) {
                NavigationStack {
                    LoginView()
                }
            }
            .sheet(isPresented: $showFeedback) {
                FeedbackView()
            }
            .sheet(isPresented: $showLegal) { LegalInfoView() }
            .plansSheet($showPlans)
            .sheet(isPresented: $showSettingsView) {
                NavigationStack {
                    SettingsView()
                }
            }
            .fullScreenCover(item: $templateCollection) { source in
                TemplateCollectionView(source: source)
            }
            .fullScreenCover(item: $assetCollection) { mode in
                AssetsView(onClose: { assetCollection = nil }, initialMode: mode)
            }
            .fullScreenCover(item: $myPage) { route in
                NavigationStack {
                    CreatorView(username: route.username)
                        .toolbar { ToolbarItem(placement: .topBarLeading) { Button("Done") { myPage = nil } } }
                }
            }
            .fullScreenCover(isPresented: $showStatistics) {
                StatisticsView()
            }
            
            if isLoading {
                ProgressView().scaleEffect(1.5)
            }
        }
    }
    
    // MARK: - Helper Methods
    
    private func checkSession() {
        isLoading = true
        authRepo.checkSession { result in
            isLoading = false
            // UI updates automatically via @ObservedObject
        }
    }
    
    private func performLogout() {
        isLoading = true
        authRepo.logout { result in
            isLoading = false
            // UI updates automatically via @ObservedObject
        }
    }
}

// Helper Row
struct SettingsRow: View {
    var icon: String
    var title: String
    var height: CGFloat
    
    var body: some View {
        HStack(spacing: 16) {
            Image(systemName: icon)
                .font(.system(size: 20))
                .foregroundColor(.primary)
                .frame(width: 24)
            
            Text(LocalizedStringKey(title))
                .font(.system(size: 16))
                .foregroundColor(.primary)
            
            Spacer()
            
            Image(systemName: "chevron.right")
                .font(.system(size: 14))
                .foregroundColor(.secondary)
        }
        .padding(.horizontal, 16)
        .frame(height: height)
        .contentShape(Rectangle()) // Make full row tappable
    }
}

#Preview {
    ProfileView()
}
