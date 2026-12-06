import Foundation

/// The server-side services of the account (api.vanvatcorp.com/services/...): speech-to-text and translation. One client each, signed with
/// the account's JWT like the Drive API. Both repeat a refused call once after the user accepts new Terms of Service (`403 tos_required`,
/// see ServiceHTTP and Auth/OpenEditzTerms.swift).
enum OpenEditzServices {
    static let stt = SttClient()
    static let translate = TranslateClient()
}
