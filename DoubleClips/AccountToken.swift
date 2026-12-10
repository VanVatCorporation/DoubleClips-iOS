import Foundation

extension URLRequest {
    /// Adds the signed-in account's token (the same JWT the Drive API takes) as `Authorization: Bearer`. The server trusts
    /// the token for WHO is asking and ignores a self-asserted username when it is present. No token = signed out: nothing added.
    mutating func addAccountToken() {
        if let token = DoubleClipsDrive.sessionToken(), !token.isEmpty {
            setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        }
    }
}
