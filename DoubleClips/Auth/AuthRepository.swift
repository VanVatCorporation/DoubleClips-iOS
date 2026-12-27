import Foundation
import Combine

class AuthRepository: ObservableObject {
    static let shared = AuthRepository()
    
    // Published property for reactive UI updates (equivalent to LiveData)
    @Published private(set) var currentUser: User?
    
    private let networkClient = NetworkClient.shared
    
    private init() {
        // Private initializer for singleton
    }
    
    // MARK: - Authentication Methods
    
    enum LoginOutcome {
        case signedIn(User)
        /// The account has two-factor on and waits for `verifyTwoFactor`. `method` is the account's preferred one ("totp", "email").
        case needsTwoFactor(method: String?)
    }
    
    func login(email: String, password: String, completion: @escaping (Result<LoginOutcome, Error>) -> Void) {
        let request = LoginRequest(email: email, password: password)
        
        networkClient.request(endpoint: "/api/v2/account/login", method: "POST", body: request) { [weak self] (result: Result<ApiResponse<User>, Error>) in
            if case .success(let response) = result, response.success, response.requires2FA == true {
                completion(.success(.needsTwoFactor(method: response.preferredMethod)))
                return
            }
            self?.finishSignIn(result) { completion($0.map { .signedIn($0) }) }
        }
    }
    
    /// Second step of `login`. Takes a code of the authenticator app, an emailed code or a recovery code.
    func verifyTwoFactor(code: String, completion: @escaping (Result<User, Error>) -> Void) {
        networkClient.request(endpoint: "/api/v2/2fa/verify", method: "POST", body: TwoFactorCodeRequest(code: code)) { [weak self] (result: Result<ApiResponse<User>, Error>) in
            self?.finishSignIn(result, completion: completion)
        }
    }
    
    /// Sends a code to the account's email. Success carries the server's message.
    func requestEmailOtp(completion: @escaping (Result<String?, Error>) -> Void) {
        networkClient.request(endpoint: "/api/v2/2fa/request-email-otp", method: "POST", body: nil as NetworkClient.EmptyBody?) { (result: Result<ApiResponse<User>, Error>) in
            switch result {
            case .success(let response) where response.success:
                completion(.success(response.message))
            default:
                completion(.failure(Self.signInError(result)))
            }
        }
    }
    
    /// False once the few minutes to enter the code are over: the password is needed again.
    var isTwoFactorPending: Bool { networkClient.hasCookie("2fa_pending") }
    
    /// The server set the session cookie. Its answer has no names, so they come from the profile; without it the sign-in still counts.
    private func finishSignIn(_ result: Result<ApiResponse<User>, Error>, completion: @escaping (Result<User, Error>) -> Void) {
        guard case .success(let response) = result, response.success, let basic = response.user else {
            completion(.failure(Self.signInError(result)))
            return
        }
        networkClient.get(endpoint: "/api/profile") { [weak self] (profile: Result<ApiResponse<User>, Error>) in
            let user = (try? profile.get())?.user ?? basic
            self?.cacheUser(user)
            self?.askTerms()
            completion(.success(user))
        }
    }
    
    /// What the server says went wrong, the network error, or a general text when the answer was not the account server's.
    private static func signInError<T>(_ result: Result<ApiResponse<T>, Error>) -> Error {
        var text = "Sign-in failed. Please try again."
        switch result {
        case .success(let response):
            text = response.message ?? response.error ?? text
        case .failure(let error):
            if !(error is DecodingError) { return error }
        }
        return NSError(domain: "Auth", code: -1, userInfo: [NSLocalizedDescriptionKey: text])
    }
    
    func loginWithGoogle(idToken: String, completion: @escaping (Result<User, Error>) -> Void) {
        let request = GoogleLoginRequest(idToken: idToken)
        
        networkClient.request(endpoint: "/api/login/google", method: "POST", body: request) { [weak self] (result: Result<ApiResponse<User>, Error>) in
            switch result {
            case .success(let response):
                if response.success, let user = response.user {
                    self?.cacheUser(user)
                    self?.askTerms()
                    completion(.success(user))
                } else {
                    let error = NSError(
                        domain: "Auth",
                        code: -1,
                        userInfo: [NSLocalizedDescriptionKey: response.error ?? L("Google login failed")]
                    )
                    completion(.failure(error))
                }
            case .failure(let error):
                completion(.failure(error))
            }
        }
    }
    
    func register(
        username: String,
        email: String,
        password: String,
        firstName: String,
        lastName: String,
        completion: @escaping (Result<User, Error>) -> Void
    ) {
        let request = RegisterRequest(
            username: username,
            email: email,
            password: password,
            firstName: firstName,
            lastName: lastName
        )
        
        networkClient.request(endpoint: "/api/register", method: "POST", body: request) { [weak self] (result: Result<ApiResponse<User>, Error>) in
            switch result {
            case .success(let response):
                if response.success, let user = response.user {
                    self?.cacheUser(user)
                    completion(.success(user))
                } else {
                    let error = NSError(
                        domain: "Auth",
                        code: -1,
                        userInfo: [NSLocalizedDescriptionKey: response.error ?? L("Registration failed")]
                    )
                    completion(.failure(error))
                }
            case .failure(let error):
                completion(.failure(error))
            }
        }
    }
    
    func checkSession(completion: @escaping (Result<User, Error>) -> Void) {
        networkClient.get(endpoint: "/api/profile") { [weak self] (result: Result<ApiResponse<User>, Error>) in
            switch result {
            case .success(let response):
                if let user = response.user {
                    self?.cacheUser(user)
                    self?.askTerms()
                    completion(.success(user))
                } else {
                    self?.clearUser()
                    let error = NSError(
                        domain: "Auth",
                        code: 401,
                        userInfo: [NSLocalizedDescriptionKey: L("Not logged in")]
                    )
                    completion(.failure(error))
                }
            case .failure(let error):
                self?.clearUser()
                completion(.failure(error))
            }
        }
    }
    
    func logout(completion: @escaping (Result<Void, Error>) -> Void) {
        struct EmptyBody: Codable {}
        
        networkClient.request(endpoint: "/api/logout", method: "POST", body: nil as EmptyBody?) { [weak self] (result: Result<ApiResponse<User>, Error>) in
            // Clear session regardless of network result (for UX)
            self?.clearUser()
            self?.clearLocalSession()
            
            switch result {
            case .success:
                completion(.success(()))
            case .failure:
                // Still treat as success from UI perspective
                completion(.success(()))
            }
        }
    }
    
    // MARK: - Helper Methods
    
    private func cacheUser(_ user: User) {
        self.currentUser = user
    }
    
    /// A user is signed in (login, Google login, or a restored session): if the account has not accepted the current OpenEditz
    /// Terms of Service, the popup shows (OpenEditzTerms.swift). Not for registration: that is handled on the web.
    private func askTerms() {
        Task { await OpenEditzTerms.shared.ensureAccepted() }
    }
    
    private func clearUser() {
        self.currentUser = nil
    }
    
    private func clearLocalSession() {
        networkClient.clearCookies()
    }
}
