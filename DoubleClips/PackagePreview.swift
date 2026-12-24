import SwiftUI
import Combine
import CoreImage
import UIKit

// MARK: - The preview in the package editor (desktop: PackagePreviewPane, Android: PackagePreviewView)
//
// The selected item plays on stand-in clips through the compositor's own drawing code (ClipCompositor.picture), so what is seen here
// is what the package does once installed: an animation moves a picture, a transition goes from picture A to B, an effect lies over a
// picture, a text animation plays on a line of text. The item is put in the registries under an id no file can have ("~draft");
// nothing is installed and no picker lists it.

struct PackageDraftScene {
    let entries: [(range: Range<Float>, entries: [EditingView.RenderEntry])]
    let seconds: Float

    static let canvas = CGSize(width: 640, height: 360)

    /// Reads the editor's text (applied or not) as an item of `section` with the same parser an installed package goes through.
    /// Throws its message. The draft's other animations can be referred to.
    static func load(draft: String, section: String, itemText: String) throws -> PackageDraftScene {
        ClipAnimationStore.loadAll()
        switch section {
        case "animations":
            let a = try ClipAnimationLoader.parse(itemText, source: "", extraBases: animations(of: draft), expectedDirection: nil)
            let slot = ClipAnimationLoader.putDraft(a), length = limited(Float(a.defaultDuration))
            if a.direction == .loop {       // a loop alone is shown on a line of text, as a whole
                let sample = PackageTextAnimation(id: "loop", name: "", author: nil, colorHex: nil, outlineColorHex: nil, outlineWidth: -1,
                                                  unit: "none", stagger: 0, order: "forward", inId: nil, outId: nil, loopId: slot)
                return textScene(sample, in: nil, out: nil, loop: .init(type: slot, duration: length))
            }
            var layer = image("scene", start: 0, length: length + 0.9)
            if a.direction == .in { layer.inAnimation = .init(type: slot, duration: length) }
            else { layer.outAnimation = .init(type: slot, duration: length) }
            return PackageDraftScene(entries: [(0..<layer.duration, [.layer(layer)])], seconds: layer.duration)
        case "effects":
            EffectStyleLoader.putDraft(try EffectStyleLoader.parse(itemText, source: ""))
            let length: Float = 3
            var effect = image("scene", start: 0, length: length)
            effect.kind = .effect(style: EffectStyleLoader.draftID, intensity: 1)
            return PackageDraftScene(entries: [(0..<length, [.layer(image("scene", start: 0, length: length)), .layer(effect)])], seconds: length)
        case "transitions":
            let t = try TransitionStyleLoader.parse(itemText, source: "")
            TransitionStyleLoader.putDraft(t)
            let d = limited(Float(t.defaultDuration)), rest: Float = 0.6
            let a = image("A", start: 0, length: rest + d), b = image("B", start: rest, length: d + rest)
            let blend = EditingView.RenderTransition(from: a, to: b, style: TransitionStyleLoader.draftID, start: rest, duration: d)
            return PackageDraftScene(entries: [(0..<rest, [.layer(a)]), (rest..<(rest + d), [.transition(blend)]),
                                               ((rest + d)..<(rest + d + rest), [.layer(b)])], seconds: rest + d + rest)
        default:
            let mine = animations(of: draft)
            let t = try SharedPackage.parseText(try ClipAnimationLoader.parseObject(itemText), "$", mine)
            func slot(_ id: String?) -> EditingView.AnimationClip? {
                guard let id, let a = mine[id] ?? ClipAnimationLoader.get(id) else { return nil }
                return .init(type: ClipAnimationLoader.putDraft(a), duration: 0.5)
            }
            return textScene(t, in: slot(t.inId), out: slot(t.outId), loop: slot(t.loopId))
        }
    }

