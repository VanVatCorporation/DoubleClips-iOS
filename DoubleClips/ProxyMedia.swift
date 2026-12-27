import Foundation
import AVFoundation
import CoreMedia

// MARK: - Preview proxies (the same idea as Android's / Desktop's PreviewMedia, video part only)
//
// A proxy is a small copy of a video file the PREVIEW plays instead of the original (a 4K file decodes much slower than a 720p one). It lives in
// <project>/PreviewClips/<name>.mp4 (the same place and name Android and Desktop use), is made from the original in the Clips folder, and is
// never part of an export or a share: ProjectExporter leaves PreviewClips out, and the editor makes the missing ones again whenever a project
// is entered (with "Use proxy clips" on, after asking) or the switch is turned on.
//
//   - The video export ALWAYS reads the originals (CompositionBuilder.build(forPreview: false)); only the preview may use a proxy.
//   - The sound is never taken from a proxy: AVFoundation plays the original's audio directly, so iOS has no "preview WAV" to make.
//   - A file already small enough for the preview (see `needsProxy`) gets none: the original plays.
//   - A proxy that is missing or can't be read is simply not used: the clip plays its original.
//   - "Use proxy clips" is stored in project.settings as `proxyPreview` (shared with Android; absent = off, the default).

enum ProxyMedia {
    static let feature = "Proxy"

    /// A file is worth a proxy when the preview would decode more than 1280 x 720 (portrait: 720 x 1280) of it.
    static func needsProxy(source: URL) -> Bool {
        guard let track = AVURLAsset(url: source).tracks(withMediaType: .video).first else { return false }
        let size = track.naturalSize.applying(track.preferredTransform)
        let w = abs(size.width), h = abs(size.height)
        guard w > 0, h > 0 else { return false }
        return min(w, h) > 720.5 || max(w, h) > 1280.5
    }

    static func directory(_ projectPath: String) -> URL {
        URL(fileURLWithPath: projectPath).appendingPathComponent(Constants.DEFAULT_PREVIEW_CLIP_DIRECTORY)
    }

    /// "Intro/a.MOV" -> "Intro/a": PreviewClips mirrors the folders of Clips (the same rule as Android's PreviewMedia.baseName).
    static func baseName(_ clipName: String) -> String {
        var name = clipName.replacingOccurrences(of: "\\", with: "/")
        if let dot = name.lastIndex(of: "."), dot > name.startIndex, !name[dot...].contains("/") { name = String(name[..<dot]) }
        return name
    }

    static func url(projectPath: String, clipName: String) -> URL {
        directory(projectPath).appendingPathComponent(baseName(clipName) + ".mp4")
    }

    /// Where ffmpeg-less export writes before the finished file is renamed into place: a half-written proxy is never picked up.
    static func workURL(projectPath: String, clipName: String) -> URL {
        directory(projectPath).appendingPathComponent(baseName(clipName) + ".tmp.mp4")
    }

    static func isMade(_ url: URL) -> Bool {
        guard let size = (try? FileManager.default.attributesOfItem(atPath: url.path)[.size] as? NSNumber)?.int64Value else { return false }
        return size > 0
    }

    /// The proxy of a clip file as something the builder can read, or nil (not made, or not a readable video).
    static func asset(projectPath: String, clipName: String) -> AVURLAsset? {
        let url = url(projectPath: projectPath, clipName: clipName)
        guard isMade(url) else { return nil }
        let asset = AVURLAsset(url: url)
        return asset.tracks(withMediaType: .video).first != nil ? asset : nil
    }

    struct Item {
        let name: String        // the clip's file name (a path inside Clips)
        let source: URL
    }

    /// The video files (one entry per FILE, however many clips use it) that have no proxy yet and would profit from one. Opens the files:
    /// call it OFF the main thread.
    static func missing(projectPath: String, clips: [(name: String, source: URL)]) -> [Item] {
        var seen = Set<String>()
        var found: [Item] = []
        for clip in clips where seen.insert(clip.name).inserted {
            guard FileManager.default.fileExists(atPath: clip.source.path) else { continue }
            if isMade(url(projectPath: projectPath, clipName: clip.name)) { continue }
            if needsProxy(source: clip.source) { found.append(Item(name: clip.name, source: clip.source)) }
        }
        return found
    }
}

