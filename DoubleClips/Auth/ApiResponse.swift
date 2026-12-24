import Foundation

struct ApiResponse<T: Codable>: Codable {
    let success: Bool
    let message: String?
    let error: String?
    let user: T?
    /// Only in the answer to the password step: the account still needs a code before it is signed in.
    var requires2FA: Bool? = nil
    var preferredMethod: String? = nil
}