    /// A line of text with the text animation's look, its parts registered under `slots`.
    private static func textScene(_ t: PackageTextAnimation, in inSlot: EditingView.AnimationClip?, out outSlot: EditingView.AnimationClip?,
                                  loop loopSlot: EditingView.AnimationClip?) -> PackageDraftScene {
        var style = EditingView.TextStyle()
        TextStyleCatalog.preset(from: t).merge(into: &style)
        let spec = EditingView.TextSpec(text: L("Your text here"), fontSize: 64, style: style, canvasWidth: canvas.width)
        let seconds: Float = loopSlot == nil ? 2.4 : 4
        var layer = image("", start: 0, length: seconds)
        layer.kind = .text(spec)
        let shown = PackageTextAnimation(id: SharedPackage.draftTextID, name: t.name, author: nil, colorHex: nil, outlineColorHex: nil, outlineWidth: -1,
                                         unit: t.unit, stagger: t.stagger, order: t.order, echoes: t.echoes, echoGap: t.echoGap, echoFade: t.echoFade, inId: inSlot?.type, outId: outSlot?.type, loopId: loopSlot?.type)
        SharedPackage.putDraft(shown)
        func part(_ s: EditingView.AnimationClip?) -> EditingView.AnimationClip? { s.map { .init(type: SharedPackage.draftTextID, duration: $0.duration) } }
        layer.textAnimations = .init(entrance: part(inSlot), exit: part(outSlot), loop: part(loopSlot))
        return PackageDraftScene(entries: [(0..<seconds, [.layer(layer)])], seconds: seconds)
    }

    private static func limited(_ s: Float) -> Float { min(max(s, 0.2), 5) }

    /// The draft's animations by id; one that isn't valid (yet) is simply not there ("Check" reports it).
    private static func animations(of draft: String) -> [String: ClipAnimation] {
        var mine: [String: ClipAnimation] = [:]
        guard let top = try? SharedPackage.parseTop(draft), let list = try? SharedPackage.section(top, "animations") else { return mine }
        for item in list {
            if let text = try? SharedPackage.write(item),
               let a = try? ClipAnimationLoader.parse(text, source: "", extraBases: mine, expectedDirection: nil) { mine[a.id] = a }
        }
        return mine
    }

    private static func image(_ name: String, start: Float, length: Float) -> EditingView.RenderLayer {
        EditingView.RenderLayer(kind: .image(name.isEmpty ? URL(fileURLWithPath: "/") : StandIn.url(name)), clipID: UUID(), startTime: start,
                                width: canvas.width, height: canvas.height, baseProperties: EditingView.VideoProperties(),
                                keyframes: EditingView.AnimatedProperty(), duration: length)
    }

    // MARK: The stand-in pictures (made once, kept in the temporary folder)

    private enum StandIn {
        static func url(_ name: String) -> URL {
            let url = FileManager.default.temporaryDirectory.appendingPathComponent("package-preview-\(name).png")
            if !FileManager.default.fileExists(atPath: url.path) { try? make(name).pngData()?.write(to: url, options: .atomic) }
            return url
        }

        private static func make(_ name: String) -> UIImage {
            let format = UIGraphicsImageRendererFormat()
            format.scale = 1
            format.opaque = true
            let w = canvas.width, h = canvas.height
            return UIGraphicsImageRenderer(size: canvas, format: format).image { ctx in
                let cg = ctx.cgContext
                func gradient(_ from: UIColor, _ to: UIColor, end: CGPoint) {
                    if let g = CGGradient(colorsSpace: CGColorSpaceCreateDeviceRGB(), colors: [from.cgColor, to.cgColor] as CFArray, locations: [0, 1]) {
                        cg.drawLinearGradient(g, start: .zero, end: end, options: [])
                    }
                }
                func color(_ hex: Int) -> UIColor {
                    UIColor(red: CGFloat(hex >> 16 & 255) / 255, green: CGFloat(hex >> 8 & 255) / 255, blue: CGFloat(hex & 255) / 255, alpha: 1)
                }
                if name == "scene" {
                    // Sky, sun, hills and stripes: colour, edges and shapes for every kind of filter to act on.
                    gradient(color(0x2D7DD2), color(0xFFB45A), end: CGPoint(x: 0, y: h))
                    color(0xFFF3B0).setFill(); cg.fillEllipse(in: CGRect(x: w * 0.66, y: h * 0.16, width: h * 0.28, height: h * 0.28))
                    color(0x1F5F3A).setFill(); cg.fillEllipse(in: CGRect(x: -w * 0.15, y: h * 0.6, width: w * 0.85, height: h * 0.9))
                    color(0x143D27).setFill(); cg.fillEllipse(in: CGRect(x: w * 0.3, y: h * 0.68, width: w * 0.95, height: h * 0.9))
                    UIColor.white.withAlphaComponent(0.8).setFill()
                    for i in 1...3 { cg.fill(CGRect(x: w * 0.07 * CGFloat(i), y: h * 0.1, width: 7, height: h * 0.24)) }
                    return
                }
                if name == "A" { gradient(color(0x2E6BFF), color(0x00C2A8), end: CGPoint(x: w, y: h)) }
                else { gradient(color(0xFF8C1A), color(0xF2338C), end: CGPoint(x: w, y: h)) }
                let attributes: [NSAttributedString.Key: Any] = [.font: UIFont.systemFont(ofSize: 200, weight: .heavy),
                                                                 .foregroundColor: UIColor.white.withAlphaComponent(0.92)]
                let box = (name as NSString).size(withAttributes: attributes)
                (name as NSString).draw(at: CGPoint(x: (w - box.width) / 2, y: (h - box.height) / 2), withAttributes: attributes)
            }
        }
    }
}

