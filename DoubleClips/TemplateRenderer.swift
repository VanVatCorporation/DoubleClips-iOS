import SwiftUI
import AVFoundation

// MARK: - Rendering a template
//
// "Use template": the template's timeline with the user's media dropped into its replaceable clips, built
// in a temporary project folder and handed to the normal export screen (same engine as the editor).
//
//   1. Fetch a FRESH copy of the template's timeline (each parse makes new clip objects).
//   2. Download the template's resources (locked media, audio, fonts) from `templateContentLink`, cached on
//      the device per template + timestamp, and copy them into the folder's Clips/ and Fonts/.
//   3. Slot i (white stripe i) gets the i-th picked file:
//        - the clip keeps everything about it (position, scale, rotation, keyframes, animations, effects),
//        - the new media is scaled to COVER the template clip's box and centred on it (the position, also
//          in each keyframe, is shifted by the change in the box's centre),
//        - a video keeps the trim the user chose, capped at the slot's length; a shorter one simply ends
//          early (nothing after it moves); a still lasts the slot's whole length.
//   4. project.settings = the screen's export settings (which start as the template's own canvas).

/// A template ready to render.
struct PreparedTemplateRender: Identifiable {
    let id = UUID()
    let project: ProjectData
    let timeline: EditingView.Timeline
    let directory: URL
}

enum TemplateRenderer {
    
    struct RenderError: LocalizedError {
        let message: String
        init(_ message: String) { self.message = message }
        var errorDescription: String? { message }
    }
    
    private static let fontExtensions: Set<String> = ["ttf", "otf", "ttc", "otc"]
    
