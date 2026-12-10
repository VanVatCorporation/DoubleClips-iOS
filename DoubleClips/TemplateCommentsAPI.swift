import Foundation

// Template comments (backend v2: fetch-comments, post-comment, toggle-comment-like, delete-comment).
// Same rules as the other template calls: the account is the signed-in username (self-asserted for now), no local cache.

struct TemplateCommentMedia: Hashable {
    let type: String          // "image", "video" or "audio"
    let url: URL?
}

struct TemplateCommentItem: Identifiable, Hashable {
    let id: String            // commentId
    let username: String
    let text: String
    let replyTo: String?
    let createdAt: Date?
    var likeCount: Int
    var isLiked: Bool
    let media: [TemplateCommentMedia]
}

struct TemplateCommentPage {
    var comments: [TemplateCommentItem]
    var hasMore: Bool
    /// false = the author turned comments off.
    var commentsEnabled: Bool
}

extension TemplateAPI {
    static let commentMaxChars = 5000
    private static let host = "https://app.vanvatcorp.com"

    /// One page of a template's comments, newest first (replies are in the same list: group them with `replyTo`).
    static func fetchComments(templateId: String, page: Int) async throws -> TemplateCommentPage {
        TemplateStateStore.shared.syncOwner()
        guard var components = URLComponents(string: base + "/fetch-comments/" + (templateId.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? templateId)) else {
            throw TemplateAPIError.badResponse
        }
        var query = [URLQueryItem(name: "page", value: String(page)), URLQueryItem(name: "limit", value: "30")]
        if let viewer = viewer { query.append(URLQueryItem(name: "viewer", value: viewer)) }
        components.queryItems = query
        guard let url = components.url else { throw TemplateAPIError.badResponse }

        var request = URLRequest(url: url)
        request.setValue(deviceId, forHTTPHeaderField: "X-Device-Id")
        let (data, response) = try await session.data(for: request)
        try check(response, data)
        guard let object = try JSONSerialization.jsonObject(with: data) as? [String: Any] else { throw TemplateAPIError.badResponse }

        var comments: [TemplateCommentItem] = []
        for raw in (object["comments"] as? [[String: Any]]) ?? [] {
            guard let id = raw["commentId"] as? String else { continue }
            var media: [TemplateCommentMedia] = []
            for m in (raw["media"] as? [[String: Any]]) ?? [] {
                let link = m["mediaUrl"] as? String
                let full = link.map { $0.hasPrefix("http") ? $0 : host + $0 }
                media.append(TemplateCommentMedia(type: (m["mediaType"] as? String) ?? "file", url: full.flatMap { URL(string: $0) }))
            }
            let created = (raw["created_at"] as? NSNumber)?.doubleValue
            comments.append(TemplateCommentItem(
                id: id,
                username: (raw["username"] as? String) ?? "",
                text: (raw["commentText"] as? String) ?? "",
                replyTo: raw["replyToCommentId"] as? String,
                createdAt: created.map { Date(timeIntervalSince1970: $0 / 1000) },
                likeCount: (raw["likeCount"] as? NSNumber)?.intValue ?? 0,
                isLiked: (raw["isLiked"] as? Bool) ?? false,
                media: media))
        }
        return TemplateCommentPage(comments: comments,
                                   hasMore: (object["hasMore"] as? Bool) ?? false,
                                   commentsEnabled: (object["commentsEnabled"] as? Bool) ?? true)
    }

    /// Posts a text comment (or a reply). The template's comment count is updated everywhere.
    static func postComment(templateId: String, text: String, replyTo: String?) async throws {
        guard let user = viewer else { throw TemplateAPIError.loginRequired }
        let boundary = "Boundary-" + UUID().uuidString
        var body = Data()
        func add(_ name: String, _ value: String) {
            body.append(Data("--\(boundary)\r\nContent-Disposition: form-data; name=\"\(name)\"\r\n\r\n\(value)\r\n".utf8))
        }
        add("templateId", templateId)
        add("username", user)
        add("commentText", text)
        if let replyTo = replyTo { add("replyToCommentId", replyTo) }
        body.append(Data("--\(boundary)--\r\n".utf8))

        var request = URLRequest(url: URL(string: base + "/post-comment")!)
        request.httpMethod = "POST"
        request.setValue("multipart/form-data; boundary=\(boundary)", forHTTPHeaderField: "Content-Type")
        request.setValue(deviceId, forHTTPHeaderField: "X-Device-Id")
        request.httpBody = body
        let (data, response) = try await session.data(for: request)
        try check(response, data)
        if let object = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any], let n = object["commentCount"] as? Int {
            TemplateStateStore.shared.setCommentCount(templateId, n)
        }
    }

    /// Sets (not flips) the viewer's like on a comment; answers the comment's new (isLiked, likeCount).
    static func setCommentLike(commentId: String, liked: Bool) async throws -> (isLiked: Bool, likeCount: Int) {
        guard let user = viewer else { throw TemplateAPIError.loginRequired }
        var request = URLRequest(url: URL(string: base + "/toggle-comment-like")!)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue(deviceId, forHTTPHeaderField: "X-Device-Id")
        request.httpBody = try JSONSerialization.data(withJSONObject: ["username": user, "commentId": commentId, "liked": liked] as [String: Any])
        let (data, response) = try await session.data(for: request)
        try check(response, data)
        guard let object = try JSONSerialization.jsonObject(with: data) as? [String: Any] else { throw TemplateAPIError.badResponse }
        return ((object["isLiked"] as? Bool) ?? liked, (object["likeCount"] as? Int) ?? 0)
    }

    /// Deletes the viewer's own comment; its replies go with it. Answers every deleted id.
    static func deleteComment(templateId: String, commentId: String) async throws -> [String] {
        guard let user = viewer else { throw TemplateAPIError.loginRequired }
        var request = URLRequest(url: URL(string: base + "/delete-comment")!)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue(deviceId, forHTTPHeaderField: "X-Device-Id")
        request.httpBody = try JSONSerialization.data(withJSONObject: ["username": user, "commentId": commentId])
        let (data, response) = try await session.data(for: request)
        try check(response, data)
        guard let object = try JSONSerialization.jsonObject(with: data) as? [String: Any] else { throw TemplateAPIError.badResponse }
        if let n = object["commentCount"] as? Int { TemplateStateStore.shared.setCommentCount(templateId, n) }
        return (object["deletedIds"] as? [String]) ?? [commentId]
    }
}
