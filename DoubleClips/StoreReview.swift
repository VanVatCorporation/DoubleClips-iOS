import Foundation

/// The App Store's "rate this app" prompt, once, after the first export that worked. iOS decides whether it really shows (at most three
/// times a year for a user, and never in TestFlight), and doesn't say, so the app asks one time and doesn't try again.
enum StoreReview {
    private static let askedKey = "store_review_asked"
    
    /// True the first time only.
    static func takeFirstExport(_ defaults: UserDefaults = .standard) -> Bool {
        guard !defaults.bool(forKey: askedKey) else { return false }
        defaults.set(true, forKey: askedKey)
        return true
    }
}