    @MainActor
    /// `asProject`: the working folder is a real project in the projects folder (named after the template), saved with its
    /// timeline and settings and ready for the editor; it must NOT be cleaned up. Otherwise it is a temporary folder for the export.
    static func prepare(template: TemplateData, slots: [TemplateClipSlot], content: TemplateContent, settings: EditingView.VideoSettings,
                        asProject: Bool = false, log: @escaping (String) -> Void) async throws -> PreparedTemplateRender {
        let fm = FileManager.default
        
        // 1. A fresh timeline (never the one the screen shows: this one gets edited).
        log("Loading the template's timeline…")
        let info = try await TemplateTimelineLoader.load(for: template)
        guard let timeline = info.timeline else { throw RenderError(L("This template has no timeline.")) }
        guard info.slots.count == slots.count else {
            throw RenderError(Lf("The template changed: it now has %lld replaceable clips, not %lld. Reopen it.", info.slots.count, slots.count))
        }
        
        guard content.matches(timeline) else { throw RenderError(L("The template changed: its texts or sounds are different now. Reopen it.")) }
        
        let directory: URL
        if asProject {
            let projects = URL(fileURLWithPath: Constants.DEFAULT_PROJECT_DIRECTORY, isDirectory: true)
            try fm.createDirectory(at: projects, withIntermediateDirectories: true)
            let illegal = CharacterSet(charactersIn: "\\/:*?\"<>|")
            var safe = (template.templateTitle.isEmpty ? "Template" : template.templateTitle)
                .components(separatedBy: illegal).joined(separator: " ").trimmingCharacters(in: .whitespaces)
            if safe.isEmpty { safe = "Template" }
            var candidate = projects.appendingPathComponent(safe, isDirectory: true)
            var n = 1
            while fm.fileExists(atPath: candidate.path) {
                candidate = projects.appendingPathComponent("\(safe) (\(n))", isDirectory: true)
                n += 1
            }
            directory = candidate
        } else {
            directory = fm.temporaryDirectory.appendingPathComponent(Constants.TEMPLATE_RENDER_FOLDER_PREFIX + UUID().uuidString,
                                                                      isDirectory: true)
        }
        let clipsDirectory = directory.appendingPathComponent(Constants.DEFAULT_CLIP_DIRECTORY, isDirectory: true)
        let fontsDirectory = directory.appendingPathComponent(Constants.PROJECT_FONTS_DIRECTORY, isDirectory: true)
        try fm.createDirectory(at: clipsDirectory, withIntermediateDirectories: true)
        try fm.createDirectory(at: fontsDirectory, withIntermediateDirectories: true)
        
        do {
            // 2. Resources.
            let clips = timeline.tracks.flatMap { $0.clips }
            var needed: [String] = (template.additionalResourceName ?? [])
            for clip in clips {
                switch TemplateClipRole.role(of: clip) {
                case .locked, .audio: needed.append(clip.clipName)
                case .text:
                    if let font = clip.textStyle?.fontFile, !font.isEmpty { needed.append((font as NSString).lastPathComponent) }
                default: break
                }
            }
            var seen = content.replacedFiles(timeline)            // a sound the person replaced isn't downloaded
            let names = needed
                .map { ($0 as NSString).lastPathComponent.trimmingCharacters(in: .whitespaces) }
                .filter { !$0.isEmpty && $0 != ".." && $0 != "." && seen.insert($0).inserted }
            try await fetchResources(names, template: template,
                                     clipsDirectory: clipsDirectory, fontsDirectory: fontsDirectory, log: log)
            
            let changedSounds = try content.apply(to: timeline, clipsDirectory: clipsDirectory, frameRate: settings.frameRate)
            
            // 3. The user's media into the replaceable clips.
            for (i, slotInfo) in info.slots.enumerated() {
                let slot = slots[i]
                guard slot.isFilled, let clip = clips.first(where: { $0.id == slotInfo.id }) else {
                    throw RenderError(Lf("Clip %lld is empty.", i + 1))
                }
                let source = URL(fileURLWithPath: slot.path)
                let ext = source.pathExtension.isEmpty ? (slot.kind == .video ? "mov" : "png") : source.pathExtension.lowercased()
                let name = "template-slot-\(i + 1).\(ext)"
                let destination = clipsDirectory.appendingPathComponent(name)
                try? fm.removeItem(at: destination)
                try fm.copyItem(at: source, to: destination)
                
                let media = await MediaProbe.probe(destination)
                let isVideo = slot.kind == .video
                // How loud the maker left this clip stays (muted under the music, for one); a slot that held a silent file has no say.
                if clip.type != .video || !clip.isClipHasAudio { clip.videoProperties.valueVolume = 1 }
                clip.reversedCopy = nil                        // belongs to the maker's file
                clip.type = isVideo ? .video : .image
                clip.clipName = name
                retarget(clip, mediaWidth: media.width, mediaHeight: media.height, stretchToFull: settings.isStretchToFull)
                
                let target = Float(slotInfo.duration)
                if isVideo {
                    let total = max(0.05, media.duration)
                    let start = min(Float(max(0, slot.startTrim)), max(0, total - 0.05))
                    let wanted = Float(slot.endTrim) > Float(slot.startTrim) ? Float(slot.endTrim) - Float(slot.startTrim) : total - start
                    let span = max(0.05, min(wanted, total - start))      // the footage the user chose
                    clip.originalDuration = total
                    clip.startClipTrim = start
                    clip.endClipTrim = max(0, total - start - span)
                    clip.refitDuration()                                  // how long it plays at the clip's speed
                    if clip.duration > target {                           // the template only gives it `target` seconds
                        clip.duration = target
                        clip.endClipTrim = max(0, total - start - Float(clip.timeMap.sourceOffset(atLocal: Double(target))))
                    }
                    clip.isClipHasAudio = media.hasAudio
                    clip.audioVolume = media.hasAudio ? 1 : 0
                } else {
                    clip.originalDuration = target
                    clip.startClipTrim = 0
                    clip.endClipTrim = 0
                    clip.duration = target
                    clip.isClipHasAudio = false
                    clip.audioVolume = 0
                }
                log(String(format: "Clip %d placed: %@, %.1fs of %.1fs", i + 1, isVideo ? "video" : "image",
                           clip.duration, target))
                if isVideo, let fix = slot.shortFix, clip.duration < target - 0.05 {
                    await applyShortFix(timeline, clip, fix, slotDuration: target, video: destination,
                                        clipsDirectory: clipsDirectory, number: i + 1, frameRate: settings.frameRate, log: log)
                }
            }
            
            await TemplateMedia.normalize(timeline, projectPath: directory.path, changedSounds: changedSounds)
            if !asProject {                                    // in a project the editor makes these copies when it opens
                await TemplateMedia.process(timeline, projectPath: directory.path, log: log)
            }
            
            // 4. Settings, fonts, the project record.
            let settingsURL = directory.appendingPathComponent(Constants.DEFAULT_VIDEO_SETTINGS_FILENAME)
            try JSONEncoder().encode(settings).write(to: settingsURL, options: .atomic)
            ProjectFonts.registerAll(projectPath: directory.path)
            
            let title = asProject ? directory.lastPathComponent
                : (template.templateTitle.isEmpty ? "Template" : template.templateTitle)
            var project = ProjectData(projectPath: directory.path, projectTitle: title,
                                      projectTimestamp: Int64(Date().timeIntervalSince1970 * 1000),
                                      projectSize: 0, projectDuration: Int64(timeline.duration * 1000))
            if asProject {
                IOHelper.createEmptyDirectories(IOHelper.combinePath(directory.path, Constants.DEFAULT_CLIP_TEMP_DIRECTORY, "frames"))
                IOHelper.createEmptyDirectories(IOHelper.combinePath(directory.path, Constants.DEFAULT_PREVIEW_CLIP_DIRECTORY))
                MediaLinks.initNewProject(directory.path, copyImports: MediaLinks.globalCopyImports)   // later imports follow the app setting
                project.version = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String
                project.savePropertiesAtProject()
                // The timeline is written NOW (the editor opens right after); the store then adds the preview picture.
                timeline.recalculateDuration()
                timeline.reloadTrackIndex()
                let json = try JSONEncoder().encode(timeline)
                try json.write(to: directory.appendingPathComponent(Constants.DEFAULT_TIMELINE_FILENAME), options: .atomic)
                try? EditingView.TimelineStore.save(project: project, timeline: timeline, settings: settings)
                log("Project \"\(title)\" created.")
            } else {
                log("Ready to render.")
            }
            return PreparedTemplateRender(project: project, timeline: timeline, directory: directory)
        } catch {
            try? fm.removeItem(at: directory)
            throw error
        }
    }
    
