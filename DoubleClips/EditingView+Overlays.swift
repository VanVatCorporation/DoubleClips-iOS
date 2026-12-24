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
        /// Several clips only: the single-clip panel has these inside "Clip Properties".
        case animation
        case clipEffect
        case projectFiles
        case transition
    }
    
    // MARK: - Overlays Container
    
    struct SpecificEditOverlay: View {
        let type: OverlayType
        let clip: EditingView.Clip?
        /// Every clip of the project, for `.adjust`.
        var clips: [EditingView.Clip] = []
        /// The selected clips while several can be selected: the panel edits all it suits (see ClipPeers.swift).
        var selected: [EditingView.Clip] = []
        let commandManager: CommandManager
        let projectPath: String
        let playhead: Float
        let frameRate: Int
        let onChanged: () -> Void
        let onClose: () -> Void
        
        /// The clip a panel shows for several: the same one for as long as it stays selected.
        @State private var keptID: UUID?
        
        private var suited: [EditingView.Clip] { selected.filter(type.suits) }
        
        private var shown: EditingView.Clip? {
            guard !selected.isEmpty else { return clip }
            return suited.first { $0.id == keptID } ?? suited.first(where: type.uses) ?? suited.first
        }
        
        private var scope: String {
            suited.count == selected.count ? Lf("Changes apply to all %d selected clips. A \"-\" means they differ.", Int32(selected.count))
                : Lf("Changes apply to %d of the %d selected clips; this panel does not suit the others. A \"-\" means they differ.", Int32(suited.count), Int32(selected.count))
        }
        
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
                            MultiClipPropertiesEditor(clips: selected, commandManager: commandManager,
                                                      playhead: playhead, frameRate: frameRate, onChanged: onChanged)
                        } else if let clip = shown {
                            let peers = suited.filter { $0 !== clip }
                            if selected.count > 1 {
                                Text(scope).font(.system(size: 11)).foregroundColor(.white.opacity(0.6))
                                    .frame(maxWidth: .infinity, alignment: .leading)
                            }
                            Group { switch type {
                            case .videoProperties:
                                ClipPropertiesEditor(clip: clip, commandManager: commandManager,
                                                     playhead: playhead, frameRate: frameRate, onChanged: onChanged)
                            case .textEdit:
                                TextClipEditor(clip: clip, peers: peers, commandManager: commandManager, projectPath: projectPath,
                                               playhead: playhead, frameRate: frameRate, onChanged: onChanged)
                            case .mask:
                                MaskPanel(clip: clip, peers: peers, commandManager: commandManager, playhead: playhead, frameRate: frameRate, onChanged: onChanged)
                            case .crop:
                                CropPanel(clip: clip, commandManager: commandManager, onChanged: onChanged)
                            case .blend:
                                BlendPanel(clip: clip, peers: peers, commandManager: commandManager, onChanged: onChanged)
                            case .background:
                                BackgroundPanel(clip: clip, peers: peers, commandManager: commandManager, projectPath: projectPath,
                                                playhead: playhead, frameRate: frameRate, onChanged: onChanged)
                            case .motion:
                                MotionPanel(clip: clip, peers: peers, commandManager: commandManager, playhead: playhead, frameRate: frameRate, onChanged: onChanged)
                            case .speed:
                                SpeedPanel(clip: clip, peers: peers, commandManager: commandManager, playhead: playhead, frameRate: frameRate, onChanged: onChanged)
                            case .adjust:
                                ColorPanel(clip: clip, peers: peers, clips: clips, commandManager: commandManager, projectPath: projectPath,
                                           playhead: playhead, frameRate: frameRate, onChanged: onChanged)
                                    .id(clip.id)
                            case .audio:
                                AudioPanel(clip: clip, peers: peers, commandManager: commandManager, playhead: playhead, frameRate: frameRate, onChanged: onChanged, projectPath: projectPath)
                            case .effectEdit:
                                EffectClipEditor(clip: clip, commandManager: commandManager,
                                                 playhead: playhead, frameRate: frameRate, onChanged: onChanged)
                            case .animation:
                                AnimationPanel(clip: clip, peers: peers, commandManager: commandManager,
                                               playhead: playhead, frameRate: frameRate, onChanged: onChanged)
                            case .clipEffect:
                                ClipEffectSection(clip: clip, peers: peers, commandManager: commandManager,
                                                  playhead: playhead, frameRate: frameRate, onChanged: onChanged)
                            case .multiProperties, .projectFiles, .transition:
                                EmptyView()     // have their own panels (ProjectFilesPanel / TransitionPanel)
                            } }
                            .id(selected.isEmpty ? nil : clip.id)        // another clip to show: start afresh
                        } else {
                            Text(L(selected.isEmpty ? "No clip selected" : type.suitsNone)).foregroundColor(.white)
                                .font(.system(size: 13)).multilineTextAlignment(.center)
                        }
                    }
                    .padding()
                }
                .background(Color(hex: "#111111"))
                .scrollDismissesKeyboard(.interactively)
            }
            .frame(height: 300) // matches editingZone height
            .environment(\.colorScheme, .dark)     // the panel is always dark: light labels and slider tracks, also in light mode
            .onChange(of: type) { keptID = nil }
            .onChange(of: shown?.id, initial: true) { keptID = shown?.id }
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
            case .animation: return "Animation"
            case .clipEffect: return "Effect"
            case .projectFiles: return "Project Files"
            case .transition: return "Transition"
            }
        }
    }
}
