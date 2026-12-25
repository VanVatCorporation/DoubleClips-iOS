import Foundation
import AVFoundation
import UIKit
import Combine

// MARK: - Timeline export
//
// Android renders with OpenGLEdit / FFmpegEdit, the desktop with an LWJGL compositor or ffmpeg.
// On iOS OpenGL ES is deprecated and FFmpeg only does the last step of some formats, so the one rendering engine here is the
// Core Image `ClipCompositor` that already draws the preview. Export is just that same compositor
// pulled through AVAssetReader and pushed into AVAssetWriter (H.264 + AAC in an .mp4):
//
//   CompositionBuilder (shared with the preview)
//        -> AVAssetReaderVideoCompositionOutput  (frames drawn by ClipCompositor)
//        -> AVAssetWriterInput (H.264)  ┐
//        -> AVAssetReaderAudioMixOutput -> AVAssetWriterInput (AAC) ┴-> .mp4
//
// The other formats (ExportFormat.swift) are variants of this: .mov, .m4a and .wav are written the same way (audio only: no picture is
// drawn), and .mkv, .avi, GIF and MP3 are made by FFmpeg from the finished .mp4 / .wav, as a second task.
//
// Because the preview and the exporter share the builder and the compositor, a frame you see in
// the editor is the frame you get in the file.

// MARK: Plan / stats

/// What will be rendered, derived from project.settings (Export Settings).
struct ExportPlan {
    let width: Int
    let height: Int
    let frameRate: Int
    let videoBitrate: Int          // bits per second
    let durationSeconds: Double
    /// True when the requested size was odd and had to be rounded down (H.264 needs even sizes).
    let sizeWasRounded: Bool
    
    var bitrateMbps: Double { Double(videoBitrate) / 1_000_000 }
    var totalFrames: Int { max(1, Int((durationSeconds * Double(frameRate)).rounded(.up))) }
    
    /// Rough size of the finished file (video + audio), for the estimate and the free-space check.
    var estimatedBytes: Int64 {
        Int64(Double(videoBitrate + Constants.EXPORT_AUDIO_BITRATE) / 8.0 * max(durationSeconds, 0))
    }
    
    /// Android's "Bitrate (HW)" field is the hardware encoder's target in Mbps, so it is used as is.
    static func make(settings: EditingView.VideoSettings, duration: Double) -> ExportPlan {
        let w = max(2, settings.videoWidth & ~1)
        let h = max(2, settings.videoHeight & ~1)
        let fps = max(1, settings.frameRate)
        let mbps = min(max(settings.bitrate, Constants.EXPORT_MIN_BITRATE_MBPS), Constants.EXPORT_MAX_BITRATE_MBPS)
        return ExportPlan(width: w, height: h, frameRate: fps, videoBitrate: mbps * 1_000_000,
                          durationSeconds: duration,
                          sizeWasRounded: w != settings.videoWidth || h != settings.videoHeight)
    }
}

/// Live numbers for the status line: "(frame/total frames - fps frames per second) (percent%)".
struct ExportStats: Equatable {
    var frame = 0
    var totalFrames = 0
    var fps = 0.0
    var percent = 0.0
}

struct ExportError: LocalizedError {
    let message: String
    init(_ message: String) { self.message = message }
    var errorDescription: String? { message }
}

// MARK: Thread-safe cancel flag

private final class ExportControl {
    private let lock = NSLock()
    private var _cancelled = false
    private var _reason: String?
    
    var isCancelled: Bool { lock.lock(); defer { lock.unlock() }; return _cancelled }
    var reason: String? { lock.lock(); defer { lock.unlock() }; return _reason }
    
    func cancel(reason: String? = nil) {
        lock.lock()
        _cancelled = true
        if _reason == nil { _reason = reason }
        lock.unlock()
    }
}

/// Frame counter for the status line; only touched on the video pump queue.
private final class FrameMeter {
    var frames = 0
    var lastFrames = 0
    var lastTime = Date()
}

/// Guards against a pump closure finishing its input twice.
private final class PumpState {
    var done = false
}

// MARK: Exporter

final class TimelineExporter: ObservableObject {
    