    // MARK: A video shorter than the template's clip
    
    /// The clip is shorter than the slot: fill the rest of the slot's time the way the person chose.
    /// stretch slows the clip down so it lasts the whole slot (not below the slowest speed the editor allows), loop puts copies of it
    /// one after the other, freeze holds the last picture as a still. Whatever cannot be done leaves the clip ending early.
    @MainActor
    private static func applyShortFix(_ timeline: EditingView.Timeline, _ clip: EditingView.Clip, _ fix: TemplateClipSlot.ShortFix,
                                      slotDuration: Float, video: URL, clipsDirectory: URL, number: Int, frameRate: Int,
                                      log: @escaping (String) -> Void) async {
        let minLength: Float = 0.05
        let source = max(minLength, clip.originalDuration - clip.startClipTrim - clip.endClipTrim)   // source seconds it plays
        let length = clip.duration
        guard let track = timeline.tracks.first(where: { $0.clips.contains(where: { $0 === clip }) }),
              let at = track.clips.firstIndex(where: { $0 === clip }) else { return }
        
        switch fix {
        case .stretch:
            // the same speed, or the same speed curve, slowed down until the footage lasts the whole slot
            let slowest = Float(EditingView.ClipTimeMap.minSpeed)
            let factor = source / max(0.001, Float(clip.timeMap.sourceOffset(atLocal: Double(slotDuration))))
            clip.videoProperties.valueSpeed = max(slowest, clip.videoProperties.valueSpeed * factor)
            for i in clip.keyframes.keyframes.indices where clip.keyframes.keyframes[i].animates(.speed) {
                clip.keyframes.keyframes[i].value.valueSpeed = max(slowest, clip.keyframes.keyframes[i].value.valueSpeed * factor)
            }
            let speed = source / slotDuration
            clip.refitDuration()
            clip.duration = min(slotDuration, max(minLength, clip.duration))
            log(String(format: "Clip %d stretched to %.1fs (speed %.2fx).", number, clip.duration, speed))
            
        case .loop:
            guard length > minLength else { return }
            var filled = length
            var copies = 0
            let speedCurve = clip.keyframes.isAnimated(.speed)
            var last = clip
            while filled < slotDuration - 0.02, copies < 200 {
                let copy = clip.copy()
                copy.startTime = clip.startTime + filled
                if !speedCurve { continuePiece(copy, from: filled, frameRate: frameRate) }   // a speed curve plays again with each copy, and so does the rest
                let remaining = slotDuration - filled
                if remaining < length {            // the last copy plays only the first part of the source
                    let playSource = Float(clip.timeMap.sourceOffset(atLocal: Double(remaining)))
                    let span = max(minLength, min(source, playSource))
                    if copy.isReverse {                                                     // its first part is the footage's end
                        copy.startClipTrim = max(0, copy.originalDuration - copy.endClipTrim - span)
                    } else {
                        copy.endClipTrim = max(0, copy.originalDuration - copy.startClipTrim - span)
                    }
                    copy.duration = max(minLength, remaining)
                }
                track.clips.insert(copy, at: at + 1 + copies)
                handOverEnd(last, to: copy)
                last = copy
                filled += copy.duration
                copies += 1
            }
            log("Clip \(number) repeated \(copies) more time(s) to fill " + String(format: "%.1fs.", slotDuration))
            
        case .freeze:
            // a reversed clip ends on its footage's start
            let lastSecond = clip.isReverse ? Double(clip.startClipTrim) : max(0, Double(clip.originalDuration - clip.endClipTrim - 0.05))
            let still = clipsDirectory.appendingPathComponent("template-freeze-\(number).png")
            guard await grabFrame(of: video, at: lastSecond, to: still) else {
                log("Clip \(number): the last picture couldn't be read, the clip ends early.")
                return
            }
            let hold = clip.copy()
            hold.type = .image
            hold.clipName = still.lastPathComponent
            hold.startTime = clip.startTime + length
            hold.videoProperties.valueSpeed = 1
            hold.isReverse = false
            continuePiece(hold, from: length, frameRate: frameRate)
            let rest = slotDuration - length
            hold.originalDuration = rest
            hold.startClipTrim = 0
            hold.endClipTrim = 0
            hold.duration = rest
            hold.isClipHasAudio = false
            hold.audioVolume = 0
            track.clips.insert(hold, at: at + 1)
            handOverEnd(clip, to: hold)
            log(String(format: "Clip %d holds its last picture for %.1fs.", number, rest))
        }
    }
    
