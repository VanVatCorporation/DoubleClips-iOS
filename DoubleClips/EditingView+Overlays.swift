import SwiftUI

extension EditingView {
    
    enum OverlayType: String, Identifiable {
        var id: String { rawValue }
        case videoProperties
        case multiProperties
        case textEdit
        case effectEdit
        case mask
        case blend
        case crop
        case background
        case motion
        case speed
        case adjust
        case audio
        case projectFiles
        case transition
    }
    
    // MARK: - Overlays Container
    
    struct SpecificEditOverlay: View {
        let type: OverlayType
        let clip: EditingView.Clip?
        /// The selected clips, for `.multiProperties`; every clip, for `.adjust`.
        var clips: [EditingView.Clip] = []
        let commandManager: CommandManager
        let projectPath: String
        let playhead: Float
        let frameRate: Int
        let onChanged: () -> Void
        let onClose: () -> Void
        
        var body: some View {
            VStack(spacing: 0) {
                HStack {
                    Text(L(title(for: type)))
                        .font(.system(size: 14, weight: .bold))
                        .foregroundColor(.white)
                    Spacer()
                    Button(action: onClose) {
                        Image(systemName: "checkmark")
                            .foregroundColor(Color.mdPrimary)
                            .font(.system(size: 18, weight: .bold))
                    }
                }
                .padding()
                .background(Color(hex: "#1A1A1A"))
                
                ScrollView {
                    VStack {
                        if type == .multiProperties {
                            MultiClipPropertiesEditor(clips: clips, commandManager: commandManager,
                                                      playhead: playhead, frameRate: frameRate, onChanged: onChanged)
                        } else if let clip = clip {
                            switch type {
                            case .videoProperties:
                                ClipPropertiesEditor(clip: clip, commandManager: commandManager,
                                                     playhead: playhead, frameRate: frameRate, onChanged: onChanged)
                            case .textEdit:
                                TextClipEditor(clip: clip, commandManager: commandManager, projectPath: projectPath,
                                               playhead: playhead, frameRate: frameRate, onChanged: onChanged)
                            case .mask:
                                MaskPanel(clip: clip, commandManager: commandManager, playhead: playhead, frameRate: frameRate, onChanged: onChanged)
                            case .crop:
                                CropPanel(clip: clip, commandManager: commandManager, onChanged: onChanged)
                            case .blend:
                                BlendPanel(clip: clip, commandManager: commandManager, onChanged: onChanged)
                            case .background:
                                BackgroundPanel(clip: clip, commandManager: commandManager, projectPath: projectPath,
                                                playhead: playhead, frameRate: frameRate, onChanged: onChanged)
                            case .motion:
                                MotionPanel(clip: clip, commandManager: commandManager, playhead: playhead, frameRate: frameRate, onChanged: onChanged)
                            case .speed:
                                SpeedPanel(clip: clip, commandManager: commandManager, playhead: playhead, frameRate: frameRate, onChanged: onChanged)
                            case .adjust:
                                ColorPanel(clip: clip, clips: clips, commandManager: commandManager, projectPath: projectPath,
                                           playhead: playhead, frameRate: frameRate, onChanged: onChanged)
                                    .id(clip.id)
                            case .audio:
                                AudioPanel(clip: clip, commandManager: commandManager, playhead: playhead, frameRate: frameRate, onChanged: onChanged, projectPath: projectPath)
                            case .effectEdit:
                                EffectClipEditor(clip: clip, commandManager: commandManager,
                                                 playhead: playhead, frameRate: frameRate, onChanged: onChanged)
                            case .multiProperties, .projectFiles, .transition:
                                EmptyView()     // have their own panels (ProjectFilesPanel / TransitionPanel)
                            }
                        } else {
                            Text("No clip selected").foregroundColor(.white)
                        }
                    }
                    .padding()
                }
                .background(Color(hex: "#111111"))
                .scrollDismissesKeyboard(.interactively)
            }
            .frame(height: 300) // matches editingZone height
            .transition(.move(edge: .bottom))
            .animation(.easeInOut, value: type)
        }
        
        private func title(for type: OverlayType) -> String {
            switch type {
            case .videoProperties: return "Clip Properties"
            case .multiProperties: return "Clip Properties"
            case .textEdit: return "Edit Text"
            case .effectEdit: return "Effect"
            case .mask: return "Mask"
            case .blend: return "Blend"
            case .crop: return "Crop / Zoom / Pan"
            case .background: return "Background"
            case .motion: return "Motion"
            case .speed: return "Speed curve"
            case .adjust: return "Adjust"
            case .audio: return "Audio"
            case .projectFiles: return "Project Files"
            case .transition: return "Transition"
            }
        }
    }
}