    enum State: Equatable {
        case idle
        case exporting
        case finished(URL)
        case failed(String)
        case cancelled
    }
    
    /// What the status line names: the render, then what FFmpeg makes of it.
    @Published private(set) var taskName = "Compositing Video (Core Image)"
    @Published private(set) var tasksDone = 0
    @Published private(set) var tasksTotal = 1
    /// The running task counts frames (the others only know a percentage).
    @Published private(set) var countsFrames = true
    
    @Published private(set) var state: State = .idle
    @Published private(set) var stats = ExportStats()
    /// Android's log section: "Enable log" / "Truncate log" are read at the moment a line is appended.
    @Published private(set) var logText = ""
    @Published var logEnabled = true
    @Published var truncateLog = true
    
    var progress: Double { min(max(stats.percent / 100, 0), 1) }
    
    private let workQueue = DispatchQueue(label: "com.vanvatcorporation.doubleclips.export", qos: .userInitiated)
    private var control = ExportControl()
    private var reader: AVAssetReader?
    private var writer: AVAssetWriter?
    private var backgroundObserver: NSObjectProtocol?
    private var startedAt = Date()
    
    deinit {
        if let observer = backgroundObserver { NotificationCenter.default.removeObserver(observer) }
    }
    
    // MARK: API (main thread)
    
    func start(built: EditingView.BuiltComposition, plan: ExportPlan, fileName: String,
               format: ExportFormat = .mp4, gifSize: ExportFormat.GifSize = .medium) {
        guard state != .exporting else { return }
        
        let videoComposition = built.videoComposition
        if format.isAudioOnly {
            guard built.composition.tracks(withMediaType: .audio).contains(where: { $0.segments.contains { !$0.isEmpty } }) else {
                failEarly(L("This project has no sound to export."))
                return
            }
        } else if videoComposition == nil || built.composition.duration.seconds <= 0 {
            failEarly(L("Nothing to export yet. Add a video, image or text clip to the timeline first."))
            return
        }
        
        let url: URL
        do {
            url = try Self.prepareOutputURL(fileName: fileName)
        } catch {
            failEarly(error.localizedDescription)
            return
        }
        
        // Free space: the estimate plus a safety margin, so a full disk fails here, not at 90 %.
        // A format FFmpeg makes needs the rendered file and the finished one at the same time.
        let needed = format.estimatedBytes(plan: plan, gifSize: gifSize)
            + (format.needsFFmpeg ? format.rendered.estimatedBytes(plan: plan, gifSize: gifSize) : 0)
        if let available = Self.availableBytes(), available < Int64(Double(needed) * 1.3) + 50_000_000 {
            failEarly(Lf("Not enough free storage. This export needs about %@ of free space.", Self.formatBytes(needed)))
            return
        }
        
        // `built` is private to this export (the builder makes a fresh video composition per call),
        // so it is safe to adjust it here: H.264 needs even dimensions.
        videoComposition?.renderSize = CGSize(width: plan.width, height: plan.height)
        
        control = ExportControl()
        stats = ExportStats(totalFrames: plan.totalFrames)
        logText = ""
        startedAt = Date()
        taskName = format.isAudioOnly ? "Mixing Audio" : "Compositing Video (Core Image)"
        countsFrames = !format.isAudioOnly
        tasksDone = 0
        tasksTotal = format.needsFFmpeg ? 2 : 1
        state = .exporting
        if format.isAudioOnly {
            appendLog(String(format: "Export started: sound only (%@), %.2fs", format.ext.uppercased(), plan.durationSeconds))
        } else {
            appendLog(String(format: "Export started: %d×%d @ %d fps, %.1f Mbps H.264 (hardware), %.2fs, %d frames, %d layer(s), %@",
                             plan.width, plan.height, plan.frameRate, plan.bitrateMbps,
                             plan.durationSeconds, plan.totalFrames, built.layerCount, format.ext.uppercased()))
        }
        if plan.sizeWasRounded, !format.isAudioOnly {
            appendLog("Output size rounded down to even dimensions: \(plan.width)×\(plan.height)")
        }
        
        // Keep the screen on, and stop cleanly if the app is backgrounded: iOS doesn't let apps
        // submit GPU work (Core Image / Metal) from the background, so the render would fail anyway.
        UIApplication.shared.isIdleTimerDisabled = true
        let activeControl = control
        backgroundObserver = NotificationCenter.default.addObserver(
            forName: UIApplication.didEnterBackgroundNotification, object: nil, queue: .main
        ) { [weak self] _ in
            activeControl.cancel(reason: L("Export stopped because DoubleClips went to the background. Keep the app open while exporting and try again."))
            self?.reader?.cancelReading()
        }
        
        let composition = built.composition
        let audioMix = built.audioMix
        workQueue.async { [weak self] in
            self?.run(composition: composition, videoComposition: videoComposition, audioMix: audioMix, plan: plan,
                      output: url, format: format, gifSize: gifSize, control: activeControl)
        }
    }
    