    /// A piece that continues a clip `offset` seconds after its start: the movement goes on where it is by then instead of starting
    /// over, and what belongs to the clip's start (in animation, fade-in) stays with the first piece, what belongs to its end (out
    /// animation, fade-out, transition) goes to the last one.
    static func continuePiece(_ piece: EditingView.Clip, from offset: Float, frameRate: Int) {
        piece.keyframes.keyframes = piece.keyframes.keyframes.map { key in
            var k = key
            k.time -= offset
            return k
        }
        KeyframeCut.foldStart(&piece.keyframes, &piece.videoProperties, frameRate: frameRate)
        piece.keyframes.reassignKeyframes(frameRate: frameRate)
        if var m = piece.motionTracking {
            for i in m.baseKeys.indices { m.baseKeys[i].time -= offset }
            piece.motionTracking = m
        }
        piece.colorGrade?.shiftKeys(-offset)
        piece.masks = piece.masks.map { mask in
            var m = mask
            m.keys = m.keys.map { key in
                var k = key
                k.time -= offset
                return k
            }
            return m
        }
        piece.inAnimation = EditingView.AnimationClip()
        piece.audioFadeIn = 0
    }
    
    /// `next` now ends what `before` used to end.
    static func handOverEnd(_ before: EditingView.Clip, to next: EditingView.Clip) {
        next.outAnimation = before.outAnimation
        next.audioFadeOut = before.audioFadeOut
        next.endTransition = before.endTransition
        next.endTransitionEnabled = before.endTransitionEnabled
        before.endTransition = nil
        before.endTransitionEnabled = false
        before.outAnimation = EditingView.AnimationClip()
        before.audioFadeOut = 0
    }
    
