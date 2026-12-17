import CoreImage
import Foundation
import ImageIO

/// An animated picture (GIF, animated PNG, animated WebP) played as an image clip: the frame for a time, looping.
/// ImageIO reads every format it knows, so any animated format the system can open animates; a file with one frame is not
/// handled here and keeps taking the still-image path. Frames are decoded on demand and kept in a small cache.
enum AnimatedStills {
    private final class Animation {
        let source: CGImageSource
        let count: Int
        /// Seconds at which frame i starts; `total` is one loop.
        let starts: [Double]
        let total: Double
        init?(url: URL) {
            guard let source = CGImageSourceCreateWithURL(url as CFURL, nil) else { return nil }
            let count = CGImageSourceGetCount(source)
            guard count > 1 else { return nil }
            var starts: [Double] = []
            var t = 0.0
            for i in 0..<count {
                starts.append(t)
                t += Animation.delay(source, i)
            }
            self.source = source
            self.count = count
            self.starts = starts
            self.total = max(t, 0.04)
        }
        static func delay(_ source: CGImageSource, _ index: Int) -> Double {
            guard let props = CGImageSourceCopyPropertiesAtIndex(source, index, nil) as? [CFString: Any] else { return 0.1 }
            let dictionaries: [CFString] = [kCGImagePropertyGIFDictionary, kCGImagePropertyPNGDictionary, kCGImagePropertyWebPDictionary]
            for key in dictionaries {
                guard let d = props[key] as? [CFString: Any] else { continue }
                let unclamped: [CFString] = [kCGImagePropertyGIFUnclampedDelayTime, kCGImagePropertyAPNGUnclampedDelayTime, kCGImagePropertyWebPUnclampedDelayTime]
                let clamped: [CFString] = [kCGImagePropertyGIFDelayTime, kCGImagePropertyAPNGDelayTime, kCGImagePropertyWebPDelayTime]
                for k in unclamped + clamped {
                    if let v = d[k] as? Double, v > 0.005 { return v }
                }
            }
            return 0.1
        }
        func index(at seconds: Double) -> Int {
            let t = seconds.truncatingRemainder(dividingBy: total)
            var lo = 0, hi = count - 1
            while lo < hi {                     // last start <= t
                let mid = (lo + hi + 1) / 2
                if starts[mid] <= t { lo = mid } else { hi = mid - 1 }
            }
            return lo
        }
    }

    private static let lock = NSLock()
    private static var animations: [String: Animation?] = [:]
    private static let frames: NSCache<NSString, CIImage> = {
        let cache = NSCache<NSString, CIImage>()
        cache.totalCostLimit = 192 * 1024 * 1024
        return cache
    }()

    private static func animation(for url: URL) -> Animation? {
        lock.lock(); defer { lock.unlock() }
        if let known = animations[url.path] { return known }
        let made = Animation(url: url)
        animations[url.path] = .some(made)
        return made
    }

    /// True when the file has more than one frame.
    static func isAnimated(_ url: URL) -> Bool { animation(for: url) != nil }

    /// The frame to show `seconds` into the clip (looping), upright and moved to the origin, or nil for a still picture.
    static func frame(_ url: URL, at seconds: Double, maxSide: CGFloat) -> CIImage? {
        guard let anim = animation(for: url) else { return nil }
        let index = anim.index(at: max(0, seconds))
        let key = "\(url.path)#\(index)" as NSString
        if let hit = frames.object(forKey: key) { return hit }
        guard let cg = CGImageSourceCreateImageAtIndex(anim.source, index, [kCGImageSourceShouldCacheImmediately: true] as CFDictionary) else { return nil }
        var picture = CIImage(cgImage: cg)
        let side = max(picture.extent.width, picture.extent.height)
        if side > maxSide {
            let k = maxSide / side
            picture = picture.transformed(by: CGAffineTransform(scaleX: k, y: k))
        }
        picture = picture.transformed(by: CGAffineTransform(translationX: -picture.extent.minX, y: -picture.extent.minY))
        frames.setObject(picture, forKey: key, cost: Int(picture.extent.width * picture.extent.height * 4))
        return picture
    }
}
