import SwiftUI
import AVFoundation
import UniformTypeIdentifiers
import Combine

// MARK: - Posting a template: what is posted, packaging it, uploading it
//
// Android's PostTemplateActivity / ExportActivity.uploadTemplateNecessityItems, for a timeline template:
//
//   fields   accountUsername, accountPassword (placeholder), templateTitle, templateDescription,
//            templateTimelineJson, templateTotalClips      (no ffmpegCommand: iOS has no FFmpeg, so it is NULL)
//   files    videoFiles    the template's resources: locked clips' media, audio, fonts (flat names)
//            previewFiles  preview.png, then preview.mp4
//
// The timeline goes up wrapped as {"format":1,"settings":{canvas},"timeline":{...}} (see the contract).

/// One file in the upload: where it is on disk and the name it is posted under.
struct PostFile {
    let url: URL
    let name: String
    var mimeType: String {
        UTType(filenameExtension: (name as NSString).pathExtension)?.preferredMIMEType ?? "application/octet-stream"
    }
}

/// Everything the 4-step post screen needs.
struct PostTemplateDraft: Identifiable {
    let id = UUID()
    var defaultTitle: String
    var previewVideo: URL
    var previewImage: URL?
    var contentFiles: [PostFile]
    var timelineJSON: String
    /// The same timeline with `templateGroup` ids on clips that share one source (see TemplateGrouping); equals
    /// `timelineJSON` when no clip repeats a source.
    var groupedTimelineJSON: String = ""
    /// How many groups there are, and how many slots a person fills first when the template is grouped
    /// (every group counts once, every clip that stands alone counts once).
    var groupCount: Int = 0
    var groupedSlotCount: Int = 0
    
    /// One replaceable clip as the Custom Group editor shows it.
    struct CustomGroupClip: Identifiable {
        let id: UUID
        /// 1-based, the number the clip has as a slot.
        let number: Int
        let start: Double
        let duration: Double
        let isImage: Bool
        /// The clip's media on this device and the second of it the template's clip starts at (for its thumbnail).
        let mediaURL: URL
        let mediaTime: Double
        /// The group the automatic grouping gave it ("g1"...), nil = it stands alone.
        let autoGroup: String?
    }
    
    /// A timeline JSON for a grouping the author made by hand, with the numbers the details screen shows.
    struct GroupResult {
        var json: String
        var groupCount: Int
        var slotCount: Int
    }
    
    /// The replaceable clips in slot order, for the Custom Group editor.
    var groupClips: [CustomGroupClip] = []
    /// Builds the timeline JSON for a grouping the author made (clip id -> group label, absent = alone); nil when it can't be encoded.
    var regroup: (([UUID: String]) -> GroupResult?)?
    var replaceableCount: Int
    var lockedCount: Int
    var duration: Double
    /// Things the author should know (a missing file that was skipped, a file that had to be renamed).
    var warnings: [String]
    /// The project the template comes from and its own timeline (not the posted one), for "Edit with my resources".
    var projectPath: String = ""
    var projectTimelineJSON = Data()
    
    var contentBytes: Int64 {
        contentFiles.reduce(0) { $0 + (ExportSheetView.fileSize($1.url) ?? 0) }
    }
}

enum TemplatePackager {
    
    struct PackageError: LocalizedError {
        let message: String
        var errorDescription: String? { message }
    }
    
    /// Wrapper around the timeline: the canvas the template was made for travels with it.
    private struct TemplateDocument: Encodable {
        struct Canvas: Encodable {
            let videoWidth: Int
            let videoHeight: Int
            let frameRate: Int
            let isStretchToFull: Bool
        }
        let format: Int
        let settings: Canvas
        let timeline: EditingView.Timeline
    }
    
