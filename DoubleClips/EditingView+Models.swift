import Foundation
import Combine

extension EditingView {
    
    // MARK: - Core Editing Models
    
    /// The root Timeline structure matching Android's Timeline
    class Timeline: Codable, ObservableObject {
        @Published var tracks: [Track] = []
        @Published var duration: Float = 0
        /// Keys another platform (or a newer build) wrote that this build doesn't model: written back on save (UnknownKeys.swift).
        var unknownKeys: [String: JSONValue] = [:]
        
        enum CodingKeys: String, CodingKey {
            case tracks
            case duration
        }
        
        init() {}
        
        required init(from decoder: Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            self.tracks = try container.decodeIfPresent([Track].self, forKey: .tracks) ?? []
            self.duration = try container.decodeIfPresent(Float.self, forKey: .duration) ?? 0
            self.unknownKeys = UnknownKeys.read(from: decoder, known: CodingKeys.self)
        }
        
        func encode(to encoder: Encoder) throws {
            var container = encoder.container(keyedBy: CodingKeys.self)
            try container.encode(tracks, forKey: .tracks)
            try container.encode(duration, forKey: .duration)
            try UnknownKeys.write(unknownKeys, to: encoder, known: CodingKeys.self)
        }
    }
    
    class Track: Codable, Identifiable, ObservableObject {
        let id = UUID()
        
        @Published var timelineIndex: Int = 0
        @Published var clips: [Clip] = []
        /// "Mute track" (Desktop and Android's `muted`): the track's sound is left out of the preview and the export; its
        /// pictures stay.
        @Published var muted: Bool = false
        /// Keys another platform (or a newer build) wrote that this build doesn't model: written back on save (UnknownKeys.swift).
        var unknownKeys: [String: JSONValue] = [:]
        
        enum CodingKeys: String, CodingKey {
            case timelineIndex
            case clips
            case muted
        }
        
        init(timelineIndex: Int = 0) {
            self.timelineIndex = timelineIndex
        }
        
        required init(from decoder: Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            self.timelineIndex = try container.decodeIfPresent(Int.self, forKey: .timelineIndex) ?? 0
            self.clips = try container.decodeIfPresent([Clip].self, forKey: .clips) ?? []
            self.muted = (try? container.decodeIfPresent(Bool.self, forKey: .muted)) ?? false
            self.unknownKeys = UnknownKeys.read(from: decoder, known: CodingKeys.self)
        }
        
        func encode(to encoder: Encoder) throws {
            var container = encoder.container(keyedBy: CodingKeys.self)
            try container.encode(timelineIndex, forKey: .timelineIndex)
            try container.encode(clips, forKey: .clips)
            try container.encode(muted, forKey: .muted)
            try UnknownKeys.write(unknownKeys, to: encoder, known: CodingKeys.self)
        }
    }
    
    enum ClipType: String, Codable {
        case video = "VIDEO"
        case audio = "AUDIO"
        case image = "IMAGE"
        case text = "TEXT"
        case transition = "TRANSITION"
        case effect = "EFFECT"
        case scene3D = "SCENE_3D"
        
        /// Gson stores enums by name and yields null for names it doesn't know; the desktop then
        /// falls back to VIDEO. Do the same instead of failing to open the whole project.
        init(from decoder: Decoder) throws {
            let raw = try decoder.singleValueContainer().decode(String.self)
            self = ClipType(rawValue: raw) ?? .video
        }
    }

    /// Equivalent of EditingActivity.AnimationClip (in / out / combo animation slot).
    struct AnimationClip: Codable, Equatable {
        var type: String = "none"
        var duration: Float = 0.5
        /// How hard the animation plays: 1 = as designed, 0 = no effect, 2 = twice as far from neutral. A keyframed strength
        /// (`ValueType.animInStrength` / `.animOutStrength`) overrules it. Old JSON has none: 1.
        var strength: Float = 1

        init(type: String = "none", duration: Float = 0.5) {
            self.type = type
            self.duration = duration
        }

