import Foundation

struct LoginRequest: Codable {
    let email: String
    let password: String
}

/// The second step of signing in: a code from the authenticator app, an emailed code, or a recovery code.
struct TwoFactorCodeRequest: Codable {
    let code: String
}

struct RegisterRequest: Codable {
    let username: String
    let email: String
    let password: String
    let firstName: String
    let lastName: String
}

struct GoogleLoginRequest: Codable {
    let idToken: String
}
