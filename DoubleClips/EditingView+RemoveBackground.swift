import SwiftUI
import CoreImage
import Vision

// MARK: - Remove Background (the clip's "Background" panel)
//
// The cut-out is Apple's own subject lifting (Vision, iOS 17): the same thing "Lift subject from background" does in Photos. It
// works for people, animals and objects, runs on the device (the Neural Engine), and ships no model with the app. (Android and
// Desktop run the open source silueta model with ONNX Runtime instead, since they have no such built-in.)
//
// It is drawn live, in the compositor (EditingView+Compositor.swift calls `SubjectCutout.cut` on the clip's own picture, before its
// chroma keys, colour grade, masks and transform): there is nothing to generate or store, so the switch works at once and the
// project file keeps only the flag (`removeBackground`), exactly as on the other two platforms. A still picture is cut once and
// remembered; a video frame is cut at most `videoFPS` times a second (the mask of the frame before is reused in between), and
// the model looks at a copy no larger than `workEdge`, with the mask enlarged to the picture afterwards, which keeps playback light.
// Where Vision finds no subject (or the device is older than iOS 17) the picture is shown as it is.

extension EditingView {
    
    enum SubjectCutout {
        /// Masks of a video are worked out this many times a second at most.
        static let videoFPS: Float = 12
        /// The longest side of the copy the model looks at.
        static let workEdge: CGFloat = 640
        
        /// True where the cut-out can be drawn (iOS 17 or later).
        static var isAvailable: Bool {
            if #available(iOS 17.0, *) { return true }
            return false
        }
        
        private static let lock = NSLock()
        private static var stills: [String: CIImage] = [:]
        private static var lastMask: [UUID: (bucket: Int, mask: CIImage?)] = [:]
        
        /// A still picture with its background transparent (made once per file, then remembered).
        static func cutStill(_ image: CIImage, key: String) -> CIImage {
            lock.lock()
            if let hit = stills[key] { lock.unlock(); return hit }
            lock.unlock()
            let cut = apply(mask(for: image), to: image)
            lock.lock()
            stills[key] = cut
            lock.unlock()
            return cut
        }
        
        /// One frame of a video clip with its background transparent. `localTime` is the time inside the clip, in seconds.
        static func cutFrame(_ image: CIImage, clipID: UUID, localTime: Float) -> CIImage {
            let bucket = Int((max(0, localTime) * videoFPS).rounded(.down))
            lock.lock()
            let known = lastMask[clipID]
            lock.unlock()
            let mask: CIImage?
            if let known, known.bucket == bucket {
                mask = known.mask
            } else {
                mask = self.mask(for: image)
                lock.lock()
                lastMask[clipID] = (bucket, mask)
                lock.unlock()
            }
            return apply(mask, to: image)
        }
        
        private static func apply(_ mask: CIImage?, to image: CIImage) -> CIImage {
            guard let mask else { return image }
            let clear = CIImage(color: .clear).cropped(to: image.extent)
            return image.applyingFilter("CIBlendWithMask", parameters: [kCIInputBackgroundImageKey: clear,
                                                                       kCIInputMaskImageKey: mask])
        }
        
        /// The subject's mask at the picture's own size (white = keep), or nil when nothing stands out / not available.
        private static func mask(for image: CIImage) -> CIImage? {
            guard #available(iOS 17.0, *) else { return nil }
            let extent = image.extent
            guard extent.width > 1, extent.height > 1, extent.width.isFinite, extent.height.isFinite else { return nil }
            let k = min(1, workEdge / max(extent.width, extent.height))
            let small = image
                .transformed(by: CGAffineTransform(translationX: -extent.minX, y: -extent.minY))
                .transformed(by: CGAffineTransform(scaleX: k, y: k))
            let request = VNGenerateForegroundInstanceMaskRequest()
            let handler = VNImageRequestHandler(ciImage: small, options: [:])
            do {
                try handler.perform([request])
                guard let result = request.results?.first, !result.allInstances.isEmpty else { return nil }
                let buffer = try result.generateScaledMaskForImage(forInstances: result.allInstances, from: handler)
                let raw = CIImage(cvPixelBuffer: buffer)
                // back to the picture's own size and place
                return raw
                    .transformed(by: CGAffineTransform(scaleX: extent.width / raw.extent.width, y: extent.height / raw.extent.height))
                    .transformed(by: CGAffineTransform(translationX: extent.minX, y: extent.minY))
            } catch {
                return nil
            }
        }
    }
}
