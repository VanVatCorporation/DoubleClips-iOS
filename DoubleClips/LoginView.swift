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
    /// The second step, for accounts with two-factor on: the code form takes the place of the password form.
    @State private var twoFactorStep: Bool = false
    @State private var code: String = ""
    @State private var infoMessage: String?
    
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
                    if twoFactorStep { twoFactorForm } else { passwordForm }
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
    
    // MARK: - Forms
    
    @ViewBuilder private var passwordForm: some View {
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
    
    @ViewBuilder private var twoFactorForm: some View {
        Text("Two-step verification")
            .font(.system(size: 24, weight: .semibold))
            .foregroundColor(.primary)
        Text("Enter the 6-digit code from your authenticator app, the code we emailed you, or a recovery code.")
            .font(.system(size: 14))
            .foregroundColor(.secondary)
            .fixedSize(horizontal: false, vertical: true)
        
        HStack {
            Image(systemName: "lock.shield.fill")
                .foregroundColor(.secondary)
                .frame(width: 20)
            
            // Not a number pad: a recovery code has letters
            TextField("Verification code", text: $code)
                .textContentType(.oneTimeCode)
                .keyboardType(.numbersAndPunctuation)
                .autocapitalization(.none)
                .disableAutocorrection(true)
                .onSubmit { if canVerify { performVerify() } }
        }
        .padding(16)
        .background(Color.mdSurfaceContainerHigh)
        .cornerRadius(12)
        
        if let infoMessage = infoMessage {
            Text(infoMessage)
                .font(.system(size: 14))
                .foregroundColor(.mdPrimary)
        }
        if let errorMessage = errorMessage {
            Text(L(errorMessage))
                .font(.system(size: 14))
                .foregroundColor(.red)
        }
        
        Button(action: performVerify) {
            HStack {
                if isLoading {
                    ProgressView()
                        .progressViewStyle(CircularProgressViewStyle(tint: .white))
                        .scaleEffect(0.8)
                } else {
                    Text("Verify")
                        .font(.system(size: 16, weight: .semibold))
                }
            }
            .frame(maxWidth: .infinity)
            .padding(.vertical, 16)
            .background(Color.mdPrimary)
            .foregroundColor(.white)
            .cornerRadius(12)
        }
        .disabled(!canVerify)
        .opacity(canVerify ? 1.0 : 0.6)
        
        Button("Email me a code", action: requestEmailCode)
            .frame(maxWidth: .infinity)
            .disabled(isLoading)
        Button("Back to sign in") { showPasswordStep(error: nil) }
            .frame(maxWidth: .infinity)
            .disabled(isLoading)
    }
    
    // MARK: - Helper Methods
    
    /// Authenticator apps show "123 456".
    private var cleanCode: String { code.filter { !$0.isWhitespace } }
    private var canVerify: Bool { !isLoading && !cleanCode.isEmpty }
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
            case .success(.signedIn):
                // Success! Dismiss login screen
                dismiss()
            case .success(.needsTwoFactor(let method)):
                code = ""
                infoMessage = nil
                twoFactorStep = true
                if method == "email" { requestEmailCode() }
            case .failure(let error):
                errorMessage = error.localizedDescription
            }
        }
    }
    
    private func performVerify() {
        errorMessage = nil
        infoMessage = nil
        isLoading = true
        
        authRepo.verifyTwoFactor(code: cleanCode) { result in
            isLoading = false
            
            switch result {
            case .success:
                dismiss()
            case .failure(let error):
                twoFactorFailed(error)
            }
        }
    }
    
    private func requestEmailCode() {
        errorMessage = nil
        infoMessage = nil
        isLoading = true
        
        authRepo.requestEmailOtp { result in
            isLoading = false
            
            switch result {
            case .success(let message):
                infoMessage = message
            case .failure(let error):
                twoFactorFailed(error)
            }
        }
    }
    
    private func twoFactorFailed(_ error: Error) {
        if authRepo.isTwoFactorPending {
            errorMessage = error.localizedDescription
        } else {
            showPasswordStep(error: "The time to enter the code is over. Please sign in again.")   // no code can work any more
        }
    }
    
    private func showPasswordStep(error: String?) {
        twoFactorStep = false
        errorMessage = error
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
