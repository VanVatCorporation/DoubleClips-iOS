import SwiftUI
import CoreImage
import UIKit

// MARK: - Looping tiles of the In / Out animations and of the text animations' In, Out and Loop
//
// Drawn by the code that draws the clips (ClipCompositor), so a tile shows what the clip will do: reveals, 3D turns, blur and light
// included, on a picture that fills the tile. A loop's frames are made once, off the main thread, when the tile comes on screen,
// and kept in a cache that gives way under memory pressure.

enum StyleLoops {
    enum Kind: String { case animation, textIn, textOut, textLoop }
    
    static let framesPerSecond: Double = 20
    private static let pixels: CGFloat = 132
    private static let restSeconds: Float = 0.5
    
    final class Frames { let images: [UIImage]; init(_ images: [UIImage]) { self.images = images } }
    private static let cache: NSCache<NSString, Frames> = {
        let c = NSCache<NSString, Frames>()
        c.countLimit = 60
        return c
    }()
    private static let queue = DispatchQueue(label: "com.vanvatcorporation.doubleclips.styleloops", qos: .userInitiated)
    // Used from `queue` only.
    private static let context = CIContext(options: [.cacheIntermediates: false])
    private static let compositor = EditingView.ClipCompositor()
    
    static func cached(_ kind: Kind, _ id: String) -> Frames? { cache.object(forKey: "\(kind.rawValue)|\(id)" as NSString) }
    
    /// The frames of a loop, or nil when the style is unknown or the tile left the screen first.
    static func load(_ kind: Kind, _ id: String) async -> Frames? {
        if let hit = cached(kind, id) { return hit }
        let cancelled = Flag()
        return await withTaskCancellationHandler {
            await withCheckedContinuation { done in
                queue.async {
                    if let hit = cached(kind, id) { done.resume(returning: hit); return }
                    let made = cancelled.isSet ? nil : render(kind, id, cancelled)
                    if let made { cache.setObject(made, forKey: "\(kind.rawValue)|\(id)" as NSString) }
                    done.resume(returning: made)
                }
            }
        } onCancel: { cancelled.set() }
    }
    
    private final class Flag: @unchecked Sendable {
        private let lock = NSLock()
        private var value = false
        var isSet: Bool { lock.lock(); defer { lock.unlock() }; return value }
        func set() { lock.lock(); value = true; lock.unlock() }
    }
    
    private static func render(_ kind: Kind, _ id: String, _ cancelled: Flag) -> Frames? {
        let frame: (Float) -> CIImage?
        let seconds: Float
        let canvas = CGRect(x: 0, y: 0, width: EffectPreview.side, height: EffectPreview.side)
        switch kind {
        case .animation:
            if id == "none" { return image(EffectPreview.testCard, canvas).map { Frames([$0]) } }
            guard let animation = ClipAnimationLoader.get(id) else { return nil }
            // Its own default duration, what a clip gets when it is picked: the tile plays at the speed the clip will.
            let animationSeconds = max(0.1, animation.defaultDuration)
            seconds = animationSeconds + restSeconds
            let black = CIImage(color: .black).cropped(to: canvas)
            frame = { t in
                // An In plays and then rests on the picture; an Out starts from the picture at rest.
                let p = animation.direction == .in ? t / animationSeconds : (t - restSeconds) / animationSeconds
                let look = p < 0 || p > 1 ? ClipAnimationFrame.neutral : animation.evaluate(p)
                return EditingView.ClipCompositor.looked(EffectPreview.testCard, anim: look, canvas: canvas).composited(over: black)
            }
        case .textIn, .textOut, .textLoop:
            let part: ClipAnimation.Direction = kind == .textIn ? .in : kind == .textOut ? .out : .loop
            let animation = SharedPackage.textAnimation(id)
            let length = animation?.defaultSeconds(part) ?? 1
            // A loop's tile is one period, so it joins up; an In plays and then rests, an Out starts from the text at rest.
            seconds = part == .loop ? length : length + restSeconds
            let unit = animation?.unit
            let sample = unit == "line" ? "Text\nText" : unit == "word" ? "Te xt" : "Text"
            let size: CGFloat = unit == "line" ? 0.3 : unit == "word" ? 0.32 : 0.38
            let spec = EditingView.TextSpec(text: sample, fontSize: canvas.width * size, style: EditingView.TextStyle(),
                                            canvasWidth: canvas.width)
            var layer = EditingView.RenderLayer(kind: .text(spec), clipID: UUID(), startTime: 0, width: canvas.width, height: canvas.height,
                                                baseProperties: EditingView.VideoProperties(), keyframes: EditingView.AnimatedProperty(),
                                                duration: part == .loop ? length * 2 : seconds)
            if animation != nil { layer.textAnimations[part] = .init(type: id, duration: length) }
            else if id != "none" { return nil }
            if id == "none" { return image(compositor.picture(of: [.layer(layer)], request: nil, canvas: canvas.size, time: 0, stretchToFull: false), canvas).map { Frames([$0]) } }
            frame = { t in
                compositor.picture(of: [.layer(layer)], request: nil, canvas: canvas.size, time: t, stretchToFull: false)
            }
        }
        var images: [UIImage] = []
        let count = Int((Double(seconds) * framesPerSecond).rounded())
        for i in 0..<count {
            if cancelled.isSet { return nil }
            let made: UIImage? = autoreleasepool { frame(Float(Double(i) / framesPerSecond)).flatMap { image($0, canvas) } }
            guard let made else { return nil }
            images.append(made)
        }
        return Frames(images)
    }
    
    private static func image(_ picture: CIImage, _ canvas: CGRect) -> UIImage? {
        let s = pixels / canvas.width
        let small = picture.transformed(by: CGAffineTransform(scaleX: s, y: s))
        return context.createCGImage(small, from: CGRect(x: 0, y: 0, width: pixels, height: pixels)).map { UIImage(cgImage: $0) }
    }
}

struct StyleLoopTile: View {
    let kind: StyleLoops.Kind
    let id: String
    @State private var frames: StyleLoops.Frames?
    
    var body: some View {
        ZStack {
            Color(hex: "#26262B")
            if let images = (frames ?? StyleLoops.cached(kind, id))?.images, !images.isEmpty {
                TimelineView(.animation(minimumInterval: 1 / StyleLoops.framesPerSecond, paused: images.count < 2)) { context in
                    let step = Int(context.date.timeIntervalSinceReferenceDate * StyleLoops.framesPerSecond)
                    Image(uiImage: images[step % images.count]).resizable().scaledToFill()
                }
            }
        }
        .task(id: id) { frames = await StyleLoops.load(kind, id) }
    }
}

extension PackageTextAnimation {
    /// The length a clip gets when this is picked (a loop's is one period): letters one after another need longer than one block.
    func defaultSeconds(_ d: ClipAnimation.Direction) -> Float {
        let own = part(d)?.defaultDuration ?? 1
        return d == .loop || unit == "none" ? max(0.1, own) : max(own, Constants.TEXT_UNIT_DEFAULT_WINDOW_SECONDS)
    }
}