    /// Writes the frame of `video` at `seconds` to `url` as a PNG; true when the picture exists afterwards.
    private static func grabFrame(of video: URL, at seconds: Double, to url: URL) async -> Bool {
        let generator = AVAssetImageGenerator(asset: AVURLAsset(url: video))
        generator.appliesPreferredTrackTransform = true
        generator.requestedTimeToleranceBefore = .zero
        generator.requestedTimeToleranceAfter = .zero
        do {
            let image = try await generator.image(at: CMTime(seconds: seconds, preferredTimescale: 600)).image
            guard let data = UIImage(cgImage: image).pngData() else { return false }
            try data.write(to: url, options: .atomic)
            return true
        } catch {
            return false
        }
    }
    
    static func cleanup(_ directory: URL) {
        try? FileManager.default.removeItem(at: directory)
    }
    
    // MARK: Resources
    
    private static func resourceCache(for template: TemplateData) -> URL {
        let base = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
        let safeID = String(template.templateId.map { $0.isLetter || $0.isNumber || $0 == "-" ? $0 : "_" })
        return base.appendingPathComponent(Constants.TEMPLATE_RESOURCES_CACHE_FOLDER, isDirectory: true)
            .appendingPathComponent("\(safeID)-\(template.templateTimestamp)", isDirectory: true)
    }
    
    /// Downloads what is not cached yet and copies every resource into the working folder.
    private static func fetchResources(_ names: [String], template: TemplateData,
                                       clipsDirectory: URL, fontsDirectory: URL,
                                       log: @escaping (String) -> Void) async throws {
        guard !names.isEmpty else { return }
        let fm = FileManager.default
        let cache = resourceCache(for: template)
        try fm.createDirectory(at: cache, withIntermediateDirectories: true)
        let base = template.resolvedContentLink
        var failed: [String] = []
        
        for (i, name) in names.enumerated() {
            let cached = cache.appendingPathComponent(name)
            if !fm.fileExists(atPath: cached.path) {
                log("Downloading \(name) (\(i + 1)/\(names.count))…")
                guard !base.isEmpty,
                      let encoded = name.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed),
                      let url = URL(string: base + encoded) else { failed.append(name); continue }
                do {
                    let (temp, response) = try await URLSession.shared.download(from: url)
                    if let http = response as? HTTPURLResponse, !(200...299).contains(http.statusCode) {
                        failed.append("\(name) (\(http.statusCode))")
                        continue
                    }
                    try? fm.removeItem(at: cached)
                    try fm.moveItem(at: temp, to: cached)
                } catch {
                    failed.append("\(name) (\(error.localizedDescription))")
                    continue
                }
            }
            let folder = fontExtensions.contains((name as NSString).pathExtension.lowercased()) ? fontsDirectory : clipsDirectory
            let destination = folder.appendingPathComponent(name)
            try? fm.removeItem(at: destination)
            try fm.copyItem(at: cached, to: destination)
        }
        if !failed.isEmpty {
            throw RenderError(L("The template's files couldn't be downloaded: ") + failed.joined(separator: ", "))
        }
    }
    
    // MARK: Fitting the new media into the template clip's box
    
    /// Puts media of this size in the clip's frame. The frame, and with it the place, the keyframes, the masks and the animations, stays
    /// exactly the template's; the picture is cut to fill it, centred (FrameFill.swift). With stretch-to-fit (or a frame of unknown
    /// size) the clip simply takes the media's size.
    static func retarget(_ clip: EditingView.Clip, mediaWidth: Int, mediaHeight: Int, stretchToFull: Bool) {
        guard mediaWidth > 0, mediaHeight > 0 else { return }
        let framed = !stretchToFull && clip.width > 0 && clip.height > 0
        if !framed {
            clip.width = mediaWidth
            clip.height = mediaHeight
        }
        clip.mediaWidth = framed ? mediaWidth : 0
        clip.mediaHeight = framed ? mediaHeight : 0
    }
}

// MARK: - Use count

enum TemplateUseCounter {
    /// POST /api/increment-use (backend v2) through TemplateAPI, which also sends the account / device so the server can
    /// ignore a double-fire and keep the use count of the template in step everywhere. Best effort.
    static func increment(_ templateId: String) {
        Task { @MainActor in await TemplateAPI.postUse(templateId) }
    }
}