// MARK: - Making one proxy

enum ProxyProcessor {

    struct Failure: LocalizedError {
        let message: String
        init(_ message: String) { self.message = message }
        var errorDescription: String? { message }
    }

    /// Writes `output` (an MP4): the video of `source` only, at 1280 x 720 at most (the aspect ratio and the orientation are kept, a portrait
    /// video comes out 720 high), with the source's frame rate. Blocking: run it off the main thread.
    static func run(source: URL, output: URL, progress: @escaping (Double) -> Void, isCancelled: @escaping () -> Bool) throws {
        let asset = AVURLAsset(url: source)
        guard let video = asset.tracks(withMediaType: .video).first else { throw Failure(L("This file has no video.")) }
        let length = asset.duration
        guard length.seconds.isFinite, length.seconds > 0.05 else { throw Failure(L("This clip is too short.")) }

        // Only the picture goes into the proxy: a composition with the video track alone.
        let composition = AVMutableComposition()
        guard let track = composition.addMutableTrack(withMediaType: .video, preferredTrackID: kCMPersistentTrackID_Invalid) else {
            throw Failure(L("The proxy can't be made."))
        }
        try track.insertTimeRange(CMTimeRange(start: .zero, duration: length), of: video, at: .zero)
        track.preferredTransform = video.preferredTransform                 // portrait stays portrait

        guard let session = AVAssetExportSession(asset: composition, presetName: AVAssetExportPreset1280x720) else {
            throw Failure(L("The proxy can't be made."))
        }
        try? FileManager.default.removeItem(at: output)
        session.outputURL = output
        session.outputFileType = .mp4
        session.shouldOptimizeForNetworkUse = false

        let finished = DispatchSemaphore(value: 0)
        session.exportAsynchronously { finished.signal() }
        while finished.wait(timeout: .now() + 0.25) == .timedOut {
            progress(Double(session.progress))
            if isCancelled() { session.cancelExport() }
        }
        if isCancelled() { try? FileManager.default.removeItem(at: output); throw Failure(L("Cancelled")) }
        guard session.status == .completed else { throw session.error ?? Failure(L("The proxy can't be made.")) }

        // The proxy must be a video as long as the source: one that can't be used is reported, never kept (the clip plays its original).
        let made = AVURLAsset(url: output)
        let madeLength = made.duration.seconds
        guard made.tracks(withMediaType: .video).first != nil, madeLength.isFinite,
              abs(madeLength - length.seconds) <= max(0.5, length.seconds * 0.03) else {
            try? FileManager.default.removeItem(at: output)
            throw Failure(L("The proxy came out wrong."))
        }
        progress(1)
    }
}

// MARK: - The queue (shown like Reverse / Convert: "Applying N features", "Proxy… 12.3%" on the clip)

final class ProxyManager {
    static let shared = ProxyManager()
    static let feature = ProxyMedia.feature

    struct Context {
        let projectPath: String
        let timeline: EditingView.Timeline
        /// Whether "Use proxy clips" is on right now (read from project.settings every time).
        let isEnabled: () -> Bool
        /// Some proxies were made: the preview is rebuilt so it plays them.
        let onChanged: () -> Void
    }

    private struct Pending {
        let item: ProxyMedia.Item
        let job: ProcessingTracker.Job
    }

    private var context: Context?
    private var queue: [Pending] = []
    private var working = false
    private var madeSomething = false
    /// Files already looked at in this editor session: a file that arrives later (a new clip) is checked on its own.
    private var seen = Set<String>()

    /// The editor tells where the project is (every time it appears).
    func configure(projectPath: String, timeline: EditingView.Timeline, isEnabled: @escaping () -> Bool, onChanged: @escaping () -> Void) {
        context = Context(projectPath: projectPath, timeline: timeline, isEnabled: isEnabled, onChanged: onChanged)
        seen.removeAll()
    }

    private func videoFiles() -> [(name: String, source: URL)] {
        guard let context else { return [] }
        return context.timeline.tracks.flatMap { $0.clips }
            .filter { $0.type == .video }
            .map { ($0.clipName, $0.mediaURL(projectPath: context.projectPath)) }
    }

    // MARK: asking

