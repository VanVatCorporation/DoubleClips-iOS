import Foundation

/// A pack: a curated list of community assets by one person. List cards carry the counts and up to 4 cover pictures; the detail also
/// carries `items` (the assets shown right now). My own packs carry `assetIds` and a `state` (public | review).
struct CommunityPack: Decodable, Identifiable, Hashable {
    let id: String
    let title: String
    let description: String?
    let tags: [String]?
    let ownerName: String?
    let itemCount: Int?
    let covers: [URL]?
    let downloads: Int64?
    let heartCount: Int?
    let bookmarkCount: Int?
    let commentCount: Int?
    let commentsEnabled: Bool?
    let createdAt: Date?
    let items: [CommunityAsset]?
    var assetIds: [String]?
    let state: String?
    /// "public" (listed), "unlisted" (only by its link) or "private" (only its owner). Nil from an older server = public.
    var visibility: String?
    /// The web page that opens it; nil for a private one.
    var shareUrl: URL?
    /// I made it (known only when it was opened signed in).
    var mine: Bool?

    var visibilityValue: PackVisibility { PackVisibility(rawValue: visibility ?? "") ?? .everyone }

    /// The id in a collection's link, or nil when the text is not such a link.
    static func id(fromLink text: String) -> String? {
        var s = text.trimmingCharacters(in: .whitespacesAndNewlines)
        for prefix in ["https://", "http://"] where s.lowercased().hasPrefix(prefix) { s = String(s.dropFirst(prefix.count)) }
        let host = "openeditz.vanvatcorp.com/collections/"
        guard s.lowercased().hasPrefix(host) else { return nil }
        let rest = s.dropFirst(host.count).prefix { $0 != "/" && $0 != "?" && $0 != "#" }
        return UUID(uuidString: String(rest))?.uuidString.lowercased()
    }

    static func == (a: CommunityPack, b: CommunityPack) -> Bool { a.id == b.id }
    func hash(into hasher: inout Hasher) { hasher.combine(id) }
}

/// Who can see a collection.
enum PackVisibility: String, CaseIterable, Identifiable {
    case onlyMe = "private", link = "unlisted", everyone = "public"
    var id: String { rawValue }
    var title: String {
        switch self {
        case .onlyMe: return "Private"
        case .link: return "Unlisted"
        case .everyone: return "Public"
        }
    }
    var detail: String {
        switch self {
        case .onlyMe: return "Private · only you"
        case .link: return "Unlisted · anyone with the link"
        case .everyone: return "Public · everyone can find it"
        }
    }
    var icon: String {
        switch self {
        case .onlyMe: return "lock"
        case .link: return "link"
        case .everyone: return "globe"
        }
    }
}

extension AssetsClient {
    struct PackPage { let items: [CommunityPack]; let next: String? }

    // MARK: Browse (public)

    /// The public packs, newest or most added. `cursor` is `next` of the page before.
    func packs(query: String, sort: String, cursor: String?) async throws -> PackPage {
        struct R: Decodable { let items: [CommunityPack]; let nextCursor: String? }
        let q = query.trimmingCharacters(in: .whitespacesAndNewlines)
        let r = try await send(R.self, "GET", "/public/packs",
                               query: ["q": q.isEmpty ? nil : q, "sort": sort, "cursor": cursor, "limit": "24"], auth: false)
        return PackPage(items: r.items, next: r.nextCursor)
    }

    /// One pack with its assets (404 not_found when it is gone or hidden).
    func pack(id: String) async throws -> CommunityPack {
        struct R: Decodable { let pack: CommunityPack }
        return try await send(R.self, "GET", "/public/packs/\(id)", auth: false).pack
    }

    /// One pack as I may see it: signed in, my own private and empty ones open too, with every asset id and `mine`.
    /// Signed out (or an expired login) it is the public page of the pack.
    func openPack(id: String) async throws -> CommunityPack {
        guard DoubleClipsDrive.sessionToken() != nil else { return try await pack(id: id) }
        struct R: Decodable { let pack: CommunityPack; let mine: Bool?; let assetIds: [String]? }
        do {
            let r = try await send(R.self, "GET", "/packs/\(id)")
            var p = r.pack
            p.mine = r.mine
            if let ids = r.assetIds { p.assetIds = ids }
            return p
        } catch let e as DriveError where e.status == 401 || e.status == 405 {
            return try await pack(id: id)
        }
    }

