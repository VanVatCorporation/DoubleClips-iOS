import SwiftUI

struct LoginView: View {
    @Environment(\.dismiss) var dismiss
    @ObservedObject var authRepo = AuthRepository.shared
    
    @State private var email: String = ""
    @State private var password: String = ""
    /// The App Store wants the rules for posted content agreed to before anyone signs in: never ticked beforehand.
    @State private var agreed: Bool = false
    @State private var isLoading: Bool = false
    @State private var errorMessage: String?
    
    var body: some View {
        ScrollView {
            VStack(spacing: 24) {
                Spacer(minLength: 40)
                
                // MARK: - Branding Card
                VStack(spacing: 16) {
                    // App Icon
                    Circle()
                        .fill(Color.mdPrimary)
                        .frame(width: 100, height: 100)
                        .overlay(
                            Image(systemName: "video.fill")
                                .font(.system(size: 50))
                                .foregroundColor(.white)
                        )
                    
                    // App Name
                    Text("DoubleClips")
                        .font(.system(size: 28, weight: .medium))
                        .foregroundColor(.mdOnPrimaryContainer)
                    
                    // Tagline
                    Text("Sign in to your account")
                        .font(.system(size: 16))
                        .foregroundColor(.mdOnPrimaryContainer.opacity(0.8))
                }
                .frame(maxWidth: 500)
                .padding(.vertical, 32)
                .padding(.horizontal, 24)
                .background(Color.mdPrimaryContainer)
                .cornerRadius(16)
                .shadow(color: Color.black.opacity(0.05), radius: 4, x: 0, y: 2)
                .padding(.horizontal, 16)
                
                // MARK: - Login Form Card
                VStack(alignment: .leading, spacing: 20) {
                    // Header with Register Button
                    HStack {
                        Text("Sign In")
                            .font(.system(size: 24, weight: .semibold))
                            .foregroundColor(.primary)
                        
                        Spacer()
                        
                        Link("Register", destination: AccountLinks.register)
                        .font(.system(size: 16, weight: .medium))
                        .foregroundColor(.mdPrimary)
                    }
                    
                    // Email Input
                    VStack(alignment: .leading, spacing: 8) {
                        HStack {
                            Image(systemName: "person.fill")
                                .foregroundColor(.secondary)
                                .frame(width: 20)
                            
                            TextField("Email or Username", text: $email)
                                .textContentType(.emailAddress)
                                .autocapitalization(.none)
                                .keyboardType(.emailAddress)
                        }
                        .padding(16)
                        .background(Color.mdSurfaceContainerHigh)
                        .cornerRadius(12)
                    }
                    
                    // Password Input
                    VStack(alignment: .leading, spacing: 8) {
                        HStack {
                            Image(systemName: "lock.fill")
                                .foregroundColor(.secondary)
                                .frame(width: 20)
                            
                            SecureField("Password", text: $password)
                                .textContentType(.password)
                        }
                        .padding(16)
                        .background(Color.mdSurfaceContainerHigh)
                        .cornerRadius(12)
                    }
                    
                    // Terms Checkbox
                    Button { agreed.toggle() } label: {
                        HStack(alignment: .top, spacing: 10) {
                            Image(systemName: agreed ? "checkmark.square.fill" : "square")
                                .font(.system(size: 22))
                                .foregroundColor(agreed ? .mdPrimary : .secondary)
                            Text("I agree to the Terms of Service and Privacy Policy. Objectionable content and abusive users are not tolerated: such content is removed and the account is closed.")
                                .font(.system(size: 14))
                                .foregroundColor(.primary)
                                .multilineTextAlignment(.leading)
                                .lineLimit(nil)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                    }
                    .buttonStyle(.plain)
                    .accessibilityAddTraits(agreed ? [.isToggle, .isSelected] : .isToggle)
                    HStack(spacing: 20) {
                        Link("Terms of Service", destination: OpenEditzTerms.pageURL(slug: "terms", lang: AppLanguage.currentCode))
                        Link("Privacy Policy", destination: OpenEditzTerms.pageURL(slug: "privacy", lang: AppLanguage.currentCode))
                    }
                    .font(.system(size: 14, weight: .medium))
                    
                    // Error Message
                    if let errorMessage = errorMessage {
                        Text(L(errorMessage))
                            .font(.system(size: 14))
                            .foregroundColor(.red)
                            .padding(.vertical, 8)
                    }
                    
                    // Login Button
                    Button(action: performLogin) {
                        HStack {
                            if isLoading {
                                ProgressView()
                                    .progressViewStyle(CircularProgressViewStyle(tint: .white))
                                    .scaleEffect(0.8)
                            } else {
                                Text("Sign In")
                                    .font(.system(size: 16, weight: .semibold))
                            }
                        }
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 16)
                        .background(Color.mdPrimary)
                        .foregroundColor(.white)
                        .cornerRadius(12)
                    }
                    .disabled(!canSignIn)
                    .opacity(canSignIn ? 1.0 : 0.6)
                }
                .frame(maxWidth: 500)
                .padding(24)
                .background(.ultraThinMaterial)
                .cornerRadius(16)
                .shadow(color: Color.black.opacity(0.1), radius: 8, x: 0, y: 4)
                .padding(.horizontal, 16)
                
                Spacer(minLength: 40)
            }
        }
        .background(Color.mdBackground.edgesIgnoringSafeArea(.all))
        .navigationTitle("Sign In")
        .navigationBarTitleDisplayMode(.inline)
        .onAppear {
            checkExistingSession()
        }
    }
    
    // MARK: - Helper Methods
    
    private var canSignIn: Bool { agreed && !isLoading && !email.isEmpty && !password.isEmpty }
    
    private func checkExistingSession() {
        authRepo.checkSession { result in
            switch result {
            case .success(let user):
                // Already logged in, dismiss
                dismiss()
            case .failure:
                // Not logged in, stay on login screen
                break
            }
        }
    }
    
    private func performLogin() {
        errorMessage = nil
        isLoading = true
        
        authRepo.login(email: email, password: password) { result in
            isLoading = false
            
            switch result {
            case .success(let user):
                // Success! Dismiss login screen
                dismiss()
            case .failure(let error):
                errorMessage = error.localizedDescription
            }
        }
    }
}

// Custom Checkbox Toggle Style
//struct CheckboxToggleStyle: ToggleStyle {
//    func makeBody(configuration: Configuration) -> some View {
//        HStack {
//            Image(systemName: configuration.isOn ? "checkmark.square.fill" : "square")
//                .foregroundColor(configuration.isOn ? .mdPrimary : .secondary)
//                .font(.system(size: 22))
//                .onTapGesture {
//                    configuration.isOn.toggle()
//                }
//            
//            configuration.label
//        }
//    }
//}

#Preview {
    NavigationStack {
        LoginView()
    }
}