    func cancel() {
        guard state == .exporting else { return }
        control.cancel()
        reader?.cancelReading()
    }
    
    func reset() {
        guard state != .exporting else { return }
        stats = ExportStats()
        logText = ""
        state = .idle
    }
    
    private func failEarly(_ message: String) {
        appendLog("Export failed: \(message)")
        state = .failed(message)
    }
    
    // MARK: Pipeline (work queue)
    
    private func run(composition: AVAsset, videoComposition: AVVideoComposition?, audioMix: AVAudioMix?, plan: ExportPlan,
                     output finalURL: URL, format: ExportFormat, gifSize: ExportFormat.GifSize, control: ExportControl) {
        // What AVAssetWriter makes: the finished file, or what FFmpeg turns into it.
        let rendered = format.rendered
        let url = format.needsFFmpeg
            ? finalURL.deletingLastPathComponent().appendingPathComponent("render-tmp.\(rendered.ext)") : finalURL
        do {
            // ── Reader: frames come out of ClipCompositor, audio out of the composition's mix.
            let reader = try AVAssetReader(asset: composition)
            
            var videoOutput: AVAssetReaderVideoCompositionOutput?
            if !format.isAudioOnly {
                let videoTracks = composition.tracks(withMediaType: .video)
                guard !videoTracks.isEmpty else { throw ExportError(L("The timeline has no video to render.")) }
                
                let output = AVAssetReaderVideoCompositionOutput(
                    videoTracks: videoTracks,
                    videoSettings: [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA])
                output.videoComposition = videoComposition
                output.alwaysCopiesSampleData = false
                guard reader.canAdd(output) else { throw ExportError(L("The video track could not be read.")) }
                reader.add(output)
                videoOutput = output
            }
            
            var audioOutput: AVAssetReaderAudioMixOutput?
            let audioTracks = composition.tracks(withMediaType: .audio)
            let pcm: [String: Any] = [
                AVFormatIDKey: kAudioFormatLinearPCM,
                AVSampleRateKey: Constants.EXPORT_AUDIO_SAMPLE_RATE,
                AVNumberOfChannelsKey: 2,
                AVLinearPCMBitDepthKey: 16,
                AVLinearPCMIsFloatKey: false,
                AVLinearPCMIsBigEndianKey: false,
                AVLinearPCMIsNonInterleaved: false
            ]
            if !audioTracks.isEmpty, !format.isGif {
                let output = AVAssetReaderAudioMixOutput(audioTracks: audioTracks, audioSettings: pcm)
                output.alwaysCopiesSampleData = false
                output.audioMix = audioMix                     // clip volumes, the same mix the preview plays
                output.audioTimePitchAlgorithm = .spectral     // audio of a sped-up / slowed clip keeps its pitch
                if reader.canAdd(output) {
                    reader.add(output)
                    audioOutput = output
                }
            }
            log(audioOutput != nil
                ? "Audio: mixing \(audioTracks.count) track(s) → "
                    + (rendered == .wav ? "PCM" : "AAC \(Constants.EXPORT_AUDIO_BITRATE / 1000) kbps")
                : "Audio: none (silent export)")
            
            // ── Writer: H.264 + AAC in .mp4 / .mov, or only the sound
            let fileType: AVFileType = rendered == .mov ? .mov : rendered == .m4a ? .m4a : rendered == .wav ? .wav : .mp4
            let writer = try AVAssetWriter(outputURL: url, fileType: fileType)
            writer.shouldOptimizeForNetworkUse = rendered != .wav
            
            let videoSettings: [String: Any] = [
                AVVideoCodecKey: AVVideoCodecType.h264,
                AVVideoWidthKey: plan.width,
                AVVideoHeightKey: plan.height,
                AVVideoCompressionPropertiesKey: [
                    AVVideoAverageBitRateKey: plan.videoBitrate,
                    AVVideoProfileLevelKey: AVVideoProfileLevelH264HighAutoLevel,
                    AVVideoExpectedSourceFrameRateKey: plan.frameRate,
                    AVVideoMaxKeyFrameIntervalKey: plan.frameRate * Constants.EXPORT_KEYFRAME_SECONDS
                ] as [String: Any]
            ]
            var videoInput: AVAssetWriterInput?
            if videoOutput != nil {
                let input = AVAssetWriterInput(mediaType: .video, outputSettings: videoSettings)
                input.expectsMediaDataInRealTime = false
                guard writer.canAdd(input) else { throw ExportError(L("The video encoder rejected these settings.")) }
                writer.add(input)
                videoInput = input
            }
            
            var audioInput: AVAssetWriterInput?
            if audioOutput != nil {
                let aac: [String: Any] = [
                    AVFormatIDKey: kAudioFormatMPEG4AAC,
                    AVSampleRateKey: Constants.EXPORT_AUDIO_SAMPLE_RATE,
                    AVNumberOfChannelsKey: 2,
                    AVEncoderBitRateKey: Constants.EXPORT_AUDIO_BITRATE
                ]
                let input = AVAssetWriterInput(mediaType: .audio, outputSettings: rendered == .wav ? pcm : aac)
                input.expectsMediaDataInRealTime = false
                if writer.canAdd(input) {
                    writer.add(input)
                    audioInput = input
                }
            }
            
            if format.isAudioOnly, audioInput == nil { throw ExportError(L("This project has no sound to export.")) }
            
            guard reader.startReading() else {
                throw reader.error ?? ExportError(L("The timeline could not be read for export."))
            }
            guard writer.startWriting() else {
                reader.cancelReading()
                throw writer.error ?? ExportError(L("The output file could not be created."))
            }
            writer.startSession(atSourceTime: .zero)
            log("Encoder ready, rendering…")
            
            DispatchQueue.main.async { [weak self] in
                self?.reader = reader
                self?.writer = writer
            }
            
            // ── Pump both streams until they run dry.
            let group = DispatchGroup()
            let meter = FrameMeter()
            
            if let videoOutput, let videoInput { pump(output: videoOutput, input: videoInput, label: "video", group: group, control: control,
                 onSample: { [weak self] pts in
                    meter.frames += 1
                    let n = meter.frames
                    if n % Constants.EXPORT_PROGRESS_FRAME_INTERVAL == 0 {
                        let now = Date()
                        let elapsed = now.timeIntervalSince(meter.lastTime)
                        let fps = elapsed > 0 ? Double(n - meter.lastFrames) / elapsed : 0
                        meter.lastTime = now
                        meter.lastFrames = n
                        self?.publish(frame: n, total: plan.totalFrames, fps: fps)
                    }
                    if n % Constants.EXPORT_LOG_FRAME_INTERVAL == 0 {
                        self?.log(String(format: "Core Image: frame %d/%d (t=%.2fs)", n, max(plan.totalFrames, n), pts))
                    }
                 },
                 onFinish: { [weak self] in
                    self?.log("Video: \(meter.frames) frames composited")
                    let elapsed = Date().timeIntervalSince(self?.startedAt ?? Date())
                    self?.publish(frame: meter.frames, total: plan.totalFrames,
                                  fps: elapsed > 0 ? Double(meter.frames) / elapsed : 0)
                 }) }
            if let audioOutput, let audioInput {
                pump(output: audioOutput, input: audioInput, label: "audio", group: group, control: control,
                     onSample: !format.isAudioOnly ? nil : { [weak self] pts in
                        self?.publish(fraction: pts / max(plan.durationSeconds, 0.001))
                     },
                     onFinish: { [weak self] in self?.log("Audio: stream finished") })
            }
            
            group.notify(queue: workQueue) { [weak self] in
                guard let self else { return }
                
                if control.isCancelled {
                    reader.cancelReading()
                    writer.cancelWriting()
                    try? FileManager.default.removeItem(at: url)
                    if let reason = control.reason {
                        self.finish(.failed(reason))
                    } else {
                        self.finish(.cancelled)
                    }
                    return
                }
                if writer.status == .failed {
                    reader.cancelReading()
                    try? FileManager.default.removeItem(at: url)
                    self.finish(.failed(Self.describe(writer.error)))
                    return
                }
                if reader.status == .failed {
                    writer.cancelWriting()
                    try? FileManager.default.removeItem(at: url)
                    self.finish(.failed(Self.describe(reader.error)))
                    return
                }
                
                self.log("Finalizing file…")
                writer.finishWriting {
                    if writer.status == .completed {
                        if format.needsFFmpeg {
                            self.workQueue.async {
                                self.convert(url, to: finalURL, format: format, gifSize: gifSize, plan: plan, control: control)
                            }
                        } else {
                            self.finish(.finished(url))
                        }
                    } else {
                        try? FileManager.default.removeItem(at: url)
                        self.finish(.failed(Self.describe(writer.error)))
                    }
                }
            }
        } catch {
            try? FileManager.default.removeItem(at: url)
            finish(.failed(Self.describe(error)))
        }
    }
    
