import Foundation
import AVFoundation
import CoreMedia
import CoreVideo

// MARK: - A real (black) video track for the parts of a timeline that have no media of their own
//
// A composition made only of pictures and text has nothing for AVPlayer / AVAssetReader to decode: the filler track the builder used
// (an empty edit) is not media, so the player never asked the compositor for a frame (a lone picture stayed black until a sound or a
// video was added) and the exporter had no video track to read from. In a mixed timeline, pictures or text after the last video / sound
// were cut off for the same reason. This gives such a timeline a track of real, black, 64 x 64
// frames. The compositor ignores their pixels; they only make AVFoundation produce frames at the project's frame rate.

enum BlankVideo {
    private static let lock = NSLock()
    private static let size = 64
    private static let fps: Int32 = 10
    private static let frames = 10                       // one second

    /// The one-second black clip in the temporary folder (made on first use). Nil when it can't be written.
    static func url() -> URL? {
        lock.lock()
        defer { lock.unlock() }
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("doubleclips-blank-v1.mp4")
        if FileManager.default.fileExists(atPath: url.path), AVURLAsset(url: url).duration.seconds > 0.9 { return url }
        try? FileManager.default.removeItem(at: url)

        guard let writer = try? AVAssetWriter(outputURL: url, fileType: .mp4) else { return nil }
        let input = AVAssetWriterInput(mediaType: .video, outputSettings: [
            AVVideoCodecKey: AVVideoCodecType.h264,
            AVVideoWidthKey: size,
            AVVideoHeightKey: size
        ])
        let adaptor = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: input, sourcePixelBufferAttributes: [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
            kCVPixelBufferWidthKey as String: size,
            kCVPixelBufferHeightKey as String: size
        ])
        guard writer.canAdd(input) else { return nil }
        writer.add(input)
        guard writer.startWriting() else { return nil }
        writer.startSession(atSourceTime: .zero)

        for i in 0..<frames {
            var waited = 0
            while !input.isReadyForMoreMediaData && waited < 2000 { Thread.sleep(forTimeInterval: 0.005); waited += 1 }
            guard let pool = adaptor.pixelBufferPool else { return nil }
            var buffer: CVPixelBuffer?
            CVPixelBufferPoolCreatePixelBuffer(nil, pool, &buffer)
            guard let pixels = buffer else { return nil }
            CVPixelBufferLockBaseAddress(pixels, [])
            if let base = CVPixelBufferGetBaseAddress(pixels) {
                memset(base, 0, CVPixelBufferGetBytesPerRow(pixels) * CVPixelBufferGetHeight(pixels))
            }
            CVPixelBufferUnlockBaseAddress(pixels, [])
            guard adaptor.append(pixels, withPresentationTime: CMTime(value: Int64(i), timescale: fps)) else { return nil }
        }
        input.markAsFinished()
        writer.endSession(atSourceTime: CMTime(value: Int64(frames), timescale: fps))
        let done = DispatchSemaphore(value: 0)
        writer.finishWriting { done.signal() }
        done.wait()
        return writer.status == .completed ? url : nil
    }

    /// Adds a video track of black frames that covers [start, end). False when the clip could not be made or read.
    @discardableResult
    static func addFiller(to composition: AVMutableComposition, from start: CMTime, to end: CMTime) -> Bool {
        guard let url = url() else { return false }
        let asset = AVURLAsset(url: url)
        guard let source = asset.tracks(withMediaType: .video).first,
              asset.duration.seconds > 0.1,
              let track = composition.addMutableTrack(withMediaType: .video, preferredTrackID: kCMPersistentTrackID_Invalid) else { return false }
        var at = start
        while CMTimeCompare(at, end) < 0 {
            let piece = CMTimeMinimum(asset.duration, CMTimeSubtract(end, at))
            do { try track.insertTimeRange(CMTimeRange(start: .zero, duration: piece), of: source, at: at) } catch { return false }
            at = CMTimeAdd(at, piece)
        }
        return true
    }
}
