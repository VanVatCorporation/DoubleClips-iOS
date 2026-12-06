import Foundation
import AVFoundation
import CoreMedia

/// The audio of a part of the timeline, ready to send to speech-to-text: the SAME mix the preview plays and the export writes (the
/// composition builder's audio tracks and clip volumes, clip speed included), cut to the range, mono 16 kHz AAC (small to upload, and
/// what the recogniser wants anyway).
enum CaptionAudio {

    struct Failure: LocalizedError {
        let message: String
        /// The range has nothing to hear (no audio clip in it).
        let noAudio: Bool
        var errorDescription: String? { message }
    }

    /// A copy of the timeline's track layout holding only the clips with these ids, so the mix of it hears only those clips.
    @MainActor
    static func onlyClips(of source: EditingView.Timeline, ids: Set<UUID>) -> EditingView.Timeline {
        let sub = EditingView.Timeline()
        for original in source.tracks {
            let track = EditingView.Track(timelineIndex: original.timelineIndex)
            track.clips = original.clips.filter { ids.contains($0.id) }     // the same clips, not touched
            sub.tracks.append(track)
        }
        sub.recalculateDuration()
        return sub
    }

    /// The first and last second of the clips: the range a "selected clips" transcription covers. nil for none.
    static func rangeOf(_ clips: [EditingView.Clip]) -> (start: Double, end: Double)? {
        guard !clips.isEmpty else { return nil }
        let start = clips.map { Double($0.startTime) }.min() ?? 0
        let end = clips.map { Double($0.startTime + $0.duration) }.max() ?? 0
        return end > start ? (start, end) : nil
    }

    /// Mixes `timeline` and cuts `[rangeStart, rangeEnd]` out of it into a temporary .m4a: the caller deletes it.
    /// Throws `Failure` (with `noAudio`) when the timeline has no audio at all.
    @MainActor
    static func extract(timeline: EditingView.Timeline, projectPath: String, rangeStart: Double, rangeEnd: Double,
                        isCancelled: @escaping @Sendable () -> Bool) async throws -> URL {
        // The builder is what the preview uses, so it runs where the preview runs; only the encoding goes to a background queue.
        let built = EditingView.CompositionBuilder.build(timeline: timeline, projectDir: URL(fileURLWithPath: projectPath))
        guard !built.composition.tracks(withMediaType: .audio).isEmpty else {
            throw Failure(message: L("There is no audio in that part of the timeline."), noAudio: true)
        }
        let out = FileManager.default.temporaryDirectory
            .appendingPathComponent("captions_audio_\(Int(Date().timeIntervalSince1970 * 1000)).m4a")
        let range = CMTimeRange(start: CMTime(seconds: max(0, rangeStart), preferredTimescale: 600),
                                duration: CMTime(seconds: max(0.1, rangeEnd - rangeStart), preferredTimescale: 600))
        let composition = built.composition
        let mix = built.audioMix

        try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
            DispatchQueue.global(qos: .userInitiated).async {
                do {
                    try encode(composition: composition, mix: mix, range: range, to: out, isCancelled: isCancelled)
                    cont.resume()
                } catch {
                    try? FileManager.default.removeItem(at: out)
                    cont.resume(throwing: error)
                }
            }
        }
        return out
    }

    // MARK: - Encoding (background queue)

    private static func encode(composition: AVAsset, mix: AVAudioMix?, range: CMTimeRange, to url: URL,
                               isCancelled: @Sendable () -> Bool) throws {
        try? FileManager.default.removeItem(at: url)
        let reader = try AVAssetReader(asset: composition)
        reader.timeRange = range

        let audioTracks = composition.tracks(withMediaType: .audio)
        let pcm: [String: Any] = [
            AVFormatIDKey: kAudioFormatLinearPCM,
            AVSampleRateKey: 16000,
            AVNumberOfChannelsKey: 1,
            AVLinearPCMBitDepthKey: 16,
            AVLinearPCMIsFloatKey: false,
            AVLinearPCMIsBigEndianKey: false,
            AVLinearPCMIsNonInterleaved: false
        ]
        let output = AVAssetReaderAudioMixOutput(audioTracks: audioTracks, audioSettings: pcm)
        output.alwaysCopiesSampleData = false
        output.audioMix = mix                              // clip volumes, the same mix the preview plays
        output.audioTimePitchAlgorithm = .spectral         // a sped-up / slowed clip keeps its pitch
        guard reader.canAdd(output) else {
            throw Failure(message: L("Could not prepare the audio of the timeline."), noAudio: false)
        }
        reader.add(output)

        let writer = try AVAssetWriter(outputURL: url, fileType: .m4a)
        let aac: [String: Any] = [
            AVFormatIDKey: kAudioFormatMPEG4AAC,
            AVSampleRateKey: 16000,
            AVNumberOfChannelsKey: 1,
            AVEncoderBitRateKey: 48000
        ]
        let input = AVAssetWriterInput(mediaType: .audio, outputSettings: aac)
        input.expectsMediaDataInRealTime = false
        guard writer.canAdd(input) else {
            throw Failure(message: L("Could not prepare the audio of the timeline."), noAudio: false)
        }
        writer.add(input)

        guard reader.startReading() else {
            throw reader.error ?? Failure(message: L("Could not prepare the audio of the timeline."), noAudio: false)
        }
        guard writer.startWriting() else {
            reader.cancelReading()
            throw writer.error ?? Failure(message: L("Could not prepare the audio of the timeline."), noAudio: false)
        }
        writer.startSession(atSourceTime: range.start)

        var wroteAny = false
        while reader.status == .reading {
            if isCancelled() {
                reader.cancelReading()
                writer.cancelWriting()
                throw CancellationError()
            }
            guard input.isReadyForMoreMediaData else { Thread.sleep(forTimeInterval: 0.005); continue }
            guard let sample = output.copyNextSampleBuffer() else { break }
            if !input.append(sample) { break }
            wroteAny = true
        }
        let readerFailed = reader.status == .failed
        let readerError = reader.error
        input.markAsFinished()
        if readerFailed {
            writer.cancelWriting()
            throw readerError ?? Failure(message: L("Could not prepare the audio of the timeline."), noAudio: false)
        }
        let done = DispatchSemaphore(value: 0)
        writer.finishWriting { done.signal() }
        done.wait()
        guard writer.status == .completed, wroteAny,
              let size = (try? FileManager.default.attributesOfItem(atPath: url.path))?[.size] as? NSNumber, size.intValue > 0 else {
            throw writer.error ?? Failure(message: L("Could not prepare the audio of the timeline."), noAudio: false)
        }
    }
}