    /// The last task: FFmpeg makes the chosen format from the rendered file.
    private func convert(_ source: URL, to output: URL, format: ExportFormat, gifSize: ExportFormat.GifSize, plan: ExportPlan,
                         control: ExportControl) {
        let name = format.isGif ? "Making the GIF" : "Finalizing Export (\(format.ext.uppercased()))"
        DispatchQueue.main.async { [weak self] in
            guard let self, self.state == .exporting else { return }
            self.taskName = name
            self.countsFrames = false
            self.tasksDone = 1
            self.stats.percent = 0
        }
        log("\(name)…")
        let commands = format.finishCommands(from: source, to: output, work: output.deletingLastPathComponent(), gifSize: gifSize,
                                             width: plan.width, height: plan.height, fps: plan.frameRate)
        var result: State = .finished(output)
        for (index, command) in commands.enumerated() {
            let outcome = FFmpegBackend.run(command, duration: plan.durationSeconds, progress: { [weak self] done in
                self?.publish(fraction: (Double(index) + done) / Double(commands.count))
            }, isCancelled: { control.isCancelled })
            if control.isCancelled {
                result = control.reason.map { .failed($0) } ?? .cancelled
                break
            }
            if case .failure(let error) = outcome {
                result = .failed(error.message)
                break
            }
        }
        try? FileManager.default.removeItem(at: source)
        if case .finished = result {} else { try? FileManager.default.removeItem(at: output) }
        finish(result)
    }
    