    /// Which video files of the project have no proxy, for the "process X clips?" question. `completion` runs on the main thread.
    /// Every file counts as looked at from now on, so the silent check below does not start the work behind the question's back.
    func scan(completion: @escaping (_ files: Int, _ clips: Int) -> Void) {
        guard let context else { completion(0, 0); return }
        let files = videoFiles()
        for f in files { seen.insert(f.name) }
        DispatchQueue.global(qos: .utility).async {
            let missing = ProxyMedia.missing(projectPath: context.projectPath, clips: files)
            let names = Set(missing.map { $0.name })
            let clips = files.filter { names.contains($0.name) }.count
            DispatchQueue.main.async { completion(missing.count, clips) }
        }
    }

    /// The user said yes: make every missing proxy, one file at a time (all of them show as working at once).
    func processMissing() {
        guard let context else { return }
        let files = videoFiles()
        DispatchQueue.global(qos: .utility).async { [weak self] in
            let missing = ProxyMedia.missing(projectPath: context.projectPath, clips: files)
            DispatchQueue.main.async { self?.enqueue(missing) }
        }
    }

    /// New clips (imported, dragged in, pasted) while proxies are on: the user already agreed, so their proxies are made without asking.
    func syncNew() {
        guard let context, context.isEnabled() else { return }
        let fresh = videoFiles().filter { !seen.contains($0.name) }
        guard !fresh.isEmpty else { return }
        for f in fresh { seen.insert(f.name) }
        DispatchQueue.global(qos: .utility).async { [weak self] in
            let missing = ProxyMedia.missing(projectPath: context.projectPath, clips: fresh)
            DispatchQueue.main.async { self?.enqueue(missing) }
        }
    }

    /// "Use proxy clips" was switched off (or the question was declined): stop what is running and forget what was looked at.
    func stopAll() {
        let tracker = ProcessingTracker.shared
        for p in queue { tracker.cancel(p.job) }
        queue.removeAll()
        seen.removeAll()
    }

    // MARK: working

    private func enqueue(_ items: [ProxyMedia.Item]) {
        guard let context, context.isEnabled() else { return }
        let tracker = ProcessingTracker.shared
        for item in items where !queue.contains(where: { $0.item.name == item.name }) {
            queue.append(Pending(item: item, job: tracker.begin(source: item.name, feature: Self.feature)))
        }
        startNext()
    }

    private func startNext() {
        guard !working, let context else { return }
        // jobs cancelled while they waited are skipped
        while let first = queue.first, first.job.isCancelled { queue.removeFirst() }
        guard let current = queue.first else {
            if madeSomething { madeSomething = false; context.onChanged() }      // the preview plays the new proxies
            return
        }
        working = true
        let projectPath = context.projectPath
        let item = current.item, job = current.job
        let tracker = ProcessingTracker.shared
        let work = ProxyMedia.workURL(projectPath: projectPath, clipName: item.name)
        let final = ProxyMedia.url(projectPath: projectPath, clipName: item.name)

        DispatchQueue.global(qos: .utility).async { [weak self] in
            var failure: String?
            do {
                try FileManager.default.createDirectory(at: work.deletingLastPathComponent(), withIntermediateDirectories: true)
                try ProxyProcessor.run(source: item.source, output: work,
                                       progress: { p in DispatchQueue.main.async { tracker.update(job, progress: p) } },
                                       isCancelled: { job.isCancelled })
                if !job.isCancelled {
                    try? FileManager.default.removeItem(at: final)
                    try FileManager.default.moveItem(at: work, to: final)
                }
            } catch {
                try? FileManager.default.removeItem(at: work)
                if !job.isCancelled { failure = (error as? ProxyProcessor.Failure)?.message ?? error.localizedDescription }
            }
            DispatchQueue.main.async {
                guard let self else { return }
                self.working = false
                self.queue.removeAll { $0.job === job }
                if job.isCancelled {
                    try? FileManager.default.removeItem(at: final.deletingLastPathComponent().appendingPathComponent(work.lastPathComponent))
                } else if let failure {
                    tracker.fail(job, failure)           // that clip keeps playing its original
                } else {
                    tracker.finish(job)
                    self.madeSomething = true
                }
                self.startNext()
            }
        }
    }
}
