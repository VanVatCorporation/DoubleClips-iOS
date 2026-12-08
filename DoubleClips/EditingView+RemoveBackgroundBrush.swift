import SwiftUI
import AVFoundation

// MARK: - Remove Background's brush
//
// The clip's own picture (the frame at the playhead, for a video) and the user paints over it: RED where the picture must go,
// GREEN where it must stay. The strokes are saved as a PNG in the project (<project>/Cutouts/<clip>_cutout_strokes.png, the same
// file Desktop and Android use: red / green, the alpha is the strength) and the compositor lays them over the cut-out mask on every
// frame, so for a video they hold for the whole clip: ideal for a still camera and a subject that doesn't move across the painted spots.

extension EditingView {
    
    enum CutoutStrokes {
        static func url(projectPath: String, clipName: String) -> URL {
            let base = (clipName as NSString).deletingPathExtension
            return URL(fileURLWithPath: projectPath).appendingPathComponent("Cutouts").appendingPathComponent("\(base)_cutout_strokes.png")
        }
        
        /// The saved strokes as a picture for the compositor, or nil when there are none.
        static func image(projectPath: String, clipName: String) -> CIImage? {
            let url = url(projectPath: projectPath, clipName: clipName)
            guard FileManager.default.fileExists(atPath: url.path) else { return nil }
            return CIImage(contentsOf: url)
        }
    }
    
    struct BrushStroke {
        var erase: Bool
        var size: CGFloat            // fraction of the picture's width
        var points: [CGPoint]        // fractions of the picture's width / height
    }
    
    struct BackgroundBrushSheet: View {
        let clip: Clip
        let projectPath: String
        /// Time inside the clip, in seconds (the frame that is painted on, for a video).
        let localTime: Float
        let onSaved: () -> Void
        @Environment(\.dismiss) private var dismiss
        
        @State private var picture: UIImage?
        @State private var saved: UIImage?
        @State private var strokes: [BrushStroke] = []
        @State private var erase = true
        @State private var size: Double = 0.06
        @State private var clearedSaved = false
        @State private var failed = false
        
        private static let saveEdge: CGFloat = 1024
        
