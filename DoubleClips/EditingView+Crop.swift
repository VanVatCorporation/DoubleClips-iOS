import SwiftUI

// MARK: - Internal crop / zoom / pan of one clip
//
// Magnifies the clip's OWN picture inside its frame (VideoProperties.valueCropZoom / PanX / PanY; shape and turn: the crop window); the media file, the clip's box on
// the canvas and every other clip of the same file are untouched. The preview follows live while a slider is dragged; letting go
// records one undo step.

extension EditingView {
    
    struct CropPanel: View {
        @ObservedObject var clip: Clip
        let commandManager: CommandManager
        let onChanged: () -> Void
        
        @State private var dragStart: VideoProperties?
        private var box: CropBox { clip.videoProperties.cropBox(pw: clip.pictureAspect, ph: 1, fill: clip.frameFill) }
        
        var body: some View {
            VStack(spacing: 14) {
                row("Zoom", value: Binding(get: { clip.videoProperties.valueCropZoom }, set: { clip.videoProperties.valueCropZoom = $0 }),
                    range: 1...8, text: String(format: "%.2fx", clip.videoProperties.valueCropZoom))
                row("Pan X", value: Binding(get: { clip.videoProperties.valueCropPanX }, set: { clip.videoProperties.valueCropPanX = $0 }),
                    range: -1...1, text: String(format: "%.0f%%", clip.videoProperties.valueCropPanX * 100))
                    .disabled(box.roomX < 1e-5)
                row("Pan Y", value: Binding(get: { clip.videoProperties.valueCropPanY }, set: { clip.videoProperties.valueCropPanY = $0 }),
                    range: -1...1, text: String(format: "%.0f%%", clip.videoProperties.valueCropPanY * 100))
                    .disabled(box.roomY < 1e-5)
                HStack {
                    Button(L("Reset")) { reset() }
                        .foregroundColor(Color.mdPrimary)
                    Spacer()
                }
                Text(L("Crops this clip only, not the media file. The clip's frame on the canvas stays the same."))
                    .font(.system(size: 11)).foregroundColor(.white.opacity(0.5))
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
        
        private func row(_ label: String, value: Binding<Float>, range: ClosedRange<Float>, text: String) -> some View {
            HStack {
                Text(L(label)).font(.system(size: 12)).foregroundColor(.white.opacity(0.8)).frame(width: 60, alignment: .leading)
                Slider(value: value, in: range) { editing in
                    if editing {
                        dragStart = clip.videoProperties
                    } else {
                        commitDrag()
                    }
                }
                .onChange(of: value.wrappedValue) { _ in onChanged() }
                Text(text).font(.system(size: 12, design: .monospaced)).foregroundColor(.white).frame(width: 56, alignment: .trailing)
            }
        }
        
        private func commitDrag() {
            guard let before = dragStart else { return }
            dragStart = nil
            let after = clip.videoProperties
            guard before != after else { return }
            record(before, after)
        }
        
        private func reset() {
            let before = clip.videoProperties
            var after = before
            after.valueCropZoom = 1; after.valueCropRatio = 1; after.valueCropRot = 0; after.valueCropPanX = 0; after.valueCropPanY = 0
            guard before != after else { return }
            clip.videoProperties = after
            onChanged()
            record(before, after)
        }
        
        private func record(_ before: VideoProperties, _ after: VideoProperties) {
            let target = clip
            commandManager.execute(GenericCommand(
                description: "Crop / Zoom / Pan",
                undo: { target.videoProperties = before; onChanged() },
                redo: { target.videoProperties = after; onChanged() }
            ))
        }
    }
}
