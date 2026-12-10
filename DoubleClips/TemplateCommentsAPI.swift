import Foundation
import UniformTypeIdentifiers

// Template comments (backend v2: fetch-comments, post-comment, toggle-comment-like, delete-comment).
// Same rules as the other template calls: the account is the signed-in username (self-asserted for now), no local cache.

enum TemplateCommentError: LocalizedError {
    case badType, tooLarge
    var errorDescription: String? {
        switch self {
        case .badType: return L("Only images, videos and audio can be attached")
        case .tooLarge: return L("That file is too large (images 5 MB, video 50 MB, audio 10 MB)")
        }
    }
}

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

/// A file picked for a comment: copied into a temporary folder so the upload can stream it from disk.
struct TemplateCommentAttachment: Identifiable, Hashable {
    let id = UUID()
    let fileURL: URL
    let name: String
    let mime: String
    let size: Int64
    /// "image", "video" or "audio"
    let kind: String
}

extension TemplateAPI {
    static let commentMaxChars = 5000
    static let commentMaxFiles = 5

    /// The server's kind for a MIME type it accepts (the same list as the web and Android), else nil.
    static func commentMediaKind(mime: String) -> String? {
        switch mime.lowercased() {
        case "image/jpeg", "image/png", "image/gif", "image/webp": return "image"
        case "video/mp4", "video/webm", "video/quicktime": return "video"
        case "audio/mpeg", "audio/mp3", "audio/wav", "audio/ogg": return "audio"
        default: return nil
        }
    }

    private static func commentMaxBytes(_ kind: String) -> Int64 {
        kind == "video" ? 50 << 20 : kind == "audio" ? 10 << 20 : 5 << 20
    }

    /// Copies a picked file into the temp folder and checks that the server would take it (type and size).
    /// Throws a message for the user when it would not. `suggestedName` keeps the extension the picker knew.
    static func makeCommentAttachment(from source: URL, suggestedName: String? = nil) throws -> TemplateCommentAttachment {
        let name = suggestedName ?? source.lastPathComponent
        let ext = (name as NSString).pathExtension
        var mime = UTType(filenameExtension: ext)?.preferredMIMEType ?? ""
        if mime == "audio/x-wav" { mime = "audio/wav" }
        if mime == "audio/mp4" || mime == "audio/x-m4a" { mime = "" }   // m4a is not on the server's list
        guard let kind = commentMediaKind(mime: mime) else { throw TemplateCommentError.badType }
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("comment-attachments", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let copy = folder.appendingPathComponent(UUID().uuidString + "." + ext)
        let scoped = source.startAccessingSecurityScopedResource()
        defer { if scoped { source.stopAccessingSecurityScopedResource() } }
        try FileManager.default.copyItem(at: source, to: copy)
        let size = (try? FileManager.default.attributesOfItem(atPath: copy.path)[.size] as? Int64) ?? 0
        if size > commentMaxBytes(kind) {
            try? FileManager.default.removeItem(at: copy)
            throw TemplateCommentError.tooLarge
        }
        return TemplateCommentAttachment(fileURL: copy, name: name, mime: mime, size: size, kind: kind)
    }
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

        request.addAccountToken()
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

    /// Posts a comment (or a reply) with up to 5 attachments. The template's comment count is updated everywhere.
    static func postComment(templateId: String, text: String, replyTo: String?, attachments: [TemplateCommentAttachment] = []) async throws {
        guard let user = viewer else { throw TemplateAPIError.loginRequired }
        let boundary = "Boundary-" + UUID().uuidString
        // The body goes to a temp file and is uploaded from disk (a video can be 50 MB).
        let bodyURL = FileManager.default.temporaryDirectory.appendingPathComponent("comment-" + UUID().uuidString + ".body")
        FileManager.default.createFile(atPath: bodyURL.path, contents: nil)
        defer { try? FileManager.default.removeItem(at: bodyURL) }
        do {
            let out = try FileHandle(forWritingTo: bodyURL)
            defer { try? out.close() }
            func field(_ name: String, _ value: String) throws {
                try out.write(contentsOf: Data("--\(boundary)\r\nContent-Disposition: form-data; name=\"\(name)\"\r\n\r\n\(value)\r\n".utf8))
            }
            try field("templateId", templateId)
            try field("username", user)
            try field("commentText", text)
            if let replyTo = replyTo { try field("replyToCommentId", replyTo) }
            for file in attachments {
                let safeName = file.name.replacingOccurrences(of: "\"", with: "_")
                try out.write(contentsOf: Data("--\(boundary)\r\nContent-Disposition: form-data; name=\"mediaFiles\"; filename=\"\(safeName)\"\r\nContent-Type: \(file.mime)\r\n\r\n".utf8))
                let input = try FileHandle(forReadingFrom: file.fileURL)
                defer { try? input.close() }
                while let chunk = try input.read(upToCount: 256 * 1024), !chunk.isEmpty { try out.write(contentsOf: chunk) }
                try out.write(contentsOf: Data("\r\n".utf8))
            }
            try out.write(contentsOf: Data("--\(boundary)--\r\n".utf8))
        }

        var request = URLRequest(url: URL(string: base + "/post-comment")!)
        request.addAccountToken()
        request.httpMethod = "POST"
        request.timeoutInterval = 120
        request.setValue("multipart/form-data; boundary=\(boundary)", forHTTPHeaderField: "Content-Type")
        request.setValue(deviceId, forHTTPHeaderField: "X-Device-Id")
        let (data, response) = try await session.upload(for: request, fromFile: bodyURL)
        try check(response, data)
        if let object = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any], let n = object["commentCount"] as? Int {
            TemplateStateStore.shared.setCommentCount(templateId, n)
        }
        for file in attachments { try? FileManager.default.removeItem(at: file.fileURL) }
    }

    /// Sets (not flips) the viewer's like on a comment; answers the comment's new (isLiked, likeCount).
    static func setCommentLike(commentId: String, liked: Bool) async throws -> (isLiked: Bool, likeCount: Int) {
        guard let user = viewer else { throw TemplateAPIError.loginRequired }
        var request = URLRequest(url: URL(string: base + "/toggle-comment-like")!)
        request.addAccountToken()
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
        request.addAccountToken()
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
