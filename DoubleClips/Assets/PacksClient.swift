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
    let assetIds: [String]?
    let state: String?

    static func == (a: CommunityPack, b: CommunityPack) -> Bool { a.id == b.id }
    func hash(into hasher: inout Hasher) { hasher.combine(id) }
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

    // MARK: Mine (signed in)

    func minePacks() async throws -> [CommunityPack] {
        struct R: Decodable { let items: [CommunityPack] }
        return try await send(R.self, "GET", "/packs/mine").items
    }

    private struct PackBody: Encodable {
        let title: String; let description: String; let tags: [String]; let assetIds: [String]; let commentsEnabled: Bool
    }
    private struct Done: Decodable {}

    /// Makes a pack of 1-30 assets (videos, images, audio, folders). 409 pack_limit at 50 packs.
    func createPack(title: String, description: String, tags: [String], assetIds: [String], commentsEnabled: Bool) async throws {
        _ = try await send(Done.self, "POST", "/packs",
                           body: PackBody(title: title, description: description, tags: tags, assetIds: assetIds, commentsEnabled: commentsEnabled))
    }

    func updatePack(id: String, title: String, description: String, tags: [String], assetIds: [String], commentsEnabled: Bool) async throws {
        _ = try await send(Done.self, "PATCH", "/packs/\(id)",
                           body: PackBody(title: title, description: description, tags: tags, assetIds: assetIds, commentsEnabled: commentsEnabled))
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
