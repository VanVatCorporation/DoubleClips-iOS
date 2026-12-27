import AVFoundation

// MARK: - What a template's clips need done on their media
//
// Reverse, voice clean-up, noise reduction and pitch are played from a processed copy of the clip's file, and in the editor each
// copy is made when its setting is switched on. A template goes straight to the export, so the copies are made here first: of the
// user's media and of the template's own. Same files and names as the editor's (EditingView+Reverse, VoiceCleanup,
// AudioDenoiseMedia, AudioPitchMedia). What can't be made is logged and the clip renders without it.

enum TemplateMedia {

    static func process(_ timeline: EditingView.Timeline, projectPath: String, log: @escaping (String) -> Void) async {
        let clips = timeline.tracks.flatMap { $0.clips }
        let folder = URL(fileURLWithPath: projectPath).appendingPathComponent(Constants.DEFAULT_CLIP_DIRECTORY, isDirectory: true)

        // Reverse: one copy of a source serves all its clips.
        var names = Set<String>()
        for clip in clips where clip.isReverse && (clip.type == .video || clip.type == .audio) && names.insert(clip.clipName).inserted {
            let copyName = EditingView.ReverseManager.cacheName(for: clip.clipName)
            let source = ProjectLibrary.playableURL(projectPath, clip.clipName)
            let made = await make(folder.appendingPathComponent(copyName), Lf("Reversing %@…", "\(clip.clipName)"), log) { work in
                let length = AVURLAsset(url: source).duration.seconds
                guard length.isFinite, length > 0.1 else { throw ReverseProcessor.Failure(L("This clip is too short to reverse.")) }
                try ReverseProcessor.run(source: source, start: 0, length: length, withAudio: true, output: work,
                                         progress: { _ in }, isCancelled: { false })
            }
            for c in clips where c.isReverse && c.clipName == clip.clipName { c.reversedCopy = made ? copyName : nil }
        }

        // The sound, in the order the copies build on each other: clean-up or noise reduction, then the pitch of that.
        for clip in clips where !clip.isReverse {
            var source = clip.mediaURL(projectPath: projectPath)
            guard clip.type == .audio || clip.type == .video && clip.isClipHasAudio else { continue }
            if let mode = clip.voiceCleanupMode {
                let input = source
                let copy = VoiceCleanupMedia.url(projectPath: projectPath, clipName: clip.clipName, mode: mode)
                if await make(copy, Lf("Cleaning up the voice in %@…", "\(clip.clipName)"), log, { work in
                    try VoiceCleanupMedia.make(source: input, output: work, mode: mode, progress: { _ in })
                }) { source = copy }
            } else if let tag = clip.audioDenoiseTag {
                let input = source, strength = clip.audioDenoiseStrength
                let copy = AudioDenoiseMedia.url(projectPath: projectPath, clipName: clip.clipName, tag: tag)
                if await make(copy, Lf("Reducing the noise in %@…", "\(clip.clipName)"), log, { work in
                    try AudioDenoiseRenderer.run(source: input, output: work, reductionDb: strength, progress: { _ in }, isCancelled: { false })
                }) { source = copy }
            }
            if let tag = clip.audioPitchTag {
                let input = source, cents = clip.audioPitchCents, curve = clip.audioPitchCurve
                _ = await make(AudioPitchMedia.url(projectPath: projectPath, clipName: clip.clipName, tag: tag),
                               Lf("Changing the pitch of %@…", "\(clip.clipName)"), log) { work in
                    try AudioPitchRenderer.run(source: input, output: work, cents: cents, curve: curve, progress: { _ in }, isCancelled: { false })
                }
            }
        }
    }

    /// Normalize: the gain in the template was measured on the maker's sound, so it is measured again on the user's.
    static func normalize(_ timeline: EditingView.Timeline, projectPath: String, changedSounds: Set<String>) async {
        var gains: [String: Float] = [:]        // the pieces of a repeated clip start on the same footage: one gain for all of them
        for clip in timeline.tracks.flatMap({ $0.clips })
        where clip.audioNormalize && (clip.type == .video && clip.isClipHasAudio && clip.clipName.hasPrefix("template-slot-")
                                      || clip.type == .audio && changedSounds.contains(clip.clipName)) {
            let key = "\(clip.clipName)|" + (clip.isReverse ? "e\(clip.endClipTrim)" : "s\(clip.startClipTrim)")
            if gains[key] == nil {
                let url = clip.mediaURL(projectPath: projectPath), from = Double(clip.startClipTrim)
                let seconds = clip.timeMap.sourceOffset(atLocal: Double(clip.duration))
                gains[key] = await offMain { AudioNormalize.measureGainDb(url: url, from: from, seconds: seconds) } ?? 0
            }
            clip.audioNormalizeDb = gains[key] ?? 0
        }
    }

    /// Makes `url` unless it is there; it only gets its name once it is complete.
    private static func make(_ url: URL, _ line: String, _ log: (String) -> Void, _ work: @escaping (URL) throws -> Void) async -> Bool {
        if ProxyMedia.isMade(url) { return true }
        log(line)
        let failure: String? = await offMain {
            let fm = FileManager.default
            let partial = url.deletingPathExtension().appendingPathExtension("tmp." + url.pathExtension)
            defer { try? fm.removeItem(at: partial) }
            do {
                try fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
                try work(partial)
                try? fm.removeItem(at: url)
                try fm.moveItem(at: partial, to: url)
                return nil
            } catch {
                return error.localizedDescription
            }
        }
        if let failure { log(Lf("That didn't work, the clip plays without it: %@", "\(failure)")) }
        return failure == nil
    }

    private static func offMain<T>(_ work: @escaping () -> T) async -> T {
        await withCheckedContinuation { done in
            DispatchQueue.global(qos: .userInitiated).async { done.resume(returning: work()) }
        }
    }
}