        init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            self.type = try c.decodeIfPresent(String.self, forKey: .type) ?? "none"
            self.duration = try c.decodeIfPresent(Float.self, forKey: .duration) ?? 0.5
            self.strength = try c.decodeIfPresent(Float.self, forKey: .strength) ?? 1
        }
    }

    /// A text clip's own animations, apart from its In / Out animation: `type` is the id of a text animation (SharedPackage),
    /// a loop's `duration` is one period. nil = none. Saved as textInAnimation / textOutAnimation / textLoopAnimation.
    struct TextAnimations: Equatable {
        var entrance: AnimationClip?
        var exit: AnimationClip?
        var loop: AnimationClip?
        var isEmpty: Bool { entrance == nil && exit == nil && loop == nil }
        
        subscript(_ d: ClipAnimation.Direction) -> AnimationClip? {
            get { d == .in ? entrance : d == .out ? exit : loop }
            set { switch d { case .in: entrance = newValue; case .out: exit = newValue; case .loop: loop = newValue } }
        }
    }

    class Clip: Codable, Identifiable, ObservableObject {
        let id = UUID()
        
        @Published var type: ClipType
        @Published var clipName: String
        @Published var startTime: Float
        @Published var duration: Float
        @Published var startClipTrim: Float
        @Published var endClipTrim: Float
        @Published var originalDuration: Float
        @Published var trackIndex: Int
        @Published var width: Int
        @Published var height: Int
        /// The size of the picture when the clip's frame (width x height) has another shape and the picture is cut to fill it; 0 = the
        /// frame is the picture's own (FrameFill.swift).
        @Published var mediaWidth: Int = 0
        @Published var mediaHeight: Int = 0
        
        @Published var videoProperties: VideoProperties
        @Published var keyframes: AnimatedProperty
        
        @Published var effect: EffectTemplate?
        @Published var textContent: String?
        @Published var fontSize: Float?
        /// iOS addition (EditingView+Text.swift): font, colour, outline, shadow... nil = defaults.
        @Published var textStyle: TextStyle?
        
        @Published var endTransition: TransitionClip?
        @Published var endTransitionEnabled: Bool
        
        @Published var isClipHasAudio: Bool
        @Published var isMute: Bool
        /// Keys another platform (or a newer build) wrote that this build doesn't model: written back on save (UnknownKeys.swift).
        var unknownKeys: [String: JSONValue] = [:]
        @Published var isLockedForTemplate: Bool
        /// Text: whoever uses this project as a template may also change the text's font and colour (its words can be changed unless it is locked).
        @Published var allowTemplateStyle = false
        @Published var isReverse: Bool
        @Published var removeBackground: Bool = false
        /// Remove Background's Edge controls: feather 0...100, shift -100...100 (shrink / grow), sharpness 0...100 (same keys as Desktop and Android).
        @Published var removeBackgroundFeather: Float = 0
        @Published var removeBackgroundShift: Float = 0
        @Published var removeBackgroundSharpness: Float = 0
        /// Desktop-only field (ClipRenderer / AudioUtils apply it). Android has no such field.
        /// When missing: 1 for clips with audio, like the desktop constructor, instead of Gson's 0.
        @Published var audioVolume: Float = 1
        /// Audio effects (EditingView+AudioFx.swift), the same keys as Android and Desktop; the defaults change nothing.
        @Published var audioGainDb: Float = 0
        /// -1 (left) ... 1 (right), a balance: 0 keeps both channels.
        @Published var audioPan: Float = 0
        @Published var audioVolumeL: Float = 1
        @Published var audioVolumeR: Float = 1
        /// Fade lengths in seconds of the clip's own (timeline) time.
        @Published var audioFadeIn: Float = 0
        @Published var audioFadeOut: Float = 0
        /// Pitch shift in semitones (-12 ... 12), the duration kept (AudioPitchMedia.swift).
        @Published var audioPitchSemitones: Float = 0
        /// Whether the speed also changes the pitch (faster = higher). A project without the key keeps iOS's old sound: off.
        @Published var audioAdjustPitch: Bool = false
        /// Peak normalize: when on, `audioNormalizeDb` (measured when it was switched on) is added to the gain. Same keys as Android / desktop.
        @Published var audioNormalize: Bool = false
        @Published var audioNormalizeDb: Float = 0
        /// Ducking: this clip lowers every other clip's sound by `audioDuckDb` while it plays (EditingView+AudioDuck.swift).
        @Published var audioDuck: Bool = false
        @Published var audioDuckDb: Float = -12
        /// Noise reduction by `audioDenoiseDb` dB (AudioDenoiseMedia.swift); 0 = the default 12. Same keys as Desktop / Android.
        @Published var audioDenoise: Bool = false
        @Published var audioDenoiseDb: Float = 12
        /// Voice clean-up of an audio clip (VoiceCleanup.swift): "echo", "enhance" or nil = off. Same key as Desktop / Android.
        @Published var voiceCleanup: String?
        /// Voice filter (VoiceFilter.swift): its id, nil = none, and how strong it is (0 ... 1). Same keys as Android / Desktop.
        @Published var voiceFilter: String?
        @Published var voiceFilterAmount: Float = 1
        
        @Published var additionalFFmpegCommand: String?
        @Published var sceneConfig: String?        // SCENE_3D
        @Published var textureClipName: String?    // SCENE_3D
        
        @Published var inAnimation: AnimationClip = AnimationClip()
        @Published var outAnimation: AnimationClip = AnimationClip()
        @Published var comboAnimation: AnimationClip = AnimationClip()
        /// A text clip's own In / Out / Loop animations (see `TextAnimations`); every project saved before they existed has none.
        @Published var textAnimations = TextAnimations()
        /// iOS addition (EditingView+Mask.swift): limits where the clip is visible. nil = no mask.
        /// iOS addition (EditingView+Mask.swift): the masks that limit where the clip is visible, combined in order
        /// (the first defines the area, later ones add, subtract or intersect). Same `masks` format as desktop. Empty = no mask.
        @Published var masks: [ClipMask] = []
        /// iOS addition, set only in a PUBLISHED template (TemplateGrouping): replaceable clips that share one source carry the
        /// same id, so "Use template" can ask for that media once. nil = the clip stands alone. Never set in a project.
        @Published var templateGroup: String?
        /// Clips Grouping (same JSON key as Desktop/Android): clips that carry the same id form a group. Selecting one selects all;
        /// they clone and delete together. A group needs two or more members, an id nobody else shares means "not grouped"
        /// (see ClipGrouping). Not the same thing as `templateGroup`.
        @Published var groupId: String?
        /// Not saved: set while this clip waits to be moved by a paste (Cut). The block is drawn dimmed meanwhile.
        @Published var isCutPending = false
        /// iOS addition (EditingView+Blend.swift): how the clip mixes with what is drawn below it.
        @Published var blendMode: ClipBlendMode = .normal
        /// The "Background" panel's chroma keys (EditingView+ChromaKey.swift): colours made transparent so what is behind the clip shows
        /// through. Same `chromaKeys` JSON as desktop (up to 6 keys; each key's four sliders can be keyframed). Empty = none.
        @Published var chromaKeys: [ChromaKey] = []
        /// The Motion panel (EditingView+Motion.swift): frame interpolation and motion blur, same JSON as desktop. nil = off.
        @Published var opticalFlow: ClipOpticalFlow?
        /// The look that comes and goes with the clip's speed curve (VelocityEffect.swift): its id, nil = none.
        @Published var velocityEffect: String?
        /// The Adjust panel: colour grading of a video or picture clip (ColorGrade.swift), same JSON as Android / desktop. nil = none.
        @Published var colorGrade: ColorGrade?
        @Published var motionBlur: ClipMotionBlur?
        /// The object in a video clip this clip follows (MotionTracking.swift), same JSON as Android / desktop. Its position / scale keyframes are
        /// made from it, so nothing that draws the clip reads this. nil = none.
        @Published var motionTracking: MotionTracking?
        /// Set while this clip plays a REVERSED COPY of its footage (EditingView+Reverse.swift): what it was before. nil = not reversed.
        @Published var reverseSource: ReverseSource?
        /// Name (in Clips) of the reversed copy of this clip's whole source while `isReverse` is on and the copy exists; iOS plays it.
        @Published var reversedCopy: String?
        /// An effect for THIS clip only (EditingView+ClipEffect.swift), same JSON as Android's `Clip.clipEffect`: `offset` is seconds after the
        /// clip's start, `duration` the window's length (0 = until the clip's end), `params.intensity` the strength. nil = none.
        @Published var clipEffect: EffectTemplate?
        
        enum CodingKeys: String, CodingKey {
            case type
            case clipName
            case startTime
            case duration
            case startClipTrim
            case endClipTrim
            case originalDuration
            case trackIndex
            case width
            case height
            case mediaWidth
            case mediaHeight
            case videoProperties
            case keyframes
            case effect
            case textContent
            case fontSize
            case textStyle
            case endTransition
            case endTransitionEnabled
            case isClipHasAudio
            case isMute
            case isLockedForTemplate
            case allowTemplateStyle
            case isReverse
            case removeBackground, removeBackgroundFeather, removeBackgroundShift, removeBackgroundSharpness
            case audioVolume
            case audioGainDb, audioPan, audioVolumeL, audioVolumeR, audioFadeIn, audioFadeOut, audioPitchSemitones, audioAdjustPitch
            case audioNormalize, audioNormalizeDb, audioDuck, audioDuckDb, audioDenoise, audioDenoiseDb, voiceCleanup, voiceFilter, voiceFilterAmount
            case additionalFFmpegCommand
            case sceneConfig
            case textureClipName
            case inAnimation
            case outAnimation
            case comboAnimation
            case textInAnimation
            case textOutAnimation
            case textLoopAnimation
            case masks
            case mask          // read only: the single mask older builds wrote
            case maskKeys      // read only
            case templateGroup
            case groupId
            case blendMode
            case clipEffect
            case chromaKeys
            case opticalFlow
            case velocityEffect
            case colorGrade
            case motionBlur
            case motionTracking
            case reverseSource
            case reversedCopy
        }
        
        init(clipName: String, startTime: Float, duration: Float, trackIndex: Int, type: ClipType, isClipHasAudio: Bool, width: Int, height: Int) {
            self.clipName = clipName
            self.startTime = startTime
            self.duration = duration
            self.originalDuration = duration
            self.trackIndex = trackIndex
            self.type = type
            self.isClipHasAudio = isClipHasAudio
            self.audioVolume = isClipHasAudio ? 1 : 0
            self.width = width
            self.height = height
            
            self.startClipTrim = 0
            self.endClipTrim = 0
            self.videoProperties = VideoProperties()
            self.keyframes = AnimatedProperty()
            self.endTransitionEnabled = false
            self.isMute = false
            self.isLockedForTemplate = false
            self.isReverse = false
        }
        
        required init(from decoder: Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            self.type = try container.decodeIfPresent(ClipType.self, forKey: .type) ?? .video
            // Need to handle potential missing values for backward compatibility loosely
            self.clipName = try container.decodeIfPresent(String.self, forKey: .clipName) ?? ""
            self.startTime = try container.decodeIfPresent(Float.self, forKey: .startTime) ?? 0
            self.duration = try container.decodeIfPresent(Float.self, forKey: .duration) ?? 0
            self.startClipTrim = try container.decodeIfPresent(Float.self, forKey: .startClipTrim) ?? 0
            self.endClipTrim = try container.decodeIfPresent(Float.self, forKey: .endClipTrim) ?? 0
            self.originalDuration = try container.decodeIfPresent(Float.self, forKey: .originalDuration) ?? 0//self.duration
            self.trackIndex = try container.decodeIfPresent(Int.self, forKey: .trackIndex) ?? 0
            self.width = try container.decodeIfPresent(Int.self, forKey: .width) ?? 0
            self.height = try container.decodeIfPresent(Int.self, forKey: .height) ?? 0
            self.mediaWidth = try container.decodeIfPresent(Int.self, forKey: .mediaWidth) ?? 0
            self.mediaHeight = try container.decodeIfPresent(Int.self, forKey: .mediaHeight) ?? 0
            self.videoProperties = try container.decodeIfPresent(VideoProperties.self, forKey: .videoProperties) ?? VideoProperties()
            self.keyframes = try container.decodeIfPresent(AnimatedProperty.self, forKey: .keyframes) ?? AnimatedProperty()
            self.effect = try container.decodeIfPresent(EffectTemplate.self, forKey: .effect)
            self.textContent = try container.decodeIfPresent(String.self, forKey: .textContent)
            self.fontSize = try container.decodeIfPresent(Float.self, forKey: .fontSize)
            // A style that can't be read must never cost the clip: fall back to the defaults.
            self.textStyle = try? container.decodeIfPresent(TextStyle.self, forKey: .textStyle)
            self.endTransition = try container.decodeIfPresent(TransitionClip.self, forKey: .endTransition)
            self.endTransitionEnabled = try container.decodeIfPresent(Bool.self, forKey: .endTransitionEnabled) ?? false
            self.isClipHasAudio = try container.decodeIfPresent(Bool.self, forKey: .isClipHasAudio) ?? false
            self.isMute = try container.decodeIfPresent(Bool.self, forKey: .isMute) ?? false
            self.isLockedForTemplate = try container.decodeIfPresent(Bool.self, forKey: .isLockedForTemplate) ?? false
            self.allowTemplateStyle = try container.decodeIfPresent(Bool.self, forKey: .allowTemplateStyle) ?? false
            self.isReverse = try container.decodeIfPresent(Bool.self, forKey: .isReverse) ?? false
            self.audioVolume = try container.decodeIfPresent(Float.self, forKey: .audioVolume) ?? (self.isClipHasAudio ? 1 : 0)
            self.audioGainDb = try container.decodeIfPresent(Float.self, forKey: .audioGainDb) ?? 0
            self.audioPan = try container.decodeIfPresent(Float.self, forKey: .audioPan) ?? 0
            self.audioVolumeL = try container.decodeIfPresent(Float.self, forKey: .audioVolumeL) ?? 1
            self.audioVolumeR = try container.decodeIfPresent(Float.self, forKey: .audioVolumeR) ?? 1
            self.audioFadeIn = try container.decodeIfPresent(Float.self, forKey: .audioFadeIn) ?? 0
            self.audioFadeOut = try container.decodeIfPresent(Float.self, forKey: .audioFadeOut) ?? 0
            self.audioPitchSemitones = try container.decodeIfPresent(Float.self, forKey: .audioPitchSemitones) ?? 0
            self.audioAdjustPitch = try container.decodeIfPresent(Bool.self, forKey: .audioAdjustPitch) ?? false
            self.audioNormalize = try container.decodeIfPresent(Bool.self, forKey: .audioNormalize) ?? false
            self.audioNormalizeDb = try container.decodeIfPresent(Float.self, forKey: .audioNormalizeDb) ?? 0
            self.audioDuck = try container.decodeIfPresent(Bool.self, forKey: .audioDuck) ?? false
            self.audioDuckDb = try container.decodeIfPresent(Float.self, forKey: .audioDuckDb) ?? -12
            self.audioDenoise = try container.decodeIfPresent(Bool.self, forKey: .audioDenoise) ?? false
            self.audioDenoiseDb = try container.decodeIfPresent(Float.self, forKey: .audioDenoiseDb) ?? 12
            self.voiceCleanup = (try? container.decodeIfPresent(String.self, forKey: .voiceCleanup)) ?? nil
            self.voiceFilter = (try? container.decodeIfPresent(String.self, forKey: .voiceFilter)) ?? nil
            self.voiceFilterAmount = ((try? container.decodeIfPresent(Float.self, forKey: .voiceFilterAmount)) ?? nil) ?? 1
            self.removeBackground = try container.decodeIfPresent(Bool.self, forKey: .removeBackground) ?? false
            self.removeBackgroundFeather = try container.decodeIfPresent(Float.self, forKey: .removeBackgroundFeather) ?? 0
            self.removeBackgroundShift = try container.decodeIfPresent(Float.self, forKey: .removeBackgroundShift) ?? 0
            self.removeBackgroundSharpness = try container.decodeIfPresent(Float.self, forKey: .removeBackgroundSharpness) ?? 0
            self.additionalFFmpegCommand = try container.decodeIfPresent(String.self, forKey: .additionalFFmpegCommand)
            self.sceneConfig = try container.decodeIfPresent(String.self, forKey: .sceneConfig)
            self.textureClipName = try container.decodeIfPresent(String.self, forKey: .textureClipName)
            self.inAnimation = try container.decodeIfPresent(AnimationClip.self, forKey: .inAnimation) ?? AnimationClip()
            self.outAnimation = try container.decodeIfPresent(AnimationClip.self, forKey: .outAnimation) ?? AnimationClip()
            self.comboAnimation = try container.decodeIfPresent(AnimationClip.self, forKey: .comboAnimation) ?? AnimationClip()
            self.textAnimations = TextAnimations(
                entrance: try container.decodeIfPresent(AnimationClip.self, forKey: .textInAnimation),
                exit: try container.decodeIfPresent(AnimationClip.self, forKey: .textOutAnimation),
                loop: try container.decodeIfPresent(AnimationClip.self, forKey: .textLoopAnimation))
            // A mask that can't be read must never cost the clip.
            var loadedMasks = (try? container.decodeIfPresent([ClipMask].self, forKey: .masks)) ?? []
            if loadedMasks.isEmpty, var legacy = (try? container.decodeIfPresent(ClipMask.self, forKey: .mask)) ?? nil {
                // An older single mask + its keyframes become the first mask.
                legacy.keys = (try? container.decodeIfPresent([MaskKeyframe].self, forKey: .maskKeys)) ?? []
                loadedMasks = [legacy]
            }
            self.masks = Array(loadedMasks.prefix(ClipMask.maxCount))
            self.templateGroup = (try? container.decodeIfPresent(String.self, forKey: .templateGroup)) ?? nil
            self.groupId = (try? container.decodeIfPresent(String.self, forKey: .groupId)) ?? nil
            self.blendMode = (try? container.decodeIfPresent(ClipBlendMode.self, forKey: .blendMode)) ?? .normal
            // An effect that can't be read must never cost the clip.
            self.clipEffect = (try? container.decodeIfPresent(EffectTemplate.self, forKey: .clipEffect)) ?? nil
            // Keys that can't be read must never cost the clip either.
            self.chromaKeys = Array(((try? container.decodeIfPresent([ChromaKey].self, forKey: .chromaKeys)) ?? []).prefix(ChromaKey.maxKeys))
            // Motion settings that can't be read must never cost the clip.
            self.colorGrade = (try? container.decodeIfPresent(ColorGrade.self, forKey: .colorGrade)) ?? nil
            self.velocityEffect = (try? container.decodeIfPresent(String.self, forKey: .velocityEffect)) ?? nil
            self.opticalFlow = (try? container.decodeIfPresent(ClipOpticalFlow.self, forKey: .opticalFlow)) ?? nil
            self.motionBlur = (try? container.decodeIfPresent(ClipMotionBlur.self, forKey: .motionBlur)) ?? nil
            self.motionTracking = (try? container.decodeIfPresent(MotionTracking.self, forKey: .motionTracking)) ?? nil
            self.reverseSource = (try? container.decodeIfPresent(ReverseSource.self, forKey: .reverseSource)) ?? nil
            self.reversedCopy = (try? container.decodeIfPresent(String.self, forKey: .reversedCopy)) ?? nil
            self.unknownKeys = UnknownKeys.read(from: decoder, known: CodingKeys.self)
            migrateAudioFx()
        }
        
        func encode(to encoder: Encoder) throws {
            var container = encoder.container(keyedBy: CodingKeys.self)
            try container.encode(type, forKey: .type)
            try container.encode(clipName, forKey: .clipName)
            try container.encode(startTime, forKey: .startTime)
            try container.encode(duration, forKey: .duration)
            try container.encode(startClipTrim, forKey: .startClipTrim)
            try container.encode(endClipTrim, forKey: .endClipTrim)
            try container.encode(originalDuration, forKey: .originalDuration)
            try container.encode(trackIndex, forKey: .trackIndex)
            try container.encode(width, forKey: .width)
            try container.encode(height, forKey: .height)
            try container.encode(mediaWidth, forKey: .mediaWidth)
            try container.encode(mediaHeight, forKey: .mediaHeight)
            try container.encode(videoProperties, forKey: .videoProperties)
            try container.encode(keyframes, forKey: .keyframes)
            try container.encodeIfPresent(effect, forKey: .effect)
            try container.encodeIfPresent(textContent, forKey: .textContent)
            try container.encodeIfPresent(fontSize, forKey: .fontSize)
            try container.encodeIfPresent(textStyle, forKey: .textStyle)
            try container.encodeIfPresent(endTransition, forKey: .endTransition)
            try container.encode(endTransitionEnabled, forKey: .endTransitionEnabled)
            try container.encode(isClipHasAudio, forKey: .isClipHasAudio)
            try container.encode(isMute, forKey: .isMute)
            try container.encode(isLockedForTemplate, forKey: .isLockedForTemplate)
            try container.encode(allowTemplateStyle, forKey: .allowTemplateStyle)
            try container.encode(isReverse, forKey: .isReverse)
            try container.encode(removeBackground, forKey: .removeBackground)
            try container.encode(removeBackgroundFeather, forKey: .removeBackgroundFeather)
            try container.encode(removeBackgroundShift, forKey: .removeBackgroundShift)
            try container.encode(removeBackgroundSharpness, forKey: .removeBackgroundSharpness)
            try container.encode(audioVolume, forKey: .audioVolume)
            try container.encode(audioGainDb, forKey: .audioGainDb)
            try container.encode(audioPan, forKey: .audioPan)
            try container.encode(audioVolumeL, forKey: .audioVolumeL)
            try container.encode(audioVolumeR, forKey: .audioVolumeR)
            try container.encode(audioFadeIn, forKey: .audioFadeIn)
            try container.encode(audioFadeOut, forKey: .audioFadeOut)
            try container.encode(audioPitchSemitones, forKey: .audioPitchSemitones)
            try container.encode(audioAdjustPitch, forKey: .audioAdjustPitch)
            try container.encode(audioNormalize, forKey: .audioNormalize)
            try container.encode(audioNormalizeDb, forKey: .audioNormalizeDb)
            try container.encode(audioDuck, forKey: .audioDuck)
            try container.encode(audioDuckDb, forKey: .audioDuckDb)
            try container.encode(audioDenoise, forKey: .audioDenoise)
            try container.encode(audioDenoiseDb, forKey: .audioDenoiseDb)
            try container.encodeIfPresent(voiceCleanup, forKey: .voiceCleanup)
            try container.encodeIfPresent(voiceFilter, forKey: .voiceFilter)
            try container.encode(voiceFilterAmount, forKey: .voiceFilterAmount)
            try container.encodeIfPresent(additionalFFmpegCommand, forKey: .additionalFFmpegCommand)
            try container.encodeIfPresent(sceneConfig, forKey: .sceneConfig)
            try container.encodeIfPresent(textureClipName, forKey: .textureClipName)
            try container.encode(inAnimation, forKey: .inAnimation)
            try container.encode(outAnimation, forKey: .outAnimation)
            try container.encode(comboAnimation, forKey: .comboAnimation)
            try container.encodeIfPresent(textAnimations.entrance, forKey: .textInAnimation)
            try container.encodeIfPresent(textAnimations.exit, forKey: .textOutAnimation)
            try container.encodeIfPresent(textAnimations.loop, forKey: .textLoopAnimation)
            if !masks.isEmpty { try container.encode(masks, forKey: .masks) }
            try container.encodeIfPresent(templateGroup, forKey: .templateGroup)
            try container.encodeIfPresent(groupId, forKey: .groupId)
            if blendMode != .normal { try container.encode(blendMode, forKey: .blendMode) }
            try container.encodeIfPresent(clipEffect, forKey: .clipEffect)
            if !chromaKeys.isEmpty { try container.encode(chromaKeys, forKey: .chromaKeys) }
            try container.encodeIfPresent(opticalFlow, forKey: .opticalFlow)
            try container.encodeIfPresent(velocityEffect, forKey: .velocityEffect)
            try container.encodeIfPresent(colorGrade, forKey: .colorGrade)
            try container.encodeIfPresent(motionBlur, forKey: .motionBlur)
            try container.encodeIfPresent(motionTracking, forKey: .motionTracking)
            try container.encodeIfPresent(reverseSource, forKey: .reverseSource)
            try container.encodeIfPresent(reversedCopy, forKey: .reversedCopy)
            try UnknownKeys.write(unknownKeys, to: encoder, known: CodingKeys.self)
        }
    }
    
    struct VideoProperties: Codable, Equatable {
        var valuePosX: Float = 0
        var valuePosY: Float = 0
        var valueRot: Float = 0
        var valueScaleX: Float = 1
        var valueScaleY: Float = 1
        /// Normalized pivot within the scaled clip [0 = left/top ... 1 = right/bottom].
        var valuePivotX: Float = 0.5
        var valuePivotY: Float = 0.5
        var valueOpacity: Float = 1
        var valueSpeed: Float = 1
        var valueVolume: Float = 1
        /// Internal crop of THIS clip's picture (not the media file), a box on it (CropBox.swift): magnified by `valueCropZoom` inside the
        /// clip's own frame, slid by `valueCropPanX/Y` (-1...1; 0 = centred, +1 = right / bottom edge), `valueCropRatio` = how many times
        /// more it is magnified vertically (1 = the box has the frame's shape), `valueCropRot` = the box turned, degrees clockwise.
        var valueCropZoom: Float = 1
        var valueCropRatio: Float = 1
        var valueCropRot: Float = 0
        var valueCropPanX: Float = 0
        /// Perspective: how far the corners 0 TL, 1 TR, 2 BR, 3 BL are pulled, as fractions of the clip's box (Perspective.swift).
        var valuePerspX0: Float = 0
        var valuePerspY0: Float = 0
        var valuePerspX1: Float = 0
        var valuePerspY1: Float = 0
        var valuePerspX2: Float = 0
        var valuePerspY2: Float = 0
        var valuePerspX3: Float = 0
        var valuePerspY3: Float = 0
        var valueCropPanY: Float = 0
        var hasCrop: Bool { valueCropZoom > 1.0001 || valueCropRatio != 1 || valueCropRot != 0 }
        /// Mirror (left/right, top/bottom) of the clip's picture; the same `flipH` / `flipV` keys desktop and Android write.
        var flipH: Bool = false
        var flipV: Bool = false
        var valueHue: Float = 0
        var valueSaturation: Float = 1
        var valueBrightness: Float = 0
        var valueTemperature: Float = 6500
        /// iOS addition: the strength of an effect clip, so it can be keyframed like any other property. An effect clip's STATIC strength
        /// stays in `effect.params["intensity"]`; this field only carries the value inside keyframes.
        var valueStrength: Float = 1
        /// The Motion panel's Blur / Blend sliders (0...100), plain or keyframed (channels "motionBlur" / "motionBlend"; desktop's names).
        var valueMotionBlur: Float = 100
        var valueMotionBlend: Float = 0
        /// The clip's audio effects (EditingView+AudioFx.swift), plain or keyframed (channels "audioGain", "audioPan", "audioLeft", "audioRight",
        /// "audioPitch"; the names Android and desktop use): gain in dB, pan -1...1, left / right channel volume (1 = as is), pitch in semitones.
        /// Like `strength`, held only by a keyframe that lists them.
        var valueAudioGain: Float = 0
        var valueAudioPan: Float = 0
        var valueAudioLeft: Float = 1
        var valueAudioRight: Float = 1
        var valueAudioPitch: Float = 0
        /// Strength of the clip's In / Out animation, only ever animated (the plain one is `AnimationClip.strength`).
        var valueAnimInStrength: Float = 1
        var valueAnimOutStrength: Float = 1
        /// What the chroma-key sliders (EditingView+ChromaKey.swift) were in a keyframe: 6 keys x 4 sliders, key-major
        /// (intensity, shadow, feather, clean up edge), each 0...100. Desktop's `valueChroma`. Only keyframes carry it, so it stays
        /// nil (and out of the JSON) everywhere else: a key's plain values live in the clip's `chromaKeys`.
        var valueChroma: [Float]?
        
        /// Same order/cases as Android's VideoProperties.ValueType. The chroma cases come last and are held only by a keyframe
        /// that lists them (an old "all properties" keyframe must never start animating a key); the names are desktop's.
        enum ValueType: String, Codable, CaseIterable {
            case posX, posY, rot, rotInRadians, scaleX, scaleY, pivotX, pivotY, opacity, speed, volume, hue, saturation, brightness, temperature, strength, motionBlur, motionBlend
            case audioGain, audioPan, audioLeft, audioRight, audioPitch
            case animInStrength, animOutStrength
            case cropZoom, cropPanX, cropPanY, cropRatio, cropRot
            case perspX0, perspY0, perspX1, perspY1, perspX2, perspY2, perspX3, perspY3
            case chromaIntensity0, chromaShadow0, chromaFeather0, chromaCleanUp0
            case chromaIntensity1, chromaShadow1, chromaFeather1, chromaCleanUp1
            case chromaIntensity2, chromaShadow2, chromaFeather2, chromaCleanUp2
            case chromaIntensity3, chromaShadow3, chromaFeather3, chromaCleanUp3
            case chromaIntensity4, chromaShadow4, chromaFeather4, chromaCleanUp4
            case chromaIntensity5, chromaShadow5, chromaFeather5, chromaCleanUp5
        }
        
        /// What the reset buttons go back to.
        static func defaultValue(_ type: ValueType) -> Float { VideoProperties().value(type) }
        
        init() {}
        
        // Old Android project JSON may lack newer fields (pivot, volume): fall back to defaults,
        // exactly what Gson does by leaving the field at its constructor value.
        init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            valuePosX = try c.decodeIfPresent(Float.self, forKey: .valuePosX) ?? 0
            valuePosY = try c.decodeIfPresent(Float.self, forKey: .valuePosY) ?? 0
            valueRot = try c.decodeIfPresent(Float.self, forKey: .valueRot) ?? 0
            valueScaleX = try c.decodeIfPresent(Float.self, forKey: .valueScaleX) ?? 1
            valueScaleY = try c.decodeIfPresent(Float.self, forKey: .valueScaleY) ?? 1
            valuePivotX = try c.decodeIfPresent(Float.self, forKey: .valuePivotX) ?? 0.5
            valuePivotY = try c.decodeIfPresent(Float.self, forKey: .valuePivotY) ?? 0.5
            valueOpacity = try c.decodeIfPresent(Float.self, forKey: .valueOpacity) ?? 1
            valueSpeed = try c.decodeIfPresent(Float.self, forKey: .valueSpeed) ?? 1
            valueVolume = try c.decodeIfPresent(Float.self, forKey: .valueVolume) ?? 1
            valueCropZoom = try c.decodeIfPresent(Float.self, forKey: .valueCropZoom) ?? 1
            valueCropRatio = try c.decodeIfPresent(Float.self, forKey: .valueCropRatio) ?? 1
            valueCropRot = try c.decodeIfPresent(Float.self, forKey: .valueCropRot) ?? 0
            valueCropPanX = try c.decodeIfPresent(Float.self, forKey: .valueCropPanX) ?? 0
            valueCropPanY = try c.decodeIfPresent(Float.self, forKey: .valueCropPanY) ?? 0
            valuePerspX0 = try c.decodeIfPresent(Float.self, forKey: .valuePerspX0) ?? 0
            valuePerspY0 = try c.decodeIfPresent(Float.self, forKey: .valuePerspY0) ?? 0
            valuePerspX1 = try c.decodeIfPresent(Float.self, forKey: .valuePerspX1) ?? 0
            valuePerspY1 = try c.decodeIfPresent(Float.self, forKey: .valuePerspY1) ?? 0
            valuePerspX2 = try c.decodeIfPresent(Float.self, forKey: .valuePerspX2) ?? 0
            valuePerspY2 = try c.decodeIfPresent(Float.self, forKey: .valuePerspY2) ?? 0
            valuePerspX3 = try c.decodeIfPresent(Float.self, forKey: .valuePerspX3) ?? 0
            valuePerspY3 = try c.decodeIfPresent(Float.self, forKey: .valuePerspY3) ?? 0
            flipH = try c.decodeIfPresent(Bool.self, forKey: .flipH) ?? false
            flipV = try c.decodeIfPresent(Bool.self, forKey: .flipV) ?? false
            valueHue = try c.decodeIfPresent(Float.self, forKey: .valueHue) ?? 0
            valueSaturation = try c.decodeIfPresent(Float.self, forKey: .valueSaturation) ?? 1
            valueBrightness = try c.decodeIfPresent(Float.self, forKey: .valueBrightness) ?? 0
            valueTemperature = try c.decodeIfPresent(Float.self, forKey: .valueTemperature) ?? 6500
            valueStrength = try c.decodeIfPresent(Float.self, forKey: .valueStrength) ?? 1
            valueMotionBlur = try c.decodeIfPresent(Float.self, forKey: .valueMotionBlur) ?? 100
            valueMotionBlend = try c.decodeIfPresent(Float.self, forKey: .valueMotionBlend) ?? 0
            valueAudioGain = try c.decodeIfPresent(Float.self, forKey: .valueAudioGain) ?? 0
            valueAudioPan = try c.decodeIfPresent(Float.self, forKey: .valueAudioPan) ?? 0
            valueAudioLeft = try c.decodeIfPresent(Float.self, forKey: .valueAudioLeft) ?? 1
            valueAudioRight = try c.decodeIfPresent(Float.self, forKey: .valueAudioRight) ?? 1
            valueAudioPitch = try c.decodeIfPresent(Float.self, forKey: .valueAudioPitch) ?? 0
            valueAnimInStrength = try c.decodeIfPresent(Float.self, forKey: .valueAnimInStrength) ?? 1
            valueAnimOutStrength = try c.decodeIfPresent(Float.self, forKey: .valueAnimOutStrength) ?? 1
            valueChroma = try? c.decodeIfPresent([Float].self, forKey: .valueChroma)
        }
    }
    
    struct AnimatedProperty: Codable, Equatable {
        var keyframes: [Keyframe] = []
    }
    
    struct Keyframe: Codable, Equatable {
        var time: Float // seconds in local clip time
        var frame: Int64 = 0 // local clip frame (Android: reassignKeyframes)
        var value: VideoProperties
        var easing: EasingType
        /// The properties this keyframe animates (iOS-only optional key; EditingView+PerPropertyKeyframes.swift).
        /// nil = all of them, which is what every keyframe from Android / desktop / older builds means.
        var channels: [VideoProperties.ValueType]?
        
        init(time: Float, value: VideoProperties, easing: EasingType = .none, frame: Int64 = 0,
             channels: [VideoProperties.ValueType]? = nil) {
            self.time = time
            self.value = value
            self.easing = easing
            self.frame = frame
            self.channels = channels
        }
        
        init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            time = try c.decode(Float.self, forKey: .time)
            frame = try c.decodeIfPresent(Int64.self, forKey: .frame) ?? 0
            value = try c.decodeIfPresent(VideoProperties.self, forKey: .value) ?? VideoProperties()
            easing = try c.decodeIfPresent(EasingType.self, forKey: .easing) ?? .none
            // Unknown names are skipped rather than failing the whole project.
            if let names = try c.decodeIfPresent([String].self, forKey: .channels) {
                channels = names.compactMap { VideoProperties.ValueType(rawValue: $0) }.filter { $0 != .rotInRadians }
            } else {
                channels = nil
            }
        }
    }
    
    enum EasingType: String, Codable, CaseIterable {
        init(from decoder: Decoder) throws {
            let raw = try decoder.singleValueContainer().decode(String.self)
            self = EasingType(rawValue: raw) ?? EasingType.none
        }

        case none = "NONE"
        case linear = "LINEAR"
        case easeInSine = "EASE_IN_SINE"
        case easeOutSine = "EASE_OUT_SINE"
        case easeInOutSine = "EASE_IN_OUT_SINE"
        case easeInQuad = "EASE_IN_QUAD"
        case easeOutQuad = "EASE_OUT_QUAD"
        case easeInOutQuad = "EASE_IN_OUT_QUAD"
        case easeInCubic = "EASE_IN_CUBIC"
        case easeOutCubic = "EASE_OUT_CUBIC"
        case easeInOutCubic = "EASE_IN_OUT_CUBIC"
        case easeInQuart = "EASE_IN_QUART"
        case easeOutQuart = "EASE_OUT_QUART"
        case easeInOutQuart = "EASE_IN_OUT_QUART"
        case easeInQuint = "EASE_IN_QUINT"
        case easeOutQuint = "EASE_OUT_QUINT"
        case easeInOutQuint = "EASE_IN_OUT_QUINT"
        case easeInExpo = "EASE_IN_EXPO"
        case easeOutExpo = "EASE_OUT_EXPO"
        case easeInOutExpo = "EASE_IN_OUT_EXPO"
        case easeInCirc = "EASE_IN_CIRC"
        case easeOutCirc = "EASE_OUT_CIRC"
        case easeInOutCirc = "EASE_IN_OUT_CIRC"
        case easeInBack = "EASE_IN_BACK"
        case easeOutBack = "EASE_OUT_BACK"
        case easeInOutBack = "EASE_IN_OUT_BACK"
        case easeInElastic = "EASE_IN_ELASTIC"
        case easeOutElastic = "EASE_OUT_ELASTIC"
        case easeInOutElastic = "EASE_IN_OUT_ELASTIC"
        case easeInBounce = "EASE_IN_BOUNCE"
        case easeOutBounce = "EASE_OUT_BOUNCE"
        case easeInOutBounce = "EASE_IN_OUT_BOUNCE"
    }

    /// Minimal JSON value so EffectTemplate.params (Java `Map<String, Object>`) round-trips
    /// instead of being silently dropped when iOS re-saves an Android-authored project.
    nonisolated enum JSONValue: Codable, Equatable {
        case string(String), number(Double), bool(Bool), array([JSONValue]), object([String: JSONValue]), null
        
        init(from decoder: Decoder) throws {
            let c = try decoder.singleValueContainer()
            if c.decodeNil() { self = .null }
            else if let v = try? c.decode(Bool.self) { self = .bool(v) }
            else if let v = try? c.decode(Double.self) { self = .number(v) }
            else if let v = try? c.decode(String.self) { self = .string(v) }
            else if let v = try? c.decode([JSONValue].self) { self = .array(v) }
            else if let v = try? c.decode([String: JSONValue].self) { self = .object(v) }
            else { throw DecodingError.dataCorruptedError(in: c, debugDescription: "Unsupported JSON value") }
        }
        
        func encode(to encoder: Encoder) throws {
            var c = encoder.singleValueContainer()
            switch self {
            case .string(let v): try c.encode(v)
            case .number(let v): try c.encode(v)
            case .bool(let v): try c.encode(v)
            case .array(let v): try c.encode(v)
            case .object(let v): try c.encode(v)
            case .null: try c.encodeNil()
            }
        }
    }

    /// Android writes `offset`, the desktop writes `startTime` for the same value. Read either,
    /// and write BOTH so a project can travel between Android, desktop and iOS without losing it
    /// (Gson ignores keys it doesn't know).
    struct EffectTemplate: Codable {
        var type: String?   // "transition", "overlay", etc (Android only)
        var style: String   // "fade", "zoom", "glitch"
        var duration: Double
        var offset: Double
        var params: [String: JSONValue]?  // Android only
        
        init(type: String? = nil, style: String, duration: Double, offset: Double, params: [String: JSONValue]? = nil) {
            self.type = type
            self.style = style
            self.duration = duration
            self.offset = offset
            self.params = params
        }
        
        enum CodingKeys: String, CodingKey { case type, style, duration, offset, startTime, params }
        
        init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            type = try c.decodeIfPresent(String.self, forKey: .type)
            style = try c.decodeIfPresent(String.self, forKey: .style) ?? "none"
            duration = try c.decodeIfPresent(Double.self, forKey: .duration) ?? 0
            offset = try c.decodeIfPresent(Double.self, forKey: .offset)
                ?? c.decodeIfPresent(Double.self, forKey: .startTime) ?? 0
            params = try c.decodeIfPresent([String: JSONValue].self, forKey: .params)
        }
        
        func encode(to encoder: Encoder) throws {
            var c = encoder.container(keyedBy: CodingKeys.self)
            try c.encodeIfPresent(type, forKey: .type)
            try c.encode(style, forKey: .style)
            try c.encode(duration, forKey: .duration)
            try c.encode(offset, forKey: .offset)
            try c.encode(offset, forKey: .startTime)
            try c.encodeIfPresent(params, forKey: .params)
        }
    }
    
    struct TransitionClip: Codable {
        var trackIndex: Int
        var startTime: Float
        var duration: Float
        var effect: EffectTemplate
        /// What the file calls the mode. Ask `timing` for when the blend happens.
        var mode: TransitionMode
        /// Seconds from the cut to the middle of the blend, used when `custom` is on. Nil in a file made before it existed: OVERLAP
        /// ran up to the cut then. Every transition written since has a number here (the same on Android and desktop).
        var offset: Float? = 0
        /// The Custom mode. A separate flag, because older versions fail on a mode they don't know (they play Overlap).
        var custom: Bool = false
        
        /// When the blend happens (TransitionPlan).
        var timing: TransitionMode {
            if custom { return .custom }
            if mode == .overlap && offset == nil { return .endFirst }
            return mode
        }
        
        /// Chooses the mode; `offset` counts for the custom one only.
        mutating func setTiming(_ chosen: TransitionMode, offset: Float = 0) {
            custom = chosen == .custom
            mode = custom ? .overlap : chosen
            self.offset = custom ? offset : 0
        }
        
        enum TransitionMode: String, Codable {
            case endFirst = "END_FIRST"
            case overlap = "OVERLAP"
            case beginSecond = "BEGIN_SECOND"
            /// Never written: a file has `custom` and `offset` instead.
            case custom = "CUSTOM"
            
            init(from decoder: Decoder) throws {
                let raw = try decoder.singleValueContainer().decode(String.self)
                self = TransitionMode(rawValue: raw) ?? .overlap
            }
        }
    }
    
    // VideoSettings is serialized without Expose so we just serialize all fields directly
    struct VideoSettings: Codable {
        var videoWidth: Int
        var videoHeight: Int
        var frameRate: Int
        var crf: Int
        var bitrate: Int = 15
        var clipCap: Int
        var preset: String
        var tune: String
        var isStretchToFull: Bool
        var useHardwareAccel: Bool = true
        /// "ffmpeg" or "opengl". Old project JSON has no such field -> "ffmpeg" (matches Android loadSettings).
        var renderEngine: String = "ffmpeg"
        /// The file an export ends in (`ExportFormat`); nil in older projects = MP4. Same keys on Android and Desktop.
        var exportFormat: String? = nil
        /// How big an exported GIF gets (`ExportFormat.GifSize`).
        var exportGifSize: String? = nil
        /// "Use proxy clips": the preview plays the PreviewClips proxies instead of the originals. OFF by default (a proxy of a
        /// large clip is expensive): nil = never chosen = off. Shared with Android under this key.
        var proxyPreview: Bool? = nil
        /// The older key (inverted). Every older file carries it (false = on, the old default), so it can't tell a choice from a
        /// default and is no longer read; it is still written, in step with `proxyPreview`, for older builds. New settings: off.
        var noProxyPreview: Bool = true
        
        var useProxyPreview: Bool {
            get { proxyPreview ?? false }
            set { proxyPreview = newValue; noProxyPreview = !newValue }
        }
        
        init(videoWidth: Int, videoHeight: Int, frameRate: Int, crf: Int, clipCap: Int, preset: String, tune: String, isStretchToFull: Bool) {
            self.videoWidth = videoWidth
            self.videoHeight = videoHeight
            self.frameRate = frameRate
            self.crf = crf
            self.clipCap = clipCap
            self.preset = preset
            self.tune = tune
            self.isStretchToFull = isStretchToFull
        }
        
        init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            videoWidth = try c.decode(Int.self, forKey: .videoWidth)
            videoHeight = try c.decode(Int.self, forKey: .videoHeight)
            frameRate = try c.decode(Int.self, forKey: .frameRate)
            crf = try c.decode(Int.self, forKey: .crf)
            bitrate = try c.decodeIfPresent(Int.self, forKey: .bitrate) ?? 15
            clipCap = try c.decode(Int.self, forKey: .clipCap)
            preset = try c.decode(String.self, forKey: .preset)
            tune = try c.decode(String.self, forKey: .tune)
            isStretchToFull = try c.decodeIfPresent(Bool.self, forKey: .isStretchToFull) ?? false
            useHardwareAccel = try c.decodeIfPresent(Bool.self, forKey: .useHardwareAccel) ?? true
            renderEngine = try c.decodeIfPresent(String.self, forKey: .renderEngine) ?? "ffmpeg"
            exportFormat = try c.decodeIfPresent(String.self, forKey: .exportFormat)
            exportGifSize = try c.decodeIfPresent(String.self, forKey: .exportGifSize)
            noProxyPreview = try c.decodeIfPresent(Bool.self, forKey: .noProxyPreview) ?? false
            proxyPreview = try c.decodeIfPresent(Bool.self, forKey: .proxyPreview)
        }
    }
}

extension EditingView.TransitionClip {
    enum CodingKeys: String, CodingKey { case trackIndex, startTime, duration, effect, mode, offset, custom }
    
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let start = try c.decodeIfPresent(Float.self, forKey: .startTime) ?? 0
        let length = try c.decodeIfPresent(Float.self, forKey: .duration) ?? 0
        self.init(
            trackIndex: try c.decodeIfPresent(Int.self, forKey: .trackIndex) ?? 0,
            startTime: start,
            duration: length,
            effect: try c.decodeIfPresent(EditingView.EffectTemplate.self, forKey: .effect)
                ?? EditingView.EffectTemplate(style: "none", duration: Double(length), offset: Double(start)),
            mode: try c.decodeIfPresent(TransitionMode.self, forKey: .mode) ?? .overlap,
            offset: try c.decodeIfPresent(Float.self, forKey: .offset),
            custom: try c.decodeIfPresent(Bool.self, forKey: .custom) ?? false
        )
    }
}