    /// A name the server will keep as it is: it strips a leading "123-" (it thinks that's a timestamp) and
    /// busboy mangles non-ASCII names, so both are rewritten (and the timeline is pointed at the new name).
    static func safeName(_ name: String) -> String {
        var base = name.folding(options: .diacriticInsensitive, locale: nil)
        base = base.replacingOccurrences(of: "đ", with: "d").replacingOccurrences(of: "Đ", with: "D")
        let allowed = CharacterSet(charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789._- ()")
        base = String(base.unicodeScalars.map { allowed.contains($0) ? Character($0) : "_" })
        if base.range(of: #"^\d+-"#, options: .regularExpression) != nil { base = "f_" + base }
        return base.isEmpty ? "file" : base
    }
    
    /// Copies the exported video to the project's preview.mp4, makes sure preview.png exists, collects the
    /// files the template needs and the timeline JSON. Throws when there is nothing for a user to replace.
    @MainActor
    static func makeDraft(project: ProjectData, timeline: EditingView.Timeline,
                          settings: EditingView.VideoSettings, exportedVideo: URL) async throws -> PostTemplateDraft {
        let projectURL = URL(fileURLWithPath: project.projectPath)
        let fm = FileManager.default
        
        let info = TemplateTimelineInfo.make(from: timeline)
        guard !info.slots.isEmpty else {
            throw PackageError(message: L("Nothing in this project can be replaced. Turn off \"Lock media for template\" on at least one video or image clip."))
        }
        guard timeline.duration > 0 else { throw PackageError(message: L("The timeline is empty.")) }
        
        // 1. preview.mp4 (Android renames export.mp4 to preview.mp4)
        let previewVideo = projectURL.appendingPathComponent(Constants.DEFAULT_PREVIEW_CLIP_FILENAME)
        try? fm.removeItem(at: previewVideo)
        try fm.copyItem(at: exportedVideo, to: previewVideo)
        
        // 2. preview.png: the one the project list shows, else the video's first moments
        let previewImage = projectURL.appendingPathComponent("preview.png")
        if !fm.fileExists(atPath: previewImage.path) {
            let generator = AVAssetImageGenerator(asset: AVURLAsset(url: previewVideo))
            generator.appliesPreferredTrackTransform = true
            if let cg = try? await generator.image(at: CMTime(seconds: 0.1, preferredTimescale: 600)).image,
               let data = UIImage(cgImage: cg).pngData() {
                try? data.write(to: previewImage, options: .atomic)
            }
        }
        
        // 3. The resources: locked clips' media, audio, fonts. Replaceable clips' media stays on the device.
        var warnings: [String] = []
        var files: [PostFile] = []
        var usedNames = Set<String>()
        var renamedClips: [String: String] = [:]      // clipName -> posted name
        var renamedFonts: [String: String] = [:]      // "Fonts/X.ttf" -> "Fonts/Y.ttf"
        var seenSources = Set<String>()
        
        func add(source: URL, originalName: String) -> String? {
            guard seenSources.insert(source.path).inserted else {
                return files.first { $0.url.path == source.path }?.name
            }
            guard fm.fileExists(atPath: source.path) else {
                warnings.append(Lf("%@ is missing, so it was left out.", originalName))
                return nil
            }
            var name = safeName(originalName)
            var counter = 1
            while !usedNames.insert(name.lowercased()).inserted {
                name = "\((safeName(originalName) as NSString).deletingPathExtension) (\(counter)).\((originalName as NSString).pathExtension)"
                counter += 1
            }
            if name != originalName { warnings.append(Lf("%@ was renamed to %@ for the upload.", originalName, name)) }
            files.append(PostFile(url: source, name: name))
            return name
        }
        
        let clips = timeline.tracks.flatMap { $0.clips }
        var lockedCount = 0
        for clip in clips {
            switch TemplateClipRole.role(of: clip) {
            case .locked, .audio:
                if TemplateClipRole.role(of: clip) == .locked { lockedCount += 1 }
                let source = ProjectLibrary.mediaURL(projectURL.path, clip.clipName)
                if let posted = add(source: source, originalName: clip.clipName), posted != clip.clipName {
                    renamedClips[clip.clipName] = posted
                }
            case .text:
                if let fontFile = clip.textStyle?.fontFile, !fontFile.isEmpty {
                    let source = projectURL.appendingPathComponent(fontFile)
                    if let posted = add(source: source, originalName: (fontFile as NSString).lastPathComponent),
                       posted != (fontFile as NSString).lastPathComponent {
                        renamedFonts[fontFile] = Constants.PROJECT_FONTS_DIRECTORY + "/" + posted
                    }
                }
            default:
                break
            }
        }
        
        // 4. The timeline JSON, pointed at the posted names when any had to change (on a copy: the
        //    project's own timeline is left alone).
        var exported = timeline
        if !renamedClips.isEmpty || !renamedFonts.isEmpty {
            let copy = try JSONDecoder().decode(EditingView.Timeline.self, from: JSONEncoder().encode(timeline))
            for clip in copy.tracks.flatMap({ $0.clips }) {
                if let posted = renamedClips[clip.clipName], clip.type != .text { clip.clipName = posted }
                if let font = clip.textStyle?.fontFile, let posted = renamedFonts[font] { clip.textStyle?.fontFile = posted }
            }
            exported = copy
        }
        func encodeDocument(_ timeline: EditingView.Timeline) throws -> String {
            let document = TemplateDocument(
                format: Constants.TEMPLATE_DOCUMENT_FORMAT,
                settings: .init(videoWidth: settings.videoWidth, videoHeight: settings.videoHeight,
                                frameRate: settings.frameRate, isStretchToFull: settings.isStretchToFull),
                timeline: timeline)
            return String(decoding: try JSONEncoder().encode(document), as: UTF8.self)
        }
        let json = try encodeDocument(exported)
        
        // The grouped variant ("Group the same clip" on the details screen): on another copy, so the plain one stays plain. The copy
        // is kept: the Custom Group editor regroups it by hand.
        var groupedJSON = json
        let groupingCopy = try JSONDecoder().decode(EditingView.Timeline.self, from: JSONEncoder().encode(exported))
        let groupCount = TemplateGrouping.assign(to: groupingCopy)
        let ordered = TemplateGrouping.ordered(groupingCopy)
        let groupedClips = ordered.filter { $0.clip.templateGroup != nil }.count
        if groupCount > 0 { groupedJSON = try encodeDocument(groupingCopy) }
        let groupClips = ordered.enumerated().map { offset, item in
            PostTemplateDraft.CustomGroupClip(
                id: item.clip.id, number: offset + 1, start: Double(item.clip.startTime), duration: Double(item.clip.duration),
                isImage: item.clip.type == .image,
                mediaURL: ProjectLibrary.mediaURL(projectURL.path, item.clip.clipName),
                mediaTime: Double(item.clip.startClipTrim), autoGroup: item.clip.templateGroup)
        }
        let slotTotal = info.slots.count
        let regroup: ([UUID: String]) -> PostTemplateDraft.GroupResult? = { assignment in
            let made = TemplateGrouping.apply(assignment, to: groupingCopy)
            guard let customJSON = try? encodeDocument(groupingCopy) else { return nil }
            return PostTemplateDraft.GroupResult(json: customJSON, groupCount: made.groups, slotCount: slotTotal - made.clips + made.groups)
        }
        
        return PostTemplateDraft(
            defaultTitle: project.projectTitle,
            previewVideo: previewVideo,
            previewImage: fm.fileExists(atPath: previewImage.path) ? previewImage : nil,
            contentFiles: files,
            timelineJSON: json,
            groupedTimelineJSON: groupedJSON,
            groupCount: groupCount,
            groupedSlotCount: info.slots.count - groupedClips + groupCount,
            groupClips: groupClips,
            regroup: regroup,
            replaceableCount: info.slots.count,
            lockedCount: lockedCount,
            duration: Double(timeline.duration),
            warnings: warnings,
            projectPath: project.projectPath,
            projectTimelineJSON: try JSONEncoder().encode(timeline))
    }
}

// MARK: - Upload

/// multipart/form-data upload with progress. The body is written to a temporary file first (videos are big,
/// they are never held in memory) and sent from that file.
final class TemplateUploader: NSObject, ObservableObject, URLSessionDataDelegate {
    
    enum State: Equatable {
        case idle
        case uploading
        case failed(String)
        /// The template id the server gave (may be "" if the answer couldn't be read).
        case done(String)
    }
    
    @Published private(set) var state: State = .idle
    @Published private(set) var progress: Double = 0
    /// The author's project is being packed (before the upload itself).
    @Published private(set) var isPacking = false
    /// Which upload is running: a cancelled one that is still packing must not start sending.
    private var current: ProjectImporter.Cancellation?
    
    private var session: URLSession!
    private var task: URLSessionUploadTask?
    private var bodyURL: URL?
    private var received = Data()
    
    override init() {
        super.init()
        let configuration = URLSessionConfiguration.default
        configuration.timeoutIntervalForRequest = 120
        configuration.timeoutIntervalForResource = 60 * 60
        session = URLSession(configuration: configuration, delegate: self, delegateQueue: .main)
    }
    
    func reset() {
        cancel()
        state = .idle
        progress = 0
    }
    
    func cancel() {
        current?.cancel()
        current = nil
        isPacking = false
        task?.cancel()
        task = nil
        removeBody()
    }
    
    /// `projectZip` packs the author's project (blocking, with progress and a cancel check) when it goes up too; the file is deleted here.
    func upload(to url: URL, fields: [(String, String)], files: [(field: String, file: PostFile)],
                projectZip: ((_ progress: @escaping (Double) -> Void, _ isCancelled: @escaping () -> Bool) throws -> URL)? = nil) {
        cancel()
        let run = ProjectImporter.Cancellation()
        current = run
        isPacking = projectZip != nil
        state = .uploading
        progress = 0
        received = Data()
        
        let boundary = "DoubleClips-\(UUID().uuidString)"
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            do {
                var all = files
                var packed: URL?
                defer { if let packed { try? FileManager.default.removeItem(at: packed) } }
                if let projectZip {
                    var shown = -1
                    let zip = try projectZip({ fraction in
                        let percent = Int(fraction * 100)
                        guard percent != shown else { return }
                        shown = percent
                        DispatchQueue.main.async { if self?.current === run, self?.isPacking == true { self?.progress = fraction } }
                    }, { run.isCancelled })
                    packed = zip
                    all.append((TemplateProjectZip.partName, PostFile(url: zip, name: TemplateProjectZip.postedName)))
                }
                let body = try Self.writeBody(boundary: boundary, fields: fields, files: all)
                DispatchQueue.main.async {
                    if self?.current === run { self?.isPacking = false; self?.progress = 0 }
                    guard let self, self.current === run, self.state == .uploading else { try? FileManager.default.removeItem(at: body); return }
                    self.bodyURL = body
                    var request = URLRequest(url: url)
                    request.addAccountToken()
                    request.httpMethod = "POST"
                    request.setValue("multipart/form-data; boundary=\(boundary)", forHTTPHeaderField: "Content-Type")
                    let task = self.session.uploadTask(with: request, fromFile: body)
                    self.task = task
                    task.resume()
                }
            } catch {
                DispatchQueue.main.async {
                    guard self?.current === run else { return }     // cancelled: nothing to report
                    self?.isPacking = false
                    self?.state = .failed(error.localizedDescription)
                }
            }
        }
    }
    
    private func removeBody() {
        if let bodyURL { try? FileManager.default.removeItem(at: bodyURL) }
        bodyURL = nil
    }
    
    /// Streams the whole request body into a temporary file.
    private static func writeBody(boundary: String, fields: [(String, String)],
                                  files: [(field: String, file: PostFile)]) throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("post-template-\(UUID().uuidString).body")
        FileManager.default.createFile(atPath: url.path, contents: nil)
        let out = try FileHandle(forWritingTo: url)
        defer { try? out.close() }
        
        func write(_ text: String) { out.write(Data(text.utf8)) }
        for (name, value) in fields {
            write("--\(boundary)\r\nContent-Disposition: form-data; name=\"\(name)\"\r\n\r\n\(value)\r\n")
        }
        for (field, file) in files {
            let safe = file.name.replacingOccurrences(of: "\"", with: "%22")
            write("--\(boundary)\r\nContent-Disposition: form-data; name=\"\(field)\"; filename=\"\(safe)\"\r\n")
            write("Content-Type: \(file.mimeType)\r\n\r\n")
            let input = try FileHandle(forReadingFrom: file.url)
            defer { try? input.close() }
            while let chunk = try input.read(upToCount: Constants.TEMPLATE_UPLOAD_CHUNK_BYTES), !chunk.isEmpty {
                out.write(chunk)
            }
            write("\r\n")
        }
        write("--\(boundary)--\r\n")
        return url
    }
    
    // MARK: URLSession delegate
    
    func urlSession(_ session: URLSession, task: URLSessionTask, didSendBodyData bytesSent: Int64,
                    totalBytesSent: Int64, totalBytesExpectedToSend: Int64) {
        guard totalBytesExpectedToSend > 0 else { return }
        progress = min(1, Double(totalBytesSent) / Double(totalBytesExpectedToSend))
    }
    
    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        received.append(data)
    }
    
    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        defer { removeBody(); self.task = nil }
        if let error {
            if (error as? URLError)?.code == .cancelled { return }
            state = .failed(error.localizedDescription)
            return
        }
        let status = (task.response as? HTTPURLResponse)?.statusCode ?? 0
        guard (200...299).contains(status) else {
            state = .failed(Lf("Server returned non-OK status: %@", "\(status)"))
            return
        }
        progress = 1
        let id = ((try? JSONSerialization.jsonObject(with: received)) as? [String: Any])?["templateId"] as? String
        state = .done(id ?? "")
    }
}