/// Draws a scene's frames off the main thread, newest request first.
@MainActor
final class PackagePreviewModel: ObservableObject {
    @Published var image: UIImage?
    @Published var position: Double = 0          // 0 ... 1 of the loop
    @Published var playing = true
    private(set) var scene: PackageDraftScene?
    private var busy = false, again = false
    private var last: Date?

    // Used from `queue` only.
    private nonisolated(unsafe) let compositor = EditingView.ClipCompositor()
    private nonisolated(unsafe) let context = CIContext(options: [.cacheIntermediates: false])
    private nonisolated let queue = DispatchQueue(label: "com.vanvatcorporation.doubleclips.packagepreview", qos: .userInitiated)

    func show(_ scene: PackageDraftScene?) {
        self.scene = scene
        if scene == nil { image = nil } else { draw() }
    }

    func tick(_ now: Date) {
        defer { last = now }
        guard playing, let scene, let last else { return }
        position = (position + min(now.timeIntervalSince(last), 0.1) / Double(scene.seconds)).truncatingRemainder(dividingBy: 1)
        draw()
    }

    func draw() {
        guard let scene else { return }
        if busy { again = true; return }
        busy = true
        let t = min(Float(position) * scene.seconds, scene.seconds - 0.001)
        let entries = (scene.entries.first { $0.range.contains(t) } ?? scene.entries.last)?.entries ?? []
        queue.async { [weak self] in
            guard let self else { return }
            let made: UIImage? = autoreleasepool {
                let canvas = PackageDraftScene.canvas
                let picture = self.compositor.picture(of: entries, request: nil, canvas: canvas, time: t, stretchToFull: false)
                return self.context.createCGImage(picture, from: CGRect(origin: .zero, size: canvas)).map { UIImage(cgImage: $0) }
            }
            DispatchQueue.main.async {
                self.busy = false
                if self.scene != nil, let made { self.image = made }
                if self.again { self.again = false; self.draw() }
            }
        }
    }
}

struct PackagePreviewView: View {
    @ObservedObject var model: PackagePreviewModel
    private let clock = Timer.publish(every: 1 / 30, on: .main, in: .common).autoconnect()

    var body: some View {
        VStack(spacing: 4) {
            ZStack {
                Color(hex: "#121214")
                if let image = model.image { Image(uiImage: image).resizable().scaledToFit() }
                else { Text("Add an item to see it here.").font(.footnote).foregroundColor(.white.opacity(0.75)) }
            }
            .aspectRatio(16 / 9, contentMode: .fit)
            .frame(maxHeight: 180)
            .clipShape(RoundedRectangle(cornerRadius: 10))
            HStack(spacing: 10) {
                Button { model.playing.toggle() } label: {
                    Image(systemName: model.playing ? "pause.fill" : "play.fill").frame(width: 32, height: 32)
                }
                .accessibilityLabel(model.playing ? L("Pause") : L("Play"))
                Slider(value: Binding(get: { model.position }, set: { model.playing = false; model.position = min($0, 0.9999); model.draw() }), in: 0...1)
                    .accessibilityLabel(L("Position"))
            }
        }
        .onReceive(clock) { model.tick($0) }
    }
}