    /// Moves samples from a reader output to a writer input whenever the writer is ready.
    private func pump(output: AVAssetReaderOutput, input: AVAssetWriterInput, label: String,
                      group: DispatchGroup, control: ExportControl, onSample: ((Double) -> Void)?,
                      onFinish: @escaping () -> Void) {
        let queue = DispatchQueue(label: "com.vanvatcorporation.doubleclips.export.\(label)")
        let state = PumpState()
        group.enter()
        input.requestMediaDataWhenReady(on: queue) {
            while input.isReadyForMoreMediaData && !state.done {
                var keepGoing = true
                autoreleasepool {
                    if control.isCancelled {
                        keepGoing = false
                    } else if let sample = output.copyNextSampleBuffer() {
                        let pts = CMSampleBufferGetPresentationTimeStamp(sample).seconds
                        if input.append(sample) {
                            onSample?(pts)
                        } else {
                            keepGoing = false      // writer failed; status is checked afterwards
                        }
                    } else {
                        keepGoing = false          // end of stream (or reader cancelled / failed)
                    }
                }
                if !keepGoing {
                    state.done = true
                    if !control.isCancelled { onFinish() }
                    input.markAsFinished()
                    group.leave()
                    return
                }
            }
        }
    }
    
    // MARK: Main-thread updates
    
    
    /// Thread-safe: log lines are queued onto the main thread in order.
    func log(_ message: String) {
        DispatchQueue.main.async { [weak self] in self?.appendLog(message) }
    }
    
