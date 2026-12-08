import SwiftUI
import CoreImage
import Vision

// MARK: - Remove Background (the clip's "Background" panel)
//
// The cut-out is Apple's own subject lifting (Vision, iOS 17): the same thing "Lift subject from background" does in Photos. It
// works for people, animals and objects, runs on the device (the Neural Engine), and ships no model with the app. (Android and
// Desktop run the open source silueta model with ONNX Runtime instead, since they have no such built-in.)
//
// It is drawn live, in the compositor (EditingView+Compositor.swift calls `SubjectCutout.cutStill` / `cutFrame` on the clip's own
// picture, before its chroma keys, colour grade, masks and transform): there is nothing to generate or store but the brush strokes,
// so the switch works at once and the project file keeps the flag (`removeBackground`) and the three Edge numbers, exactly as on
// the other two platforms. A still picture is cut once and its mask remembered; a video frame is cut at most `videoFPS` times a
// second (the mask of the frame before is reused in between), and the model looks at a copy no larger than `workEdge`, with the
// mask enlarged to the picture afterwards, which keeps playback light. Where Vision finds no subject (or the device is older than
// iOS 17) the picture is shown as it is.
//
// The Edge controls and the brush are applied to the mask, in the order Desktop and Android use (EditingView+RemoveBackground
// there is MaskEdge): Edge (shrink / grow), Sharpness (a harder edge), Feather (a softer edge), then the brush strokes
// (EditingView+RemoveBackgroundBrush.swift): red erases, green keeps.

extension EditingView {
    
    /// Remove Background's Edge controls: feather 0...100, shift -100...100 (shrink / grow), sharpness 0...100.
    struct CutoutEdge: Equatable {
        var feather: Float = 0
        var shift: Float = 0
        var sharpness: Float = 0
        var isNeutral: Bool { feather <= 0 && shift == 0 && sharpness <= 0 }
        /// Same fractions of the picture's long side as MaskEdge on Desktop and Android.
        static let shiftMaxFraction: CGFloat = 0.015
        static let featherMaxFraction: CGFloat = 0.02
    }
    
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
        
        private struct Found { let mask: CIImage? }
        private static let lock = NSLock()
        private static var stillMasks: [String: Found] = [:]
        private static var frameMasks: [UUID: (bucket: Int, found: Found)] = [:]
        
        /// A still picture with its background transparent (the model runs once per file; the edge and strokes are applied every time).
        static func cutStill(_ image: CIImage, key: String, edge: CutoutEdge, strokes: CIImage?) -> CIImage {
            // Brush strokes mean the manual cut-out: no subject lifting, everything is kept except what the strokes erase
            if strokes != nil { return apply(nil, to: image, edge: edge, strokes: strokes) }
            lock.lock()
            let known = stillMasks[key]
            lock.unlock()
            let found: Found
            if let known {
                found = known
            } else {
                found = Found(mask: mask(for: image))
                lock.lock()
                stillMasks[key] = found
                lock.unlock()
            }
            return apply(found.mask, to: image, edge: edge, strokes: strokes)
        }
        
        /// One frame of a video clip with its background transparent. `localTime` is the time inside the clip, in seconds.
        static func cutFrame(_ image: CIImage, clipID: UUID, localTime: Float, edge: CutoutEdge, strokes: CIImage?) -> CIImage {
            if strokes != nil { return apply(nil, to: image, edge: edge, strokes: strokes) } // manual: the brush alone, no model
            let bucket = Int((max(0, localTime) * videoFPS).rounded(.down))
            lock.lock()
            let known = frameMasks[clipID]
            lock.unlock()
            let found: Found
            if let known, known.bucket == bucket {
                found = known.found
            } else {
                found = Found(mask: mask(for: image))
                lock.lock()
                frameMasks[clipID] = (bucket, found)
                lock.unlock()
            }
            return apply(found.mask, to: image, edge: edge, strokes: strokes)
        }
        
