import SwiftUI
import Combine

// The people behind the templates, assets and comments: their page (name, bio, links, numbers), who follows whom, and following
// (Android: CreatorApi, desktop: CreatorApi). Contract: docs/doubleclips-template-api-v2.md, "Creators".

/// A creator's page, as everybody sees it. What the person did not write is nil / empty.
struct Creator: Decodable, Identifiable, Hashable {
    var username: String
    var displayName: String?
    var bio: String?
    var links: [String]?
    var followerCount: Int?
    var followingCount: Int?
    var likeCount: Int?
    var isFollowing: Bool?
    var isMe: Bool?

    var id: String { username.lowercased() }
    /// The name they chose, else the username.
    var title: String {
        let name = displayName?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return name.isEmpty ? username : name
    }
}

/// Opens somebody's page (`navigationDestination(item:)`).
struct CreatorRoute: Identifiable, Hashable {
    let username: String
    var id: String { username.lowercased() }

    /// nil when there is no name to open.
    init?(_ username: String?) {
        guard let name = username?.trimmingCharacters(in: .whitespacesAndNewlines), !name.isEmpty else { return nil }
        self.username = name
    }
}

/// Who the signed-in account follows, in ONE place: the plus on a template, the button of a page and the rows of a list always agree.
/// An older server says nothing about following: nothing is known then, and no follow button is shown.
@MainActor
final class CreatorFollows: ObservableObject {
    static let shared = CreatorFollows()
    @Published private var follows: [String: Bool] = [:]
    private var owner = TemplateAPI.currentOwner
    private var tickets: [String: Int] = [:]

    private var isCurrent: Bool { owner == TemplateAPI.currentOwner }

    /// nil = not known (a pure read: safe in a view body).
    func isFollowing(_ username: String) -> Bool? { isCurrent ? follows[username.lowercased()] : nil }

    /// A follow button makes sense: the server knows about following and it is someone else.
    func canFollow(_ username: String) -> Bool { isFollowing(username) != nil && username.lowercased() != TemplateAPI.currentOwner }

    func learn(_ list: [(String, Bool?)]) {
        syncOwner()
        var next = follows
        for (name, following) in list { if let following, !name.isEmpty { next[name.lowercased()] = following } }
        if next != follows { follows = next }
    }

    private func syncOwner() {
        guard !isCurrent else { return }
        owner = TemplateAPI.currentOwner        // another account (or none): its follows are not the last one's
        follows = [:]
        tickets = [:]
    }

    /// Follow / unfollow: every button answers at once, the request carries the wanted state (a retry cannot undo itself), and a
    /// refusal puts the buttons back. Returns the creator's new number of followers.
    @discardableResult
    func set(_ username: String, _ want: Bool) async throws -> Int {
        guard TemplateAPI.viewer != nil else { throw TemplateAPIError.server(L("Log in to follow creators")) }
        syncOwner()
        let key = username.lowercased(), before = follows[key]
        let ticket = (tickets[key] ?? 0) + 1
        tickets[key] = ticket
        follows[key] = want
        do {
            struct Answer: Decodable { let followerCount: Int }
            return try await CreatorAPI.send(Answer.self, username, "/follow", body: ["following": want]).followerCount
        } catch {
            if tickets[key] == ticket { follows[key] = before ?? false }      // unless a newer tap decided
            throw error
        }
    }
}

@MainActor
enum CreatorAPI {
    static let maxName = 40, maxBio = 300, maxLinks = 5

    struct People: Decodable { let items: [Creator]; let nextCursor: String?; let hasMore: Bool }

    nonisolated private static func path(_ username: String, _ tail: String) -> String {
        var allowed = CharacterSet.urlPathAllowed
        allowed.remove(charactersIn: "/")
        return "https://app.vanvatcorp.com/doubleclips/api/templates/creators/" + (username.addingPercentEncoding(withAllowedCharacters: allowed) ?? "") + tail
    }

    /// The picture. The address works for any username; it answers 404 when the person has none.
    nonisolated static func avatarURL(_ username: String) -> URL? { URL(string: path(username, "/avatar")) }

    /// GET, or POST when there is a body.
    static func send<T: Decodable>(_ type: T.Type, _ username: String, _ tail: String = "", query: [String: String] = [:],
                                   body: [String: Any]? = nil) async throws -> T {
        guard var parts = URLComponents(string: path(username, tail)) else { throw TemplateAPIError.badResponse }
        if !query.isEmpty { parts.queryItems = query.map { URLQueryItem(name: $0.key, value: $0.value) } }
        guard let url = parts.url else { throw TemplateAPIError.badResponse }
        var request = URLRequest(url: url)
        request.addAccountToken()
        request.setValue(TemplateAPI.deviceId, forHTTPHeaderField: "X-Device-Id")
        if let body {
            request.httpMethod = "POST"
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.httpBody = try JSONSerialization.data(withJSONObject: body)
        }
        let (data, response) = try await TemplateAPI.session.data(for: request)
        try TemplateAPI.check(response, data)
        return try JSONDecoder().decode(type, from: data)
    }

    static func fetch(_ username: String) async throws -> Creator {
        struct Answer: Decodable { let creator: Creator }
        let c = try await send(Answer.self, username, query: viewerQuery).creator
        CreatorFollows.shared.learn([(c.username, c.isFollowing)])
        return c
    }

    /// The people who follow `username`, or whom they follow; newest first.
    static func people(_ username: String, followers: Bool, cursor: String?) async throws -> People {
        var query = viewerQuery
        query["limit"] = "30"
        if let cursor { query["cursor"] = cursor }
        let page = try await send(People.self, username, followers ? "/followers" : "/following", query: query)
        CreatorFollows.shared.learn(page.items.map { ($0.username, $0.isFollowing) })
        return page
    }

    /// Saves my page (all three parts are replaced).
    static func saveMine(name: String, bio: String, links: [String]) async throws {
        struct Answer: Decodable { }
        _ = try await send(Answer.self, "me", body: ["displayName": name, "bio": bio, "links": links])
    }

    private static var viewerQuery: [String: String] { TemplateAPI.viewer.map { ["viewer": $0] } ?? [:] }
}

/// The round picture of a person: the first letter on a colour of their own, then their picture when they have one.
struct CreatorAvatar: View {
    let username: String
    let size: CGFloat

    private static let colors: [UInt32] = [0x5B8DEF, 0x9B6BDF, 0xE0679B, 0xE3794F, 0xC79A2B, 0x4FA564, 0x2FA3A8, 0x6C7A89]

    /// The same person always gets the same colour (Swift's own hash changes at every start).
    private var color: Color {
        let sum = username.lowercased().unicodeScalars.reduce(UInt32(0)) { $0 &* 31 &+ $1.value }
        let c = Self.colors[Int(sum % UInt32(Self.colors.count))]
        return Color(red: Double(c >> 16 & 255) / 255, green: Double(c >> 8 & 255) / 255, blue: Double(c & 255) / 255)
    }

    var body: some View {
        color
            .overlay {
                Text(verbatim: username.first.map { String($0).uppercased() } ?? "?")
                    .font(.system(size: size * 0.45, weight: .bold)).foregroundColor(.white)
            }
            .overlay {
                AsyncImage(url: CreatorAPI.avatarURL(username)) { phase in
                    if let image = phase.image { image.resizable().scaledToFill() } else { Color.clear }
                }
            }
            .frame(width: size, height: size)
            .clipShape(Circle())
            .accessibilityHidden(true)
    }
}