    /// Main thread. "Enable log" / "Truncate log" are honored at the moment a line is added (Android).
    private func appendLog(_ message: String) {
        guard logEnabled else { return }
        var text = logText.isEmpty ? message : logText + "\n" + message
        let limit = Constants.DEFAULT_LOGGING_LIMIT_CHARACTERS
        if truncateLog, text.count > limit {
            text = String(text.suffix(limit))
            if let newline = text.firstIndex(of: "\n") {      // don't start mid-line
                text = String(text[text.index(after: newline)...])
            }
        }
        logText = text
    }
    
    private func publish(frame: Int, total: Int, fps: Double) {
        DispatchQueue.main.async { [weak self] in
            guard let self, self.state == .exporting else { return }
            let totalFrames = max(total, frame)
            self.stats = ExportStats(frame: frame, totalFrames: totalFrames, fps: fps,
                                     percent: min(100, Double(frame) * 100 / Double(max(totalFrames, 1))))
        }
    }
    
    /// For a task that has no frames to count.
    private func publish(fraction: Double) {
        DispatchQueue.main.async { [weak self] in
            guard let self, self.state == .exporting, !self.countsFrames else { return }
            self.stats.percent = min(100, max(0, fraction * 100))
        }
    }
    
    private func finish(_ newState: State) {
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            switch newState {
            case .finished(let url):
                self.stats.percent = 100
                self.tasksDone = self.tasksTotal
                let elapsed = Date().timeIntervalSince(self.startedAt)
                let size = (try? FileManager.default.attributesOfItem(atPath: url.path)[.size] as? NSNumber)?.int64Value ?? 0
                // Sound alone has no frames to count.
                let speed = self.stats.frame > 0 && elapsed > 0 ? String(format: " (avg %.2f fps)", Double(self.stats.frame) / elapsed) : ""
                self.appendLog(String(format: "Export finished in %.1fs%@ — %@", elapsed, speed, Self.formatBytes(size)))
            case .failed(let message):
                self.appendLog("Export failed: \(message)")
            case .cancelled:
                self.appendLog("Export cancelled.")
            default:
                break
            }
            self.state = newState
            self.reader = nil
            self.writer = nil
            UIApplication.shared.isIdleTimerDisabled = false
            if let observer = self.backgroundObserver {
                NotificationCenter.default.removeObserver(observer)
                self.backgroundObserver = nil
            }
        }
    }
    
    // MARK: Files
    
    /// <tmp>/DoubleClips-Export/<name>.mp4 — older exports are removed first so they don't pile up.
    private static func prepareOutputURL(fileName: String) throws -> URL {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent(Constants.EXPORT_TEMP_DIRECTORY, isDirectory: true)
        try? FileManager.default.removeItem(at: directory)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        return directory.appendingPathComponent(fileName)
    }
    
    static func availableBytes() -> Int64? {
        let values = try? FileManager.default.temporaryDirectory
            .resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey])
        return values?.volumeAvailableCapacityForImportantUsage
    }
    
    static func formatBytes(_ bytes: Int64) -> String {
        ByteCountFormatter.string(fromByteCount: bytes, countStyle: .binary)
    }
    
    private static func describe(_ error: Error?) -> String {
        guard let error else { return L("Export failed for an unknown reason.") }
        let ns = error as NSError
        // Surface the underlying AVFoundation reason when there is one: "Cannot Encode" alone helps nobody.
        if let underlying = ns.userInfo[NSUnderlyingErrorKey] as? NSError {
            return "\(ns.localizedDescription) (\(underlying.localizedDescription))"
        }
        return ns.localizedDescription
    }
}