        /// The mask finished (edge, strokes) and laid over the picture.
        private static func apply(_ rawMask: CIImage?, to image: CIImage, edge: CutoutEdge, strokes: CIImage?) -> CIImage {
            let extent = image.extent
            // No subject found: the picture stays whole, unless the brush says what to keep / erase (then start from "keep everything")
            let mask = rawMask ?? (strokes == nil ? nil : CIImage(color: .white).cropped(to: extent))
            guard var current = mask else { return image }
            let longSide = max(extent.width, extent.height)
            
            if edge.shift != 0 {
                let radius = max(1, abs(CGFloat(edge.shift)) / 100 * CutoutEdge.shiftMaxFraction * longSide)
                let name = edge.shift > 0 ? "CIMorphologyMaximum" : "CIMorphologyMinimum"
                current = current.clampedToExtent().applyingFilter(name, parameters: [kCIInputRadiusKey: radius]).cropped(to: extent)
            }
            if edge.sharpness > 0 {
                let k = CGFloat(1 + edge.sharpness / 100 * 9)
                let bias = 0.5 - 0.5 * k
                current = current.applyingFilter("CIColorMatrix", parameters: [
                    "inputRVector": CIVector(x: k, y: 0, z: 0, w: 0),
                    "inputGVector": CIVector(x: 0, y: k, z: 0, w: 0),
                    "inputBVector": CIVector(x: 0, y: 0, z: k, w: 0),
                    "inputAVector": CIVector(x: 0, y: 0, z: 0, w: 1),
                    "inputBiasVector": CIVector(x: bias, y: bias, z: bias, w: 0)
                ]).applyingFilter("CIColorClamp", parameters: [
                    "inputMinComponents": CIVector(x: 0, y: 0, z: 0, w: 0),
                    "inputMaxComponents": CIVector(x: 1, y: 1, z: 1, w: 1)
                ])
            }
            if edge.feather > 0 {
                // two box passes of radius r on Desktop / Android are about a gaussian of sigma r * 0.8
                let radius = max(1, CGFloat(edge.feather) / 100 * CutoutEdge.featherMaxFraction * longSide)
                current = current.clampedToExtent().applyingFilter("CIGaussianBlur", parameters: [kCIInputRadiusKey: radius * 0.8]).cropped(to: extent)
            }
            if let strokes {
                let fitted = strokes.transformed(by: CGAffineTransform(scaleX: extent.width / strokes.extent.width,
                                                                     y: extent.height / strokes.extent.height))
                    .transformed(by: CGAffineTransform(translationX: extent.minX, y: extent.minY))
                // the strokes are pure red (erase) / pure green (keep), their alpha the strength: premultiplied, so R / G ARE the strengths
                let erase = fitted.applyingFilter("CIColorMatrix", parameters: [
                    "inputRVector": CIVector(x: 1, y: 0, z: 0, w: 0), "inputGVector": CIVector(x: 1, y: 0, z: 0, w: 0),
                    "inputBVector": CIVector(x: 1, y: 0, z: 0, w: 0), "inputAVector": CIVector(x: 0, y: 0, z: 0, w: 0),
                    "inputBiasVector": CIVector(x: 0, y: 0, z: 0, w: 1)]).cropped(to: extent)
                let keep = fitted.applyingFilter("CIColorMatrix", parameters: [
                    "inputRVector": CIVector(x: 0, y: 1, z: 0, w: 0), "inputGVector": CIVector(x: 0, y: 1, z: 0, w: 0),
                    "inputBVector": CIVector(x: 0, y: 1, z: 0, w: 0), "inputAVector": CIVector(x: 0, y: 0, z: 0, w: 0),
                    "inputBiasVector": CIVector(x: 0, y: 0, z: 0, w: 1)]).cropped(to: extent)
                let notErased = erase.applyingFilter("CIColorInvert")
                // mask * (1 - erase), then keep over it:  a + b (1 - a)  is the screen blend
                current = current.applyingFilter("CIMultiplyCompositing", parameters: [kCIInputBackgroundImageKey: notErased])
                    .applyingFilter("CIScreenBlendMode", parameters: [kCIInputBackgroundImageKey: keep])
            }
            let clear = CIImage(color: .clear).cropped(to: extent)
            return image.applyingFilter("CIBlendWithMask", parameters: [kCIInputBackgroundImageKey: clear,
                                                                       kCIInputMaskImageKey: current])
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
