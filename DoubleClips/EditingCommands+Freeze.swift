import Foundation
import AVFoundation
#if canImport(UIKit)
import UIKit
#endif

// MARK: - Freeze frame (CapCut style)
//
// The picture at the playhead is held for `hold` seconds (3 by default): the clip is cut at the playhead, the clips after the cut
// on the same track move later by `hold`, and a STILL IMAGE clip with the look the clip had at that moment fills the gap.
// (Desktop and Android hold the video clip itself at a crawl; iOS' speed map stops at 0.1x, so a real still is used here.)
// One undo step: the still clip goes, the later clips move back and the cut is joined again.

enum FreezeFrame {
    static let defaultHold: Float = 3
    
    /// Video clips only (a reversed one plays its source backwards: not supported), with the playhead strictly inside.
    static func canFreeze(_ clip: EditingView.Clip, at time: Float) -> Bool {
        clip.type == .video && !clip.isReverse && time > clip.startTime + 0.05 && time < clip.startTime + clip.duration - 0.05
    }
    
    /// The source second shown at timeline `time` (the trim plus what the speed has consumed).
    static func sourceSecond(of clip: EditingView.Clip, at time: Float) -> Double {
        Double(clip.startClipTrim) + clip.timeMap.sourceOffset(atLocal: Double(max(0, time - clip.startTime)))
    }
    
    /// Saves that frame of the clip's media as a PNG in the project's media folder and returns its file name (nil = could not).
    static func makeStill(of clip: EditingView.Clip, at time: Float, projectPath: String) async -> String? {
        let source = ProjectLibrary.mediaURL(projectPath, clip.clipName)
        let generator = AVAssetImageGenerator(asset: AVURLAsset(url: source))
        generator.appliesPreferredTrackTransform = true
        generator.requestedTimeToleranceBefore = .zero
        generator.requestedTimeToleranceAfter = .zero
        let seconds = max(0, sourceSecond(of: clip, at: time))
        guard let (cgImage, _) = try? await generator.image(at: CMTime(seconds: seconds, preferredTimescale: 600)) else { return nil }
        #if canImport(UIKit)
        guard let data = UIImage(cgImage: cgImage).pngData() else { return nil }
        let name = "freeze_\(UUID().uuidString.prefix(8)).png"
        let url = ProjectLibrary.mediaURL(projectPath, name)
        try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        do { try data.write(to: url, options: .atomic) } catch { return nil }
        return name
        #else
        return nil
        #endif
    }
}

final class FreezeFrameCommand: EditCommand {
    private let timeline: EditingView.Timeline
    private let clip: EditingView.Clip
    private let time: Float
    private let hold: Float
    private let stillName: String
    private let frameRate: Int
    private let split: SplitClipCommand
    private var still: EditingView.Clip?
    private var moved: [(clip: EditingView.Clip, from: Float)] = []
    private var done = false
    
    init(timeline: EditingView.Timeline, clip: EditingView.Clip, time: Float, hold: Float = FreezeFrame.defaultHold,
         stillName: String, frameRate: Int) {
        self.timeline = timeline
        self.clip = clip
        self.time = time
        self.hold = hold
        self.stillName = stillName
        self.frameRate = frameRate
        self.split = SplitClipCommand(timeline: timeline, clip: clip, globalSplitTime: time, frameRate: frameRate)
    }
    
    var description: String { "Freeze frame: \(clip.clipName)" }
    
    func execute() {
        guard !done, FreezeFrame.canFreeze(clip, at: time), timeline.tracks.indices.contains(clip.trackIndex) else { return }
        let look = clip.keyframes.resolved(clip: clip, at: time)     // the look at that moment (keyframes, crop and all)
        let blend = clip.blendMode, grade = clip.colorGrade?.frozen(at: Double(time - clip.startTime))
        split.execute()
        let track = timeline.tracks[clip.trackIndex]
        // Everything from the cut on (the right half and what follows) moves later by the hold.
        moved = track.clips.filter { $0.id != clip.id && $0.startTime >= time - 0.0005 }.map { (clip: $0, from: $0.startTime) }
        for entry in moved { entry.clip.startTime += hold }
        let frozen = EditingView.Clip(clipName: stillName, startTime: time, duration: hold, trackIndex: clip.trackIndex,
                                      type: .image, isClipHasAudio: false, width: clip.width, height: clip.height)
        frozen.mediaWidth = clip.mediaWidth
        frozen.mediaHeight = clip.mediaHeight
        frozen.videoProperties = look
        frozen.videoProperties.valueSpeed = 1
        frozen.blendMode = blend
        frozen.colorGrade = grade
        let at = (track.clips.firstIndex(where: { $0.id == clip.id }) ?? track.clips.count - 1) + 1
        track.clips.insert(frozen, at: min(at, track.clips.count))
        still = frozen
        done = true
        timeline.recalculateDuration()
    }
    
    func undo() {
        guard done else { return }
        if let still, timeline.tracks.indices.contains(clip.trackIndex) { timeline.tracks[clip.trackIndex].removeClip(still) }
        for entry in moved { entry.clip.startTime = entry.from }
        moved = []
        still = nil
        split.undo()
        done = false
        timeline.recalculateDuration()
    }
}