        var body: some View {
            NavigationView {
                VStack(spacing: 10) {
                    Picker("", selection: $erase) {
                        Text(L("Erase (red)")).tag(true)
                        Text(L("Keep (green)")).tag(false)
                    }
                    .pickerStyle(.segmented)
                    HStack {
                        Text(L("Brush size")).font(.system(size: 12)).foregroundColor(.white.opacity(0.6))
                        Slider(value: $size, in: 0.01...0.25)
                    }
                    canvas
                    Text(L("Paint red where the picture must go and green where it must stay. For a video the strokes hold for every frame."))
                        .font(.system(size: 11)).foregroundColor(.white.opacity(0.5))
                    HStack {
                        Button(L("Undo")) { if !strokes.isEmpty { strokes.removeLast() } }
                        Button(L("Clear all")) { strokes.removeAll(); saved = nil; clearedSaved = true }
                        Spacer()
                    }
                    .font(.system(size: 14, weight: .semibold))
                }
                .padding(12)
                .background(Color.black.ignoresSafeArea())
                .navigationTitle(L("Brush"))
                .navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement: .cancellationAction) { Button(L("Cancel")) { dismiss() } }
                    ToolbarItem(placement: .confirmationAction) { Button(L("Apply")) { save() }.disabled(picture == nil) }
                }
            }
            .preferredColorScheme(.dark)
            .task { await load() }
        }
        
        private var canvas: some View {
            GeometryReader { geo in
                if let picture {
                    let fit = fitted(picture.size, in: geo.size)
                    ZStack(alignment: .topLeading) {
                        Image(uiImage: picture).resizable().frame(width: fit.width, height: fit.height)
                        if let saved {
                            Image(uiImage: saved).resizable().frame(width: fit.width, height: fit.height).opacity(0.55)
                        }
                        Canvas { context, canvasSize in
                            for stroke in strokes {
                                var path = Path()
                                for (index, p) in stroke.points.enumerated() {
                                    let point = CGPoint(x: p.x * canvasSize.width, y: p.y * canvasSize.height)
                                    if index == 0 { path.move(to: point); path.addLine(to: point) } else { path.addLine(to: point) }
                                }
                                context.stroke(path, with: .color((stroke.erase ? Color.red : Color.green).opacity(0.55)),
                                               style: StrokeStyle(lineWidth: max(1, stroke.size * canvasSize.width), lineCap: .round, lineJoin: .round))
                            }
                        }
                        .frame(width: fit.width, height: fit.height)
                        .contentShape(Rectangle())
                        .gesture(DragGesture(minimumDistance: 0).onChanged { value in
                            let p = CGPoint(x: min(max(value.location.x / fit.width, 0), 1), y: min(max(value.location.y / fit.height, 0), 1))
                            if value.translation == .zero || strokes.isEmpty || strokes.last?.points.isEmpty != false {
                                strokes.append(BrushStroke(erase: erase, size: CGFloat(size), points: [p]))
                            } else {
                                strokes[strokes.count - 1].points.append(p)
                            }
                        })
                    }
                    .frame(width: fit.width, height: fit.height)
                    .position(x: geo.size.width / 2, y: geo.size.height / 2)
                } else {
                    ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity)
                }
            }
        }
        
        private func fitted(_ image: CGSize, in box: CGSize) -> CGSize {
            guard image.width > 0, image.height > 0 else { return .zero }
            let scale = min(box.width / image.width, box.height / image.height)
            return CGSize(width: floor(image.width * scale), height: floor(image.height * scale))
        }
        
        private func load() async {
            let url = clip.mediaURL(projectPath: projectPath)
            let isVideo = clip.type == .video
            let at = Double(clip.startClipTrim + localTime)
            let frame: UIImage? = await Task.detached(priority: .userInitiated) { () -> UIImage? in
                if isVideo {
                    let generator = AVAssetImageGenerator(asset: AVURLAsset(url: url))
                    generator.appliesPreferredTrackTransform = true
                    generator.requestedTimeToleranceBefore = .zero
                    generator.requestedTimeToleranceAfter = .zero
                    guard let cg = try? generator.copyCGImage(at: CMTime(seconds: max(0, at), preferredTimescale: 600), actualTime: nil) else { return nil }
                    return UIImage(cgImage: cg)
                }
                guard let image = UIImage(contentsOfFile: url.path) else { return nil }
                return Self.upright(image)
            }.value
            picture = frame
            let strokesURL = CutoutStrokes.url(projectPath: projectPath, clipName: clip.clipName)
            saved = UIImage(contentsOfFile: strokesURL.path)
            failed = frame == nil
        }
        
        /// A still decoded with its orientation applied, so the strokes land where they are drawn.
        private static func upright(_ image: UIImage) -> UIImage {
            if image.imageOrientation == .up { return image }
            let renderer = UIGraphicsImageRenderer(size: image.size)
            return renderer.image { _ in image.draw(at: .zero) }
        }
        
        private func save() {
            guard let picture else { return }
            let url = CutoutStrokes.url(projectPath: projectPath, clipName: clip.clipName)
            if strokes.isEmpty {
                if clearedSaved, FileManager.default.fileExists(atPath: url.path) {
                    try? FileManager.default.removeItem(at: url)
                    onSaved()
                }
                dismiss()
                return
            }
            let scale = min(1, Self.saveEdge / max(picture.size.width, picture.size.height))
            let target = CGSize(width: max(1, (picture.size.width * scale).rounded()), height: max(1, (picture.size.height * scale).rounded()))
            let format = UIGraphicsImageRendererFormat()
            format.scale = 1
            format.opaque = false
            let rendered = UIGraphicsImageRenderer(size: target, format: format).image { context in
                if let saved { saved.draw(in: CGRect(origin: .zero, size: target)) }
                let cg = context.cgContext
                cg.setLineCap(.round)
                cg.setLineJoin(.round)
                for stroke in strokes {
                    cg.setStrokeColor((stroke.erase ? UIColor.red : UIColor.green).cgColor)
                    cg.setLineWidth(max(1, stroke.size * target.width))
                    for (index, p) in stroke.points.enumerated() {
                        let point = CGPoint(x: p.x * target.width, y: p.y * target.height)
                        if index == 0 { cg.move(to: point); cg.addLine(to: point) } else { cg.addLine(to: point) }
                    }
                    cg.strokePath()
                }
            }
            do {
                try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
                if let data = rendered.pngData() { try data.write(to: url, options: .atomic) }
                onSaved()
                dismiss()
            } catch {
                failed = true
            }
        }
    }
}