    // MARK: Mine (signed in)

    /// "Save to collection": puts one asset in / takes it out of one of my packs at once. Returns how many it holds now.
    func setInPack(id: String, asset: String, _ isIn: Bool) async throws -> Int {
        struct B: Encodable { let assetId: String }
        struct R: Decodable { let count: Int }
        if isIn { return try await send(R.self, "POST", "/packs/\(id)/items", body: B(assetId: asset)).count }
        return try await send(R.self, "DELETE", "/packs/\(id)/items/\(asset)").count
    }

    /// Changes only who can see the pack.
    func setPackVisibility(id: String, _ visibility: PackVisibility) async throws {
        struct B: Encodable { let visibility: String }
        _ = try await send(Done.self, "PATCH", "/packs/\(id)", body: B(visibility: visibility.rawValue))
    }

    func minePacks() async throws -> [CommunityPack] {
        struct R: Decodable { let items: [CommunityPack] }
        return try await send(R.self, "GET", "/packs/mine").items
    }

    private struct PackBody: Encodable {
        let title: String; let description: String; let tags: [String]; let assetIds: [String]; let commentsEnabled: Bool; let visibility: String
    }
    private struct Done: Decodable {}

    /// Makes a pack of up to 30 assets (videos, images, audio, folders). 409 pack_limit at 50 packs.
    func createPack(title: String, description: String, tags: [String], assetIds: [String], commentsEnabled: Bool, visibility: PackVisibility) async throws {
        _ = try await send(Done.self, "POST", "/packs",
                           body: PackBody(title: title, description: description, tags: tags, assetIds: assetIds, commentsEnabled: commentsEnabled,
                                          visibility: visibility.rawValue))
    }

    func updatePack(id: String, title: String, description: String, tags: [String], assetIds: [String], commentsEnabled: Bool, visibility: PackVisibility) async throws {
        _ = try await send(Done.self, "PATCH", "/packs/\(id)",
                           body: PackBody(title: title, description: description, tags: tags, assetIds: assetIds, commentsEnabled: commentsEnabled,
                                          visibility: visibility.rawValue))
    }

    func deletePack(id: String) async throws { _ = try await send(Done.self, "DELETE", "/packs/\(id)") }

    // MARK: Hearts, bookmarks, lists, report, "added" counter

    func heartPack(id: String, on: Bool?) async throws -> ToggleResult {
        struct R: Decodable { let active: Bool; let heartCount: Int? }
        struct B: Encodable { let on: Bool? }
        let r = try await send(R.self, "POST", "/packs/\(id)/heart", body: B(on: on))
        return ToggleResult(active: r.active, count: r.heartCount ?? 0)
    }

    func bookmarkPack(id: String, on: Bool?) async throws -> ToggleResult {
        struct R: Decodable { let active: Bool; let bookmarkCount: Int? }
        struct B: Encodable { let on: Bool? }
        let r = try await send(R.self, "POST", "/packs/\(id)/bookmark", body: B(on: on))
        return ToggleResult(active: r.active, count: r.bookmarkCount ?? 0)
    }

    func heartedPacks(cursor: String?) async throws -> PackPage { try await packCollection("/packs/hearted", cursor) }
    func bookmarkedPacks(cursor: String?) async throws -> PackPage { try await packCollection("/packs/bookmarked", cursor) }

    private func packCollection(_ path: String, _ cursor: String?) async throws -> PackPage {
        struct R: Decodable { let items: [CommunityPack]; let nextOffset: Int? }
        let r = try await send(R.self, "GET", path, query: ["offset": cursor, "limit": "24"])
        return PackPage(items: r.items, next: r.nextOffset.map(String.init))
    }

    func reportPack(id: String, reason: String, note: String) async throws {
        struct B: Encodable { let reason: String; let note: String? }
        _ = try await send(Done.self, "POST", "/packs/\(id)/report", body: B(reason: reason, note: note.isEmpty ? nil : note))
    }

    /// Counts one "added to a project" (not for your own pack). Best effort.
    func packAdded(id: String) async {
        struct B: Encodable {}
        _ = try? await send(Done.self, "POST", "/packs/\(id)/download", body: B())
    }
}
