import Foundation

// MARK: - The file an export ends in (Android / Desktop: ExportFormat.java)
//
// AVAssetWriter writes .mp4, .mov, .m4a and .wav itself. For the others it renders one of those first and FFmpeg does the last step:
// another container without encoding the picture again, a GIF, or an MP3. The audio formats never draw a picture.
// Saved in project.settings under the keys Android and Desktop use (`exportFormat`, `exportGifSize`).

enum ExportFormat: String, CaseIterable, Identifiable {
    case mp4, mov, mkv, avi, gif, mp3, m4a, wav
    
    var id: String { rawValue }
    var ext: String { rawValue }
    
    /// The format saved in a project; MP4 for a project without one, or with one this build can't write.
    static func of(_ saved: String?) -> ExportFormat {
        guard let saved, let format = ExportFormat(rawValue: saved.lowercased()), format.isAvailable else { return .mp4 }
        return format
    }
    
    static var available: [ExportFormat] { allCases.filter { $0.isAvailable } }
    
    private var isAvailable: Bool {
        switch self {
        case .mp4, .mov, .m4a, .wav: return true
        case .mkv, .avi, .gif:       return FFmpegBackend.isAvailable
        case .mp3:                   return FFmpegBackend.canWriteMP3       // only an FFmpeg built with LAME
        }
    }
    
    var label: String {
        switch self {
        case .mp4: return "MP4 · H.264 + AAC"
        case .mov: return "MOV · H.264 + AAC"
        case .mkv: return "MKV · H.264 + AAC"
        case .avi: return FFmpegBackend.canWriteMP3 ? "AVI · H.264 + MP3" : "AVI · H.264 + PCM"   // players don't expect AAC in an .avi
        case .gif: return "GIF"
        case .mp3: return "MP3"
        case .m4a: return "M4A · AAC"
        case .wav: return "WAV"
        }
    }
    
    /// Only the sound: nothing is rendered.
    var isAudioOnly: Bool { self == .mp3 || self == .m4a || self == .wav }
    var isGif: Bool { self == .gif }
    /// An H.264 picture in a container.
    var isVideo: Bool { !isAudioOnly && !isGif }
    /// The Photos library takes it; the others go to Files or another app.
    var fitsPhotos: Bool { self == .mp4 || self == .mov || self == .gif }
    
    /// What AVAssetWriter makes: the file itself, or what FFmpeg turns into it.
    var rendered: ExportFormat {
        switch self {
        case .mkv, .avi, .gif: return .mp4
        case .mp3:             return .wav
        default:               return self
        }
    }
    var needsFFmpeg: Bool { rendered != self }
    
    // MARK: The last step
    
    /// FFmpeg commands that turn the rendered file into this format, in order. `work` is a folder for what they leave behind.
    func finishCommands(from source: URL, to output: URL, work: URL, gifSize: GifSize, width: Int, height: Int, fps: Int) -> [String] {
        let src = FFmpegBackend.quote(source.path), out = FFmpegBackend.quote(output.path)
        switch self {
        case .mkv: return ["-y -i \(src) -map 0:v:0 -map 0:a:0? -c copy \(out)"]
        case .avi:
            let sound = FFmpegBackend.canWriteMP3 ? "-c:a libmp3lame -b:a 192k" : "-c:a pcm_s16le"
            // -r: without it the file says the source's clock is its frame rate, and fills up with empty frames.
            return ["-y -i \(src) -map 0:v:0 -map 0:a:0? -c:v copy \(sound) -r \(fps) -bsf:v h264_mp4toannexb -tag:v H264 \(out)"]
        case .mp3: return ["-y -i \(src) -vn -c:a libmp3lame -b:a 192k \(out)"]
        case .gif:
            // 256 colors, picked from the whole video first. Two commands: one with a split would keep every frame in memory.
            let palette = FFmpegBackend.quote(work.appendingPathComponent("palette.png").path)
            let filter = gifSize.filter(width: width, height: height, fps: fps)
            return ["-y -i \(src) -an -vf \"\(filter),palettegen=stats_mode=diff\" -frames:v 1 -update 1 \(palette)",
                    "-y -i \(src) -i \(palette) -an -filter_complex \"[0:v]\(filter)[v];[v][1:v]paletteuse=dither=bayer:bayer_scale=4:diff_mode=rectangle\" -loop 0 \(out)"]
        default: return []
        }
    }
    
    /// How big a GIF gets. The number is the picture's short side; a smaller project keeps its own size.
    enum GifSize: String, CaseIterable, Identifiable {
        case small, medium, large, full
        var id: String { rawValue }
        
        static func of(_ saved: String?) -> GifSize { saved.flatMap(GifSize.init(rawValue:)) ?? .medium }
        
        private var limits: (side: Int, fps: Int) {
            switch self {
            case .small:  return (240, 10)
            case .medium: return (360, 15)
            case .large:  return (540, 20)
            case .full:   return (0, 25)
            }
        }
        var name: String {
            switch self {
            case .small:  return "Small"
            case .medium: return "Medium"
            case .large:  return "Large"
            case .full:   return "Full size"
            }
        }
        
        func size(width: Int, height: Int) -> (width: Int, height: Int) {
            let side = max(1, min(width, height))
            guard limits.side > 0, side > limits.side else { return (width, height) }
            let scale = Double(limits.side) / Double(side)
            return (max(1, Int((Double(width) * scale).rounded())), max(1, Int((Double(height) * scale).rounded())))
        }
        func fps(_ project: Int) -> Int { max(1, min(project, limits.fps)) }
        func describe(width: Int, height: Int, fps: Int) -> String {
            let s = size(width: width, height: height)
            return "\(s.width) × \(s.height), \(self.fps(fps)) fps"
        }
        fileprivate func filter(width: Int, height: Int, fps: Int) -> String {
            let s = size(width: width, height: height)
            return "fps=\(self.fps(fps)),scale=\(s.width):\(s.height):flags=lanczos"
        }
    }
    
    // MARK: Size
    
    /// The estimated size of the file; the containers add next to nothing to the video's own size.
    func estimatedBytes(plan: ExportPlan, gifSize: GifSize) -> Int64 {
        let seconds = max(0, plan.durationSeconds)
        switch self {
        case .mp3, .m4a: return Int64(Double(Constants.EXPORT_AUDIO_BITRATE) / 8 * seconds)
        case .wav:       return Int64(Constants.EXPORT_AUDIO_SAMPLE_RATE * 4 * seconds) + 44
        case .gif:
            let s = gifSize.size(width: plan.width, height: plan.height)
            return Int64(0.45 * Double(s.width * s.height * gifSize.fps(plan.frameRate)) * seconds)     // ordinary footage
        default:         return plan.estimatedBytes
        }
    }
}
