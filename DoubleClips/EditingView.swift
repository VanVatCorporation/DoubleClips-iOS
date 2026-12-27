import SwiftUI
import _AVKit_SwiftUI
import Combine
import UIKit

/// iOS equivalent of EditingActivity + layout-port/layout_editing.xml
/// Portrait layout with 3 main zones:
///   1. previewZone  – video preview + top bar + controller bar
///   2. editingZone  – timeline tracks + toolbar (300dp)
struct EditingView: View {
    let project: ProjectData
    let isPreview: Bool
    @Environment(\.dismiss) var dismiss
    
    // Playback engine
    @StateObject private var engine = EditingPlayer()
    @StateObject private var previewSession = PreviewEditSession()
    /// Ghost of the clip being long-press-dragged (nil = no drag). See EditingView+ClipDrag.swift.
    @State private var clipGhost: ClipGhost?
    /// The track area grows while something is dragged past its end.
    @ObservedObject private var edgeRoom = TimelineEdgeRoom.shared
    /// Where the long press that picked a clip up began, and whether the finger has since left it by the slop threshold (Desktop: CLIP_DRAG_SLOP_THRESHOLD_PIXEL).
    @State private var clipDragDown: CGPoint? = nil
    @State private var clipDragSlopPassed = false
    /// Group drag: the OTHER clips dragged together with `clipGhost` (the rest of a group / of a multi-selection).
    @State private var groupGhosts: [ClipGhost] = []
    /// What Cut wrote to the pasteboard: a paste of exactly that text moves the cut clips instead of copying them.
    @State private var pendingCutPayload: String?
    /// Track reorder (EditingView+TrackReorder.swift): grips shown / the track being dragged.
    /// The clip (A) whose end transition the transition panel is editing.
    @State private var transitionClipID: UUID?
    @State private var isReorderingTracks = false
    @State private var trackReorder: TrackReorderDrag?
    /// Selection rectangle being dragged on empty timeline space (EditingView+Marquee.swift).
    @State private var marquee: MarqueeState?
    
    // Undo/Redo — equivalent of EditingActivity's static `actionManager` (CommandManager)
    @StateObject private var commandManager = CommandManager()
    
    // Timeline state
    @StateObject private var timeline: Timeline = Timeline()
    /// Editing together with others on the local network (Live/LiveEditing.swift); does nothing unless the project was opened by joining.
    @StateObject private var live = LiveEditing()
    
    // Persistence (project.timeline) — see EditingView+Persistence.swift
    @Environment(\.scenePhase) private var scenePhase
    @State private var hasLoadedProject = false
    @State private var isReadingProject = false
    @State private var isOnScreen = false
    @State private var loadNote: String?
    /// "Process proxy clips on N clips?" (files, clips) while it is asked.
    @State private var proxyPrompt: (files: Int, clips: Int)?
    @State private var autosaveWork: DispatchWorkItem?
    @State private var selectedToolbar: ToolbarMode = .default
    @State private var selectedTrackID: UUID?
    @State private var selectedClipID: UUID?
    // Multi-select — equivalent of Android's `isClipSelectMultiple` + `selectedClips`
    @State private var isMultiSelectMode: Bool = false
    @State private var selectedClipIDs: Set<UUID> = []
    @State private var activeOverlay: OverlayType?
    /// The Crop / Zoom / Pan window (EditingView+CropWindow.swift) and the Mirror direction choice of the clip toolbar.
    @State private var showCropWindow = false
    @State private var showMotionTracking = false
    @State private var motionTrackingNote: String?
    @State private var showMirrorChoice = false
    
    // Zoom state
    @State private var pixelsPerSecond: CGFloat = 50.0
    @GestureState private var pinchScale: CGFloat = 1.0
    
    // Timeline scroll & center-offset (mirrors Android centerOffset mechanism)
    // centerOffset = (trackAreaWidth / 2) so that time=0 aligns with the fixed
    // center playhead when scrollOffset == 0.
    @State private var timelineScrollOffset: CGFloat = 0
    
    // File Importer state
    @State private var showFileImporter = false
    @State private var showLinkMedia = false             // media a project points at that is gone or changed (LinkMediaSheet)
    @State private var showMediaSource = false            // "Photos & Videos or Files?" for the Import / Add media buttons
    /// Clip and track files (EditingView+FileExchange.swift): the file waiting to be saved, the open sheet, and what it is for.
    @State private var jsonExport: JSONExport?
    /// Clip presets (ClipPresetsView.swift): the list, the clips being saved, and what the last one says.
    @State private var showPresets = false
    @State private var presetClips: [EditingView.Clip]?
    @State private var presetToast: String?
    @State private var showJSONImporter = false
    @State private var jsonImportKind: JSONImportKind = .clip
    @State private var fileExchangeNote: String?
    
    // Canvas paused alert
    @State private var isCanvasPaused: Bool = false
    
    // Export sheet (Android: ExportActivity) — see ExportSheetView.swift
    @State private var fileDrag: FileDrag?
    @State private var showExport = false
    /// Voiceover (EditingView+Voiceover.swift): the panel docked to the bottom, and the preview speed / direction a take
    /// set aside (a take always plays forward at normal speed).
    @StateObject private var voiceover = VoiceoverSession()
    @State private var showVoiceover = false
    @State private var voiceoverSavedSpeed: Double = 1
    @State private var voiceoverSavedReverse = false
    /// Project settings panel (Android: settingsButton) — see EditingView+ProjectSettings.swift.
    @State private var showProjectSettings = false
    /// Auto captions / Translate sheets (TextAi/): speech-to-text and translation of text clips, for signed-in accounts.
    @State private var textAiSheet: TextAiKind?
    /// What the captions sheet was told to use: kept while the editor is open, because choosing means leaving the sheet to select clips.
    @State private var captionPicks = CaptionPicks()
    /// Track waiting for the user to confirm its deletion (it still has clips).
    @State private var pendingTrackDeletion: UUID?
    /// Join (ClipCombiner): a join waiting for the person to pick a look, and the reason a join was refused.
    @State private var pendingJoin: ClipCombiner.Request?
    @State private var joinNotice: String?
    @State private var keyframeNotice: String?
    /// Android: keepPlayingWhenClipSelected. Off = playing with a clip selected plays only that clip.
    @AppStorage(Constants.PREF_KEEP_PLAYING_SELECTION_KEY) private var keepPlayingWithSelection = false
    
    enum ToolbarMode {
        case `default`, clip, track, clips
    }
    
    /// Pixels per second of the timeline. The editor uses the pinch zoom; the long-press preview on the Home tab (`isPreview`)
    /// has no playhead to scroll with, so it shows the WHOLE project: the duration is fitted to the width of the track area.
    private func timelinePPS(width: CGFloat) -> CGFloat {
        guard isPreview else { return pixelsPerSecond * pinchScale }
        let usable = max(width - Constants.TRACK_LABEL_WIDTH, 1)
        return usable / max(CGFloat(timeline.duration), 0.1)
    }
    
    /// How much smaller the long-press preview on the Home tab draws the editor: it is laid out at 1/scale of the card
    /// size and then scaled down, so every track, label and thumbnail ends up at this fraction of its editor size (0.75 = a quarter smaller).
    private static let previewScale: CGFloat = 0.75
    
    var body: some View {
        if isPreview {
            GeometryReader { card in
                editorBody
                    .frame(width: card.size.width / Self.previewScale, height: card.size.height / Self.previewScale)
                    .scaleEffect(Self.previewScale, anchor: .topLeading)
                    .frame(width: card.size.width, height: card.size.height, alignment: .topLeading)
                    .clipped()
            }
            .allowsHitTesting(false)
        } else {
            editorBody.modifier(LiveMessages(live: live))
        }
    }
    
    /// The home-indicator strip's height (0 on iPhones with a home button). The editor ignores the safe area, so it is read from the window.
    private static var homeIndicatorHeight: CGFloat {
        let window = UIApplication.shared.connectedScenes
            .compactMap { $0 as? UIWindowScene }
            .flatMap { $0.windows }
            .first { $0.isKeyWindow }
        return window?.safeAreaInsets.bottom ?? 0
    }
    
    /// The toolbar is drawn (it is not in the Home preview, which has no tools).
    private var hasToolbarZone: Bool { !isPreview }
    
    private var proxyPromptMessage: String {
        let count: Int32 = Int32(proxyPrompt?.clips ?? 0)
        return Lf("Proxy clips will be made for %d clip(s) so the preview plays smoothly. Without them \"Use proxy clips\" is turned off.", count)
    }
    
    /// One "finish your project" reminder about a day later (AppNotifications), if there is something in this project. An
    /// export of it cancels the reminder; so does coming back.
    private func scheduleReminderOnLeaving() {
        guard !isPreview, timeline.tracks.contains(where: { !$0.clips.isEmpty }) else { return }
        AppNotifications.shared.scheduleProjectReminder(project: project)
    }

    private var editorBodyA: some View {
        GeometryReader { geo in
            VStack(spacing: 0) {
                
                // ── PREVIEW ZONE ──────────────────────────────────────────────
                // Fills all space above the editing zone. The Home preview has no canvas: the timeline gets the whole card.
                if !isPreview {
                ZStack {
                    Color.black // Video canvas background
                    
                    VStack(spacing: 0) {
                        if !isPreview {
                            // ── Top Bar (50dp) ─────────────────────────────────
                            // android:id="top_bar" height=50dp
                            HStack(spacing: 0) {
                                // Back button (android:id="backButton")
                                Button(action: { dismiss() }) {
                                    Image(systemName: "chevron.backward")
                                        .font(.system(size: 20, weight: .medium))
                                        .foregroundColor(.white)
                                        .frame(width: 50, height: 50)
                                }
                                
                                // Settings button (android:id="settingsButton")
                                Button(action: { showProjectSettings = true }) {
                                    Image(systemName: "display")
                                        .font(.system(size: 20))
                                        .foregroundColor(.white)
                                        .frame(width: 50, height: 50)
                                }
                                
                                Spacer()
                                
                                // Center canvas info (android:id="textCanvasControllerInfo")
                                Text(project.projectTitle)
                                    .font(.system(size: 15, weight: .bold))
                                    .foregroundColor(.white)
                                    .lineLimit(1)
                                
                                Spacer()
                                
                                // Export button (android:id="exportButton")
                                Button(action: { launchExport() }) {
                                    Text("EXPORT")
                                        .font(.system(size: 14, weight: .bold))
                                        .foregroundColor(.white)
                                        .padding(.horizontal, 14)
                                        .padding(.vertical, 8)
                                        .background(Color.mdPrimary)
                                        .cornerRadius(8)
                                }
                                .padding(.trailing, 12)
                            }
                            .frame(height: 50)
                            .background(Color.black.opacity(0.5))
                        }
                        
                        // ── Video Preview Area ─────────────────────────────────
                        ZStack {
                            // Native AVPlayer Renderer
                            if engine.player.currentItem != nil {
                                VideoPlayer(player: engine.player)
                                    .disabled(true) // Hide native controls
                            } else {
                                VStack(spacing: 12) {
                                    Image(systemName: "film.stack")
                                        .font(.system(size: 56))
                                        .foregroundColor(.white.opacity(0.3))
                                    Text("Add media to begin")
                                        .font(.system(size: 16))
                                        .foregroundColor(.white.opacity(0.4))
                                }
                            }
                        
                            // Paused canvas alert (android:id="pausedCanvasAlertPanel")
                            if isCanvasPaused {
                                ZStack {
                                    Color.gray.opacity(0.85)
                                    VStack(spacing: 12) {
                                        Text("Canvas was paused to save resource.")
                                            .font(.system(size: 15))
                                            .foregroundColor(.white)
                                            .multilineTextAlignment(.center)
                                        Button("Resume") {
                                            isCanvasPaused = false
                                        }
                                        .buttonStyle(.borderedProminent)
                                    }
                                    .padding()
                                }
                            }
                        }
                        // The canvas gets the room BETWEEN the bars: drawn under them, a tall (portrait) video ran under the
                        // title bar and the play controls. Sized before the overlays, so the move / pinch layer maps onto the same area.
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                        // On-canvas move / pinch / twist + selection box (Android: ClipRenderer gestures)
                        .overlay(
                            Group {
                                if engine.player.currentItem != nil {
                                    PreviewInteractionLayer(
                                        timeline: timeline,
                                        selectedClipID: selectedClipID,
                                        playhead: Float(engine.currentTime),
                                        settings: engine.settings,
                                        commandManager: commandManager,
                                        session: previewSession,
                                        onSelect: { selectingClip($0) },
                                        onLiveChange: { engine.refreshFrame() },
                                        onChanged: { rebuildPreview() }
                                    )
                                }
                            }
                        )
                        // CapCut's "Applying 1 feature..." badge and the green "applied" message (EditingView+Reverse.swift)
                        .overlay(alignment: .topLeading) {
                            VStack(alignment: .leading, spacing: 8) {
                                LiveChip(live: live)          // not in the top bar: the Dynamic Island covers its middle
                                ProcessingBadge()
                            }
                            .padding(10)
                        }
                        
                        if !isPreview {
                            // ── Controller Bar (40dp) ──────────────────────────
                            // android:id="controller_bar" height=40dp
                            // Undo | Play/Pause (center) | Redo
                            HStack {
                                // Undo (android:id="undoButton")
                                Button(action: { performUndo() }) {
                                    Image(systemName: "arrow.uturn.backward")
                                        .font(.system(size: 22))
                                        .foregroundColor(commandManager.canUndo ? .white : .white.opacity(0.3))
                                        .frame(width: 40, height: 40)
                                }
                                .disabled(!commandManager.canUndo)
                                
                                Spacer()
                                
                                // Play/Pause (android:id="playPauseButton", centered)
                                Button(action: {
                                    // While a voiceover take runs, the play button ends the take (as the record button does).
                                    if voiceover.isRecording { voiceover.stopFromEditor() }
                                    else { engine.togglePlayPause(window: selectedClipPlaybackWindow()) }
                                }) {
                                    Image(systemName: engine.isPlaying ? "pause.circle.fill" : "play.circle.fill")
                                        .font(.system(size: 36))
                                        .foregroundColor(.white)
                                        .frame(width: 40, height: 40)
                                }
                                
                                Spacer()
                                
                                // Redo (android:id="redoButton")
                                Button(action: { performRedo() }) {
                                    Image(systemName: "arrow.uturn.forward")
                                        .font(.system(size: 22))
                                        .foregroundColor(commandManager.canRedo ? .white : .white.opacity(0.3))
                                        .frame(width: 40, height: 40)
                                }
                                .disabled(!commandManager.canRedo)
                            }
                            .frame(height: 40)
                            .padding(.horizontal, 16)
                            .background(Color.black.opacity(0.5))
                            // the two level bars of what is playing, left of the play button's row
                            .overlay(alignment: .leading) {
                                AudioLevelMeterView()
                                    .padding(.leading, 16 + 40 + 8)
                                    .allowsHitTesting(false)
                            }
                        }
                    }
                }
                }
                
                // ── EDITING ZONE (300dp) ──────────────────────────────────────
                // android:id="editingZone" height=300dp, alignParentBottom
                VStack(spacing: 0) {
                // Project files: a panel ABOVE the timeline (the preview gives way), so the timeline stays in view and a file can be
                // dragged onto the track it should go to.
                if !isPreview, activeOverlay == .projectFiles {
                    filesPanel
                        .frame(height: min(Self.filesPanelHeight, max(170, geo.size.height - (300 + Self.homeIndicatorHeight) - 200)))
                        .transition(.move(edge: .bottom))
                }
                ZStack(alignment: .bottom) {
                    VStack(spacing: 0) {
                    
                    // ── Editing Track Zone ─────────────────────────────────
                    // android:id="editingTrackZone" fills above editingToolsZone
                    VStack(spacing: 0) {
                        
                        // ── Timestamp Bar (20dp) ───────────────────────────
                        // android:id="timestampBar"
                        HStack {
                            Text(formatTime(engine.currentTime))
                                .font(.system(size: 12, design: .monospaced))
                                .foregroundColor(.white.opacity(0.8))
                            Spacer()
                            if isReorderingTracks {
                                Text("Drag ≡ to reorder · lower tracks draw on top")
                                    .font(.system(size: 10, weight: .semibold))
                                    .foregroundColor(Color.mdPrimary)
                                    .lineLimit(1)
                                    .minimumScaleFactor(0.7)
                                Spacer()
                            }
                            Text(formatTime(Double(timeline.duration)))
                                .font(.system(size: 12, design: .monospaced))
                                .foregroundColor(.white.opacity(0.8))
                        }
                        .frame(height: 20)
                        .padding(.horizontal, 8)
                        .background(Color(hex: "#1A1A1A"))
                        
                        // ── Timeline Area ──────────────────────────────────
                        // android:id="timelineArea"
                        // Layout: fixed ruler on top, then ONE vertical scroll
                        // containing HStack(labels col | horizontal tracks scroll)
                        // This mirrors Android: trackInfoLayout and timelineTracksContainer
                        // share the same vertical ScrollView parent.
                        VStack(spacing: 0) {
                            // ── Ruler row — fixed, not part of vertical scroll ──
                            HStack(spacing: 0) {
                                // Was a blank spacer; now the reorder toggle (grips are hidden unless asked for).
                                Button(action: { toggleTrackReorder() }) {
                                    Image(systemName: isReorderingTracks ? "checkmark" : "arrow.up.arrow.down")
                                        .font(.system(size: 11, weight: .bold))
                                        .foregroundColor(isReorderingTracks ? Color.mdPrimary : .white.opacity(0.7))
                                        .frame(width: Constants.TRACK_LABEL_WIDTH, height: 20)
                                        .background(Color(hex: "#1A1A1A"))
                                        .contentShape(Rectangle())
                                }
                                .disabled(timeline.tracks.count < 2 && !isReorderingTracks)
                                .opacity(timeline.tracks.count < 2 && !isReorderingTracks ? 0.35 : 1)
                                TimelineRulerView(
                                    currentTime: engine.currentTime,
                                    totalDuration: Double(timeline.duration),
                                    pps: timelinePPS(width: geo.size.width),
                                    fitted: isPreview
                                )
                                .frame(width: max(0, geo.size.width - Constants.TRACK_LABEL_WIDTH), height: 20)
                            }
                            .frame(height: 20)
                            
                            // ── Shared vertical scroll ──────────────────────────
                            // Both label col and track rows scroll together
                            ScrollView(.vertical, showsIndicators: false) {
                                HStack(spacing: 0) {
                                    // Track Info Column (50dp) — android:id="trackInfoScroll" / trackInfoLayout
                                    VStack(spacing: 0) {
                                        ForEach(Array(timeline.tracks.enumerated()), id: \.element.id) { index, track in
                                            TrackLabelView(
                                                track: track,
                                                showGrip: isReorderingTracks,
                                                isDragging: trackReorder?.trackID == track.id,
                                                onDragChanged: { translation in trackReorderChanged(track, translation: translation) },
                                                onDragEnded: { trackReorderEnded() },
                                                onToggleMute: {
                                                    // One undo step; the track's sound leaves (or rejoins) the preview and the export.
                                                    let was = track.muted
                                                    commandManager.execute(GenericCommand(
                                                        description: L(was ? "Unmute track" : "Mute track"),
                                                        undo: { track.muted = was; rebuildPreview() },
                                                        redo: { track.muted = !was; rebuildPreview() }))
                                                }
                                            )
                                            .offset(y: reorderOffset(forRowAt: index))
                                            .animation(reorderAnimation(for: track), value: reorderOffset(forRowAt: index))
                                            .zIndex(trackReorder?.trackID == track.id ? 1 : 0)
                                        }
                                        // Add-track button at bottom — matches Android addNewTrackButton position
                                        Button(action: { addTrack() }) {
                                            Image(systemName: "plus")
                                                .font(.system(size: 20, weight: .bold))
                                                .foregroundColor(.white)
                                                .frame(width: Constants.TRACK_LABEL_WIDTH, height: Constants.TRACK_HEIGHT)
                                                .background(Color(hex: "#222222"))
                                        }
                                    }
                                    .frame(width: Constants.TRACK_LABEL_WIDTH)
                                    .background(Color(hex: "#1A1A1A"))
                                    
                                    // Horizontal scroll for clip rows — android:id="trackHorizontalScrollView"
                                    // centerOffset = half the track-area width (geo.size.width - Constants.TRACK_LABEL_WIDTHdp label col)
                                    // Mirrors Android: prepend a leading spacer so time=0 lands under the
                                    // fixed center playhead when scrollOffset == 0.
                                    //
                                    // NOTE: previously this used SwiftUI's ScrollView + a GeometryReader/
                                    // PreferenceKey trick to read the scroll offset. That combo does not
                                    // reliably re-fire on every frame of an interactive drag (especially
                                    // nested inside another ScrollView), which is why the time readout and
                                    // ruler appeared frozen while the content visibly scrolled. Swapped for
                                    // a thin UIScrollView wrapper (TrackingHScrollView below), whose
                                    // scrollViewDidScroll fires every frame, guaranteed.
                                    // The Home preview starts at the left edge: no half-screen of blank before time 0.
                                    let centerOffset = isPreview ? 0 : (geo.size.width - Constants.TRACK_LABEL_WIDTH) / 2
                                    let effectivePPS = timelinePPS(width: geo.size.width)
                                    // Content width tied to timeline.duration (same basis the ruler uses),
                                    // NOT to however wide the clips happen to be. This keeps the
                                    // scrollable range and the ruler in sync, and guarantees there's
                                    // always enough width to scroll to the actual end of the timeline.
                                    // A voiceover take may run past the end of the timeline: the track area grows with it.
                                    let liveEnd = voiceover.liveTrack != nil ? Double(voiceover.liveStart) + voiceover.liveSeconds + 2 : 0
                                    let trackContentWidth = max(geo.size.width - Constants.TRACK_LABEL_WIDTH,
                                                                CGFloat(max(Double(timeline.duration), liveEnd, edgeRoom.seconds)) * effectivePPS)
                                    let scrollableContentWidth = trackContentWidth + centerOffset * 2
                                    let contentHeight = CGFloat(timeline.tracks.count + 1 + phantomRowCount) * Constants.TRACK_HEIGHT

                                    TrackingHScrollView(
                                        offset: Binding(
                                            get: { timelineScrollOffset },
                                            set: { newValue in
                                                // Raw contentOffset.x already lines up correctly with
                                                // time=0 at the fixed center playhead: the leading
                                                // centerOffset padding on the content does that job, so
                                                // no further +/- centerOffset adjustment belongs here.
                                                // (An earlier version of this code subtracted centerOffset,
                                                // which created a dead zone where the readout clamped to
                                                // 00:00 before the content had actually scrolled that far —
                                                // the playhead would sit inside the first clip instead of
                                                // at its left edge.)
                                                let clampedOffset = max(0, newValue)
                                                timelineScrollOffset = clampedOffset
                                                if !engine.isPlaying {
                                                    engine.scrub(to: Double(clampedOffset / effectivePPS))
                                                }
                                            }
                                        ),
                                        contentWidth: scrollableContentWidth,
                                        contentHeight: contentHeight,
                                        onDragBegin: {
                                            // Android equivalent: handleEditZoneInteraction's
                                            // ACTION_MOVE handler calling stopPlayback(true) the
                                            // instant the user starts dragging the timeline while
                                            // playing. Scrubbing takes over from playback rather
                                            // than being silently ignored.
                                            engine.pause()
                                        },
                                        onUserScroll: { rawOffset in
                                            // Android: pumpDecoderAudioSeek / desktop: requestAudioBurst.
                                            // Only fires for the user's own drag, so programmatic offset
                                            // syncs (playback, seeks after import) stay silent.
                                            engine.playScrubBurst(at: Double(max(0, rawOffset) / effectivePPS))
                                        },
                                        onUserScrollEnd: { engine.endScrub() },
                                        onLongPress: { phase, point in
                                            handleClipLongPress(phase, at: point, centerOffset: centerOffset, pps: effectivePPS)
                                        },
                                        // A finger near an edge scrolls the timeline while the rectangle is being drawn or a clip
                                        // is moved (not from the long press alone: the clip may lie at the edge).
                                        edgeScrollSpeed: { marquee != nil ? 840 * TimelineEdge.chosenSpeed : clipGhost != nil && clipDragSlopPassed ? TimelineEdge.dragSpeed : 0 }
                                    ) {
                                        LazyVStack(alignment: .leading, spacing: 0) {
                                            ForEach(Array(timeline.tracks.enumerated()), id: \.element.id) { index, track in
                                                TrackRowView(
                                                    track: track,
                                                    isSelected: selectedTrackID == track.id,
                                                    selectedClipID: selectedClipID,
                                                    selectedClipIDs: selectedClipIDs,
                                                    pps: effectivePPS,
                                                    rowWidth: trackContentWidth,
                                                    timeline: timeline,
                                                    currentTime: Float(engine.currentTime),
                                                    draggingClipIDs: draggingClipIDs,
                                                    media: ClipMediaContext(projectPath: project.projectPath,
                                                                            scrollOffset: timelineScrollOffset,
                                                                            viewportWidth: geo.size.width - Constants.TRACK_LABEL_WIDTH,
                                                                            centerOffset: centerOffset),
                                                    frameRate: projectFrameRate,
                                                    onClipTap: { clip in selectingClip(clip) },
                                                    onTap: { selectingTrack(track) },
                                                    onClipMoved: { rebuildPreview() },
                                                    onClipTrimmed: { clip, old, new in
                                                        // The handle drag already applied `new`; the command makes it one undo step.
                                                        commandManager.execute(GenericCommand(
                                                            description: "Trim: \(clip.clipName)",
                                                            undo: { clip.apply(trim: old); rebuildPreview() },
                                                            redo: { clip.apply(trim: new); rebuildPreview() }))
                                                    },
                                                    onClipDragBegin: { engine.pause() },
                                                    onKeyframeTap: { time in
                                                        engine.pause()
                                                        engine.seek(to: Double(max(0, time)))
                                                    },
                                                    onCurveEdit: { clip, before, after, name in
                                                        // The gesture already applied `after`; the command makes it one undo step.
                                                        guard before != after else { return }
                                                        commandManager.execute(GenericCommand(
                                                            description: "\(name): \(clip.clipName)",
                                                            undo: { before.restore(clip); rebuildPreview() },
                                                            redo: { after.restore(clip); rebuildPreview() }))
                                                    },
                                                    showKnots: selectedClipID == nil && selectedClipIDs.isEmpty
                                                        && !isReorderingTracks && clipGhost == nil,
                                                    onKnotTap: { clip in openTransition(for: clip) }
                                                )
                                                .offset(y: reorderOffset(forRowAt: index))
                                                .animation(reorderAnimation(for: track), value: reorderOffset(forRowAt: index))
                                                .zIndex(trackReorder?.trackID == track.id ? 1 : 0)
                                            }
                                            // Blank spacer track — android:id="addNewTrackBlankTrackSpacer"
                                            Color(hex: "#222222")
                                                .frame(width: trackContentWidth, height: Constants.TRACK_HEIGHT)
                                                .onTapGesture { addTrack() }
                                            // Rows a dragged group would land on past the last track: blank while it hangs there.
                                            ForEach(0..<phantomRowCount, id: \.self) { _ in
                                                Color(hex: "#222222")
                                                    .frame(width: trackContentWidth, height: Constants.TRACK_HEIGHT)
                                                    .opacity(0.6)
                                                    .allowsHitTesting(false)
                                            }
                                        }
                                        // Ghost lives in the same coordinate space as the rows (origin = time 0
                                        // of the track area), so it is positioned by time + track.
                                        .overlay(alignment: .topLeading) {
                                            if let ghost = clipGhost {
                                                ClipGhostView(ghost: ghost, pps: effectivePPS,
                                                              media: ClipMediaContext(projectPath: project.projectPath,
                                                                                      scrollOffset: timelineScrollOffset,
                                                                                      viewportWidth: geo.size.width - Constants.TRACK_LABEL_WIDTH,
                                                                                      centerOffset: centerOffset))
                                            }
                                            ForEach(Array(groupGhosts.enumerated()), id: \.offset) { _, companion in
                                                ClipGhostView(ghost: companion, pps: effectivePPS,
                                                              media: ClipMediaContext(projectPath: project.projectPath,
                                                                                      scrollOffset: timelineScrollOffset,
                                                                                      viewportWidth: geo.size.width - Constants.TRACK_LABEL_WIDTH,
                                                                                      centerOffset: centerOffset))
                                            }
                                            if let row = voiceover.liveTrack {
                                                // The voiceover take as it grows (row trackCount is the blank row: a new track).
                                                let left = Double((timelineScrollOffset - centerOffset) / effectivePPS)
                                                VoiceoverLiveClipView(start: voiceover.liveStart, seconds: voiceover.liveSeconds,
                                                                      peaks: voiceover.livePeaks, pps: effectivePPS,
                                                                      visibleFrom: left,
                                                                      visibleTo: left + Double((geo.size.width - Constants.TRACK_LABEL_WIDTH) / effectivePPS))
                                                    .offset(y: CGFloat(row) * Constants.TRACK_HEIGHT + Constants.TRACK_CLIP_INSET)
                                            }
                                            if let m = marquee {
                                                // Overlay origin = time 0 (the centerOffset padding is applied after this overlay).
                                                MarqueeRectView(rect: m.rect.offsetBy(dx: -centerOffset, dy: 0))
                                            }
                                        }
                                        // ─── centerOffset leading + trailing padding ───────────────
                                        // Equivalent to Android's start/end spacer Views of width=centerOffset.
                                        // Leading padding means scrollOffset==0 puts time=0 at the center
                                        // playhead; matching trailing padding means you can keep scrolling
                                        // until the very end of the timeline reaches the center playhead too.
                                        .padding(.leading, centerOffset)
                                        .padding(.trailing, centerOffset)
                                    }
                                    .frame(width: max(0, geo.size.width - Constants.TRACK_LABEL_WIDTH), height: max(0, contentHeight))
                                    .simultaneousGesture(
                                        MagnificationGesture()
                                            .updating($pinchScale) { currentState, gestureState, _ in
                                                gestureState = currentState
                                            }
                                            .onEnded { scale in
                                                let newScale = pixelsPerSecond * scale
                                                pixelsPerSecond = max(10, min(newScale, 800))
                                            }
                                    )
                                    .background(Color(hex: "#111111"))
                                }
                            }
                            // Android: timelineScroll.requestDisallowInterceptTouchEvent(true) for the
                            // duration of the drag, so vertical finger movement picks a track instead of
                            // scrolling the track list.
                            .scrollDisabled(clipGhost != nil || trackReorder != nil || marquee != nil)
                        }
                        // Overlay playhead on top of the whole timeline area.
                        // NOTE: alignment: .center here would center the line over the FULL
                        // width including the 50pt label column on the left — but the ruler
                        // and track content only occupy the area to the right of that column,
                        // whose true center is 50 + (trackAreaWidth / 2), not width / 2. That
                        // mismatch (25pt off with a 50pt column) was the playhead misalignment.
                        .overlay(
                            Rectangle()
                                .fill(Color.red)
                                .frame(width: 2)
                                .offset(x: Constants.TRACK_LABEL_WIDTH + (geo.size.width - Constants.TRACK_LABEL_WIDTH) / 2)
                                .opacity(isPreview ? 0 : 1)             // the fitted Home preview has no playhead
                                .allowsHitTesting(false),
                            alignment: .leading
                        )
                    }
                    .frame(maxHeight: .infinity)
                    
                    // Editing Tools Zone (60dp) ──────────────────────────
                    // android:id="editingToolsZone" height=60dp, alignParentBottom
                    // Toolbar switches based on selection context
                        
                        if(!isPreview)
                        {
                            Group {
                                switch selectedToolbar {
                                case .default:
                                    DefaultToolbarView(
                                        onAddTrack: { addTrack() },
                                        onSplit: { splitAtPlayhead() },
                                        onFiles: { openProjectFiles() },
                                        onImport: { showMediaSource = true },
                                        onImportTrack: { jsonImportKind = .track; showJSONImporter = true },
                                        onPaste: { pasteFromClipboard() },
                                        onPresets: { showPresets = true },
                                        onVoiceover: { openVoiceover() },
                                        onCaptions: { openTextAi(.captions) },
                                        onTranslate: { openTextAi(.translate) }
                                    )
                                case .clip:
                                    ClipToolbarView(
                                        onDelete: { deleteSelectedClip() },
                                        onSplit: { splitSelectedClip() },
                                        canJoin: joinPairAtPlayhead() != nil,
                                        onJoin: { joinAtPlayhead() },
                                        onClone: { cloneSelectedClip() },
                                        onCopy: { copySelection() },
                                        onCut: { cutSelection() },
                                        onPaste: { pasteFromClipboard() },
                                        onEdit: { openClipEditor() },
                                        onMask: { openMaskEditor() },
                                        onBlend: { openBlendEditor() },
                                        onCrop: { openCropEditor() },
                                        onTracking: { openMotionTracking() },
                                        onBackground: { openBackgroundEditor() },
                                        onMotion: { openMotionEditor() },
                                        onAdjust: { openColorEditor() },
                                        onSpeed: { openSpeedEditor() },
                                        onAudio: { openAudioEditor() },
                                        canDetachAudio: canDetachAudio(selectedClip),
                                        onDetachAudio: { detachAudioFromSelectedClip() },
                                        onReverse: { reverseSelectedClip() },
                                        onFreeze: { freezeSelectedClip() },
                                        onMirror: { showMirrorChoice = true },
                                        onRotate: { rotateSelectedClip() },
                                        onMultiToggle: { toggleMultiSelect() },
                                        onKeyframe: { addKeyframeToSelectedClip() },
                                        canCopyKeys: !(selectedClip?.keyframes.keyframes.isEmpty ?? true),
                                        onCopyKeys: { copyKeyframes() },
                                        onPasteKeys: { pasteKeyframes() },
                                        onRestate: { restateSelectedClip() },
                                        onCaptions: { openTextAi(.captions) },
                                        onTranslate: { openTextAi(.translate) },
                                        onSavePreset: { savePreset() },
                                        onExport: { exportSelectedClipsFile() }
                                    )
                                case .track:
                                    TrackToolbarView(
                                        onAddMedia: { showMediaSource = true },
                                        onDeleteTrack: { deleteSelectedTrack() },
                                        onSplit: { splitAtPlayhead() },
                                        onAddText: { addTextClip() },
                                        onAddEffect: { addEffectClip() },
                                        onSelectAll: { selectAllInTrack() },
                                        onAutoSnap: { autoSnapTrack() },
                                        onCopy: { copySelection() },
                                        onPaste: { pasteFromClipboard() },
                                        onDuplicate: { duplicateSelectedTrack() },
                                        onImportClip: { jsonImportKind = .clip; showJSONImporter = true },
                                        onExportTrack: { exportSelectedTrackFile() }
                                    )
                                case .clips:
                                    ClipsToolbarView(
                                        canGroup: selectedClipIDs.count >= 2,
                                        canUngroup: !ungroupPlan().isEmpty,
                                        onGroup: { groupSelectedClips() },
                                        onUngroup: { ungroupSelectedClips() },
                                        canJoin: selectedClipIDs.count == 2,
                                        onJoin: { joinSelectedClips() },
                                        onDelete: { deleteSelectedClips() },
                                        onClone: { cloneSelectedClips() },
                                        onCopy: { copySelection() },
                                        onCut: { cutSelection() },
                                        onPaste: { pasteFromClipboard() },
                                        onMultiToggle: { toggleMultiSelect() },
                                        onProperties: { openForSeveral(.multiProperties) },
                                        onPanel: { openForSeveral($0) },
                                        onPasteKeys: { pasteKeyframes() },
                                        onRestate: { restateSelectedClips() },
                                        onCaptions: { openTextAi(.captions) },
                                        onTranslate: { openTextAi(.translate) },
                                        onSavePreset: { savePreset() },
                                        onExport: { exportSelectedClipsFile() }
                                    )
                                }
                            }
                            .frame(height: 60)
                            // The editor ignores the safe area, so the toolbar would sit right on the home-indicator strip, where a
                            // sideways swipe is grabbed by the system's edge gesture: keep it above the strip.
                            .padding(.bottom, Self.homeIndicatorHeight)
                            .background(Color(hex: "#1A1A1A"))
                        }
                        
                }
                
                // Specific Edit Overlays (slides up over editingZone)
                if let overlayType = activeOverlay {
                    if overlayType == .transition {
                        if let a = timeline.tracks.flatMap({ $0.clips }).first(where: { $0.id == transitionClipID }),
                           let track = timeline.tracks.first(where: { $0.clips.contains(where: { $0.id == a.id }) }),
                           let b = TransitionPlan.adjacentPairs(in: track.clips).first(where: { $0.a.id == a.id })?.b {
                            TransitionPanel(
                                clipA: a, clipB: b, track: track,
                                commandManager: commandManager,
                                onChanged: { rebuildPreview() },
                                onPlay: { time in
                                    engine.pause()
                                    engine.seek(to: Double(time))
                                    engine.togglePlayPause()
                                },
                                onClose: { withAnimation { activeOverlay = nil } }
                            )
                        } else {
                            // The clips moved apart or were removed: nothing left to edit.
                            Color.clear.onAppear { withAnimation { activeOverlay = nil } }
                        }
                    } else if overlayType == .projectFiles {
                        EmptyView()     // drawn ABOVE the timeline (see filesPanel), so a file can be dragged onto a track
                    } else {
                        let selectedClip = timeline.tracks.flatMap({ $0.clips }).first(where: { $0.id == selectedClipID })
                        SpecificEditOverlay(
                            type: overlayType,
                            clip: selectedClip,
                            clips: overlayType == .adjust ? allClips() : [],
                            selected: isMultiSelectMode ? allClips().filter { selectedClipIDs.contains($0.id) } : [],
                            commandManager: commandManager,
                            projectPath: project.projectPath,
                            playhead: Float(engine.currentTime),
                            frameRate: projectFrameRate,
                            onChanged: { commandManager.refresh { rebuildPreview() } }      // once for a step of many clips
                        ) {
                            withAnimation { activeOverlay = nil }
                        }
                    }
                }
            }
            .frame(height: isPreview ? nil : 300 + (hasToolbarZone ? Self.homeIndicatorHeight : 0))
            .background(Color(hex: "#111111"))
            // The root ignores every safe area, so the keyboard never moves the panel by itself: lift it while an overlay is open.
            // Not for Project files: that panel is above this zone, already clear of the keyboard, and the lifted timeline would cover it.
            .keyboardLift(enabled: activeOverlay != nil && activeOverlay != .projectFiles)
                }
            }
        }
        
        // Like a game: the first swipe up from the bottom edge only shows the home indicator, a second one goes home. Only here, so a
        // sideways swipe on the toolbar or a drag near the bottom edge is not taken for the system gesture by accident.
        .deferBottomSystemGesture(!isPreview)
        // The chip that follows the finger while a file is dragged out of the Project Files panel.
        .overlay {
            ZStack {
                if let drag = fileDrag {
                    HStack(spacing: 6) {
                        Image(systemName: drag.symbol).font(.system(size: 12, weight: .bold))
                        Text(verbatim: drag.name).font(.system(size: 12, weight: .semibold)).lineLimit(1)
                    }
                    .foregroundColor(.white)
                    .padding(.horizontal, 10).padding(.vertical, 6)
                    .background(Capsule().fill(Color.mdPrimary))
                    .shadow(radius: 4)
                    .frame(maxWidth: 220)
                    .position(x: drag.point.x, y: drag.point.y - 44)
                }
            }
            .allowsHitTesting(false)
        }
        .navigationBarBackButtonHidden(true)
        .toolbar(.hidden, for: .tabBar) // Hide Tab Bar if present
        .edgesIgnoringSafeArea(.all)
        
        .ignoresSafeArea()
        .navigationBarHidden(true)
        .statusBarHidden(true)
        .allowsHitTesting(hasLoadedProject)     // nothing to edit until the project is read
        .onAppear {
            isOnScreen = true
            if !isPreview { FreezeWatch.shared.start() }
            openProject()
        }
        .overlay(alignment: .bottom) {
            if showVoiceover && !isPreview {
                VoiceoverPanelView(session: voiceover, onClose: { closeVoiceover() })
                    .padding(.horizontal, 8)
                    .padding(.bottom, Self.homeIndicatorHeight + 4)
                    .transition(.move(edge: .bottom).combined(with: .opacity))
            }
        }
        .onDisappear {
            isOnScreen = false
            FreezeWatch.shared.stop()
            voiceover.shutdown()
            live.leave()
            saveNow()
            EditorActivity.shared.stop()
            engine.releaseAudio()
            scheduleReminderOnLeaving()
            if !isPreview {
                MediaLinks.activeProject = nil
                MediaLinks.close(project.projectPath)
            }
        }
        // Playback drives the ruler through engine.currentTime, but the track area is a
        // UIScrollView whose offset only ever came from the user's finger: while playing, the
        // ruler advanced and the clips stood still. Feed the playhead into the scroll offset
        // (same formula as scrubbing, inverted: offset = time * pixelsPerSecond).
        .onChange(of: engine.currentTime) { time in
            // While playing, and once when a stop moved the playhead onto a frame (see `settleOnFrame`).
            guard engine.isPlaying || voiceover.isRecording || engine.consumeScrollSync() else { return }
            timelineScrollOffset = CGFloat(time) * (pixelsPerSecond * pinchScale)
        }
    }
    
    /// The second half of the editor's modifier chain, split from `editorBodyA` so the compiler can type-check each half in reasonable time.
    private var editorBody: some View {
        editorBodyA
        .onChange(of: scenePhase) { phase in
            if phase == .active { if isOnScreen, !isPreview { FreezeWatch.shared.start() } } else { FreezeWatch.shared.stop() }
            if phase != .active { saveNow() }   // Android saves in onPause/onStop too
            // Leaving the app from the editor counts as leaving the editor; coming back cancels the reminder again.
            if phase == .background { scheduleReminderOnLeaving() }
            if phase == .active && !isPreview { AppNotifications.shared.cancelProjectReminder(); live.wake() }
        }
        .alert("Process proxy clips?", isPresented: Binding(get: { proxyPrompt != nil }, set: { if !$0 { proxyPrompt = nil } })) {
            Button("Process") { proxyPrompt = nil; ProxyManager.shared.processMissing() }
            Button("Don't use proxy", role: .cancel) { proxyPrompt = nil; turnProxyOff() }
        } message: {
            Text(proxyPromptMessage)
        }
        .alert("Project recovered", isPresented: Binding(get: { loadNote != nil }, set: { if !$0 { loadNote = nil } })) {
            Button("OK", role: .cancel) { }
        } message: {
            Text(L(loadNote ?? ""))
        }
        .fullScreenCover(isPresented: $showCropWindow) {
            if let clip = selectedClip {
                ClipCropWindow(clip: clip, commandManager: commandManager, projectPath: project.projectPath, frameRate: projectFrameRate,
                               onChanged: { engine.refreshFrame() }, onClose: { showCropWindow = false; rebuildPreview() })
            }
        }
        .fullScreenCover(isPresented: $showMotionTracking) {
            if let clip = selectedClip {
                MotionTrackWindow(clip: clip, targets: MotionTrackApply.targets(timeline, clip), stage: motionTrackStage, startTime: Float(engine.currentTime),
                                  commandManager: commandManager, projectPath: project.projectPath,
                                  onChanged: { engine.refreshFrame() }, onClose: { showMotionTracking = false; rebuildPreview() })
            }
        }
        .alert(L("Paste keyframes"), isPresented: Binding(get: { keyframeNotice != nil }, set: { if !$0 { keyframeNotice = nil } })) {
            Button("OK", role: .cancel) {}
        } message: { Text(keyframeNotice ?? "") }
        .alert(L("Motion tracking"), isPresented: Binding(get: { motionTrackingNote != nil }, set: { if !$0 { motionTrackingNote = nil } })) {
            Button(L("OK"), role: .cancel) { }
        } message: { Text(L(motionTrackingNote ?? "")) }
        .confirmationDialog(L("Mirror"), isPresented: $showMirrorChoice, titleVisibility: .visible) {
            Button(L("Mirror left / right")) { mirrorSelectedClip(horizontal: true) }
            Button(L("Mirror top / bottom")) { mirrorSelectedClip(horizontal: false) }
            Button(L("Cancel"), role: .cancel) { }
        }
        .fullScreenCover(isPresented: $showExport, onDismiss: {
            // The Export Settings panel can change resolution / fps / stretch in project.settings:
            // rebuild so the preview canvas and its gesture geometry follow.
            if !timeline.tracks.isEmpty { rebuildPreview(markDirty: false) }
        }) {
            ExportSheetView(project: project, timeline: timeline)
        }
        .sheet(isPresented: $showProjectSettings) {
            ProjectSettingsSheet(initial: engine.settings, engine: engine, projectPath: project.projectPath,
                                 onMediaCopied: { rebuildPreview(markDirty: false) }) { edited in
                applyProjectSettings(edited)
            }
            .presentationDetents([.medium, .large])
        }
        .sheet(isPresented: $showLinkMedia) {
            LinkMediaSheet(projectPath: project.projectPath) {
                // Some lost media got linked: the clips read their file again.
                ConvertManager.shared.syncAll()
                ReverseManager.shared.syncAll()
                rebuildPreview(markDirty: false)
            }
            .presentationDetents([.large])
        }
        // Auto captions / Translate (TextAi/): the sheet shows the OpenEditz terms popup itself when a service asks for it.
        .sheet(item: $textAiSheet) { kind in
            switch kind {
            case .captions: CaptionsSheet(host: textAiHost())
            case .translate: TranslateSheet(host: textAiHost())
            }
        }
        // The OpenEditz terms popup, when it is asked for while only the editor is on screen (OpenEditzTerms.swift).
        .openEditzTerms()
        .alert("Delete track?", isPresented: Binding(get: { pendingTrackDeletion != nil },
                                                     set: { if !$0 { pendingTrackDeletion = nil } })) {
            Button("Delete", role: .destructive) {
                if let id = pendingTrackDeletion { performDeleteTrack(id: id) }
                pendingTrackDeletion = nil
            }
            Button("Cancel", role: .cancel) { pendingTrackDeletion = nil }
        } message: {
            Text("This track and all of its clips will be removed. You can undo this.")
        }
        .alert("Playback", isPresented: Binding(get: { engine.notice != nil },
                                                set: { if !$0 { engine.notice = nil } })) {
            Button("OK", role: .cancel) { }
        } message: {
            Text(L(engine.notice ?? ""))
        }
        .modifier(JoinDialogs(request: $pendingJoin, notice: $joinNotice) { request, policy in
            finishJoin(request.left, request.right, policy)
        })
        .modifier(ClipPresetDialogs(showList: $showPresets, saving: $presetClips, canvas: { presetCanvas }, note: $fileExchangeNote,
                                    toast: $presetToast, onAdd: { addPreset($0, at: $1) },
                                    onDrag: { preset, point in
                                        fileDrag = preset.map { FileDrag(name: $0.name, symbol: ClipPresetsView.icon($0.mainType), point: point) }
                                    },
                                    dropTarget: { fileDropTarget(at: $0) }))
        .modifier(FileExchangeDialogs(export: $jsonExport, showImporter: $showJSONImporter, importKind: jsonImportKind,
                                      note: $fileExchangeNote) { kind, url in importJSONFile(kind, url) })
        // On a view of its own: around the whole editor it would keep every file importer inside (Project Files, LUTs...) from opening.
        .background(Color.clear.fileImporter(
            isPresented: $showFileImporter,
            allowedContentTypes: MediaCompat.importTypes,
            allowsMultipleSelection: true
        ) { result in
            handleFileImport(result)
        })
        .mediaSourceChooser(isPresented: $showMediaSource,
                            onFiles: { showFileImporter = true },
                            onPhotos: { result in handleFileImport(result) })
    }
    
    // MARK: - Activity Lifecycle Mimic (onCreate flow)
    
    private func setupPreview() {
        // Initialize preview dimensions/state
        if timeline.tracks.isEmpty { addTrack() }
    }
    
    private func setupTimelinePinchAndZoom() {
        // Future: Attach magnification gesture logic to scale pixelsPerSecond
    }
    
    private func setupSpecificEdit() {
        // Future: specific edit screens init (TextEdit, EffectEdit, etc.)
    }
    
    private func setupToolbars() {
        // Set initial toolbar states
        updateToolbarState()
    }
    
    private func handleEditZoneInteraction() {
        // Future: Setup overall interaction states (e.g. tap to deselect)
    }
    
    // MARK: - Actions
    
    private func selectingTrack(_ track: EditingView.Track) {
        if selectedTrackID == track.id {
            selectedTrackID = nil
        } else {
            selectedTrackID = track.id
            selectedClipID = nil
        }
        updateToolbarState()
    }
    
    private func selectingClip(_ clip: EditingView.Clip, wholeGroup: Bool = true) {
        // Clips Grouping: a clip that belongs to a group selects / toggles the whole group (see selectingGroupOf).
        if wholeGroup {
            let members = ClipGrouping.membersOf(clip, in: allClips(), idOf: { $0.groupId })
            if members.count > 1 {
                selectingGroupOf(clip, members: members)
                return
            }
        }
        // Equivalent of Android's `selectingClip(Clip)`: while multi-select is on, a tap
        // toggles the clip in/out of `selectedClips` instead of replacing a single selection.
        if isMultiSelectMode {
            selectedClipID = nil
            if selectedClipIDs.contains(clip.id) {
                selectedClipIDs.remove(clip.id)
            } else {
                selectedClipIDs.insert(clip.id)
            }
        } else if selectedClipID == clip.id {
            selectedClipID = nil
        } else {
            selectedClipID = clip.id
            selectedTrackID = nil
        }
        updateToolbarState()
    }
    
    /// Touch twin of Desktop's group selection: a tap on a grouped clip selects the whole group; a tap on a member while
    /// exactly that group is selected narrows to that one clip (Desktop's Alt+click). In multi-select a tap adds / removes
    /// the whole group (Desktop's Ctrl+click).
    private func selectingGroupOf(_ clip: EditingView.Clip, members: [EditingView.Clip]) {
        let ids = Set(members.map(\.id))
        if isMultiSelectMode {
            let picked = selectedClipIDs.contains(clip.id)
            if picked && selectedClipIDs == ids {
                isMultiSelectMode = false          // narrow to the tapped clip
                selectedClipIDs = []
                selectedClipID = clip.id
                selectedTrackID = nil
            } else if picked {
                selectedClipIDs.subtract(ids)
            } else {
                selectedClipIDs.formUnion(ids)
            }
        } else if selectedClipID == clip.id {
            selectedClipID = nil                   // a narrowed member tapped again: the normal "tap to deselect"
        } else {
            isMultiSelectMode = true
            selectedClipID = nil
            selectedTrackID = nil
            selectedClipIDs = ids
        }
        updateToolbarState()
    }
    
    /// Group the selected clips (two or more) — one undo step.
    private func groupSelectedClips() {
        let sel = allClips().filter { selectedClipIDs.contains($0.id) }
        let plan = ClipGrouping.planGroup(sel)
        guard !plan.isEmpty else { return }
        commandManager.execute(GroupClipsCommand(name: "Group clips", plan: plan))
        timeline.objectWillChange.send()
        scheduleAutosave()
    }
    
    /// Ungroup the grouped clips of the selection — one undo step.
    private func ungroupSelectedClips() {
        let plan = ungroupPlan()
        guard !plan.isEmpty else { return }
        commandManager.execute(GroupClipsCommand(name: "Ungroup clips", plan: plan))
        timeline.objectWillChange.send()
        scheduleAutosave()
    }
    
    private func ungroupPlan() -> [(clip: EditingView.Clip, id: String?)] {
        let all = allClips()
        return ClipGrouping.planUngroup(all.filter { selectedClipIDs.contains($0.id) }, all: all, idOf: { $0.groupId })
    }
    
    private func updateToolbarState() {
        if isMultiSelectMode {
            selectedToolbar = .clips
        } else if selectedClipID != nil {
            selectedToolbar = .clip
        } else if selectedTrackID != nil {
            selectedToolbar = .track
        } else {
            selectedToolbar = .default
        }
    }
    
    /// Equivalent of Android's `setClipSelectMultiple(!getClipSelectMultiple())`, which the
    /// "Multi" button on both the Clip and Clips toolbars calls to flip multi-select mode —
    /// converting the current single selection into the multi set, or vice-versa.
    private func toggleMultiSelect() {
        isMultiSelectMode.toggle()
        if isMultiSelectMode {
            if let id = selectedClipID {
                selectedClipIDs = [id]
                selectedClipID = nil
            }
        } else {
            selectedClipID = selectedClipIDs.first
            selectedClipIDs.removeAll()
        }
        updateToolbarState()
    }
    
    /// EXPORT button (Android: exportButton -> ExportActivity). Stops playback, makes sure the project
    /// on disk matches what is about to be rendered, then opens the export sheet.
    private func launchExport() {
        // Media a project points at that is gone or changed can't be rendered: offer to link it first.
        if !MediaLinks.of(project.projectPath).lostLinks().isEmpty {
            showLinkMedia = true
            return
        }
        engine.pause()
        timeline.recalculateDuration()
        saveNow()
        showExport = true
    }
    
    /// Android startPlayback(): with a clip selected, play only that clip (from its start when the
    /// playhead is outside it) unless "Keep Playing with Chosen Clip" is on. nil = whole timeline.
    private func selectedClipPlaybackWindow() -> ClosedRange<Double>? {
        guard !keepPlayingWithSelection, let id = selectedClipID,
              let clip = timeline.tracks.flatMap({ $0.clips }).first(where: { $0.id == id }),
              clip.duration > 0 else { return nil }
        return Double(clip.startTime)...Double(clip.startTime + clip.duration)
    }
    
    /// The Project Settings panel closed: save what changed to project.settings (other keys kept) and
    /// rebuild so the preview canvas, ruler and gesture geometry follow resolution / fps / stretch.
    private func applyProjectSettings(_ edited: VideoSettings) {
        guard !edited.sameProjectFields(as: engine.settings) else { return }
        let proxyChanged = edited.useProxyPreview != engine.settings.useProxyPreview
        engine.settings = edited
        edited.persistProjectEdits(projectPath: project.projectPath)
        if proxyChanged {
            if !edited.useProxyPreview { ProxyManager.shared.stopAll() } else { askAboutProxies() }
        }
        if !timeline.tracks.isEmpty { rebuildPreview(markDirty: false) }
    }
    
    /// "Use proxy clips" is on: when some video files have no proxy (a project that came from a ZIP, an Android/Desktop project, a first open)
    /// ask whether to make them. Nothing starts without the answer.
    private func askAboutProxies() {
        guard engine.settings.useProxyPreview else { return }
        ProxyManager.shared.scan { files, clips in
            if files > 0 { proxyPrompt = (files, clips) }
        }
    }
    
    /// The user declined the proxies: the switch goes off (project.settings too) and the preview plays the originals.
    private func turnProxyOff() {
        var edited = engine.settings
        edited.useProxyPreview = false
        engine.settings = edited
        edited.persistProjectEdits(projectPath: project.projectPath)
        ProxyManager.shared.stopAll()
        if !timeline.tracks.isEmpty { rebuildPreview(markDirty: false) }
    }
    
    /// Rebuilds the AVPlayer composition so the preview reflects the timeline's current
    /// state — called after every structural edit (move/split/delete/clone/undo/redo),
    /// since none of those otherwise touch the player.
    private func rebuildPreview(markDirty: Bool = true) {
        // Every structural edit comes through here (like Android's reassignClips): keep the clips' edges on whole frames.
        timeline.snapClipsToFrames(frameRate: projectFrameRate)
        timeline.objectWillChange.send()   // group outlines depend on the other clips too (a delete can leave a lone member)
        engine.rebuildComposition(from: timeline, projectDir: URL(fileURLWithPath: project.projectPath))
        if !isPreview { ProxyManager.shared.syncNew(); AudioPitchManager.shared.sync() }      // a clip added now gets its proxy (the user already agreed)
        if markDirty { scheduleAutosave() }
    }
    
    // MARK: - Clip long-press drag (Android: handleClipInteraction)
    
    /// Returns whether the gesture should keep going: `.began` returns false when no clip is under
    /// the finger, so holding on empty space does nothing and never blocks scrolling.
    private func handleClipLongPress(_ phase: ClipLongPressPhase, at point: CGPoint,
                                     centerOffset: CGFloat, pps: CGFloat) -> Bool {
        switch phase {
        case .began:
            guard let ghost = ClipGhostMath.hitTest(point: point, timeline: timeline,
                                                    centerOffset: centerOffset, pps: pps) else {
                // Empty space: a selection rectangle starts here (Android: armMarquee -> beginMarquee).
                return beginMarquee(at: point)
            }
            engine.pause()                      // Android: stopPlayback when a clip drag starts
            clipGhost = ghost
            groupGhosts = dragCompanions(for: ghost.clip)
            clipDragDown = point
            clipDragSlopPassed = false
            return true
            
        case .moved:
            if marquee != nil {
                updateMarquee(to: point, centerOffset: centerOffset, pps: pps)
                return true
            }
            guard let ghost = clipGhost else { return false }
            // A finger that wobbles a few points after the long press has not started moving the clip yet.
            if !clipDragSlopPassed, let down = clipDragDown {
                if hypot(point.x - down.x, point.y - down.y) < Constants.CLIP_DRAG_SLOP_THRESHOLD_POINTS { return true }
                clipDragSlopPassed = true
            }
            let placed = placeGhosts(ghost, at: point, centerOffset: centerOffset, pps: pps)
            clipGhost = placed.anchor
            groupGhosts = placed.companions
            let end = ([placed.anchor] + placed.companions).map { Double($0.startTime + $0.clip.duration) }.max() ?? 0
            edgeRoom.need(end, project: Double(timeline.duration), screen: Double(centerOffset / max(pps, 1)))
            return true
            
        case .ended:
            if marquee != nil {
                updateMarquee(to: point, centerOffset: centerOffset, pps: pps)
                endMarquee()
                return true
            }
            guard let ghost = clipGhost else { return false }
            guard clipDragSlopPassed else {     // the finger never left the press point: the clip stays where it is
                clipGhost = nil
                groupGhosts = []
                return true
            }
            let final = placeGhosts(ghost, at: point, centerOffset: centerOffset, pps: pps)
            let moved: Bool
            if final.companions.isEmpty {
                moved = ClipGhostMath.commit(final.anchor, timeline: timeline, commandManager: commandManager,
                                             frameRate: projectFrameRate)
            } else {
                moved = ClipGhostMath.commitGroup(anchor: final.anchor, companions: final.companions, timeline: timeline,
                                                  commandManager: commandManager, frameRate: projectFrameRate)
            }
            if moved { rebuildPreview() }
            clipGhost = nil
            groupGhosts = []
            edgeRoom.giveBack()
            return true
            
        case .cancelled:
            if marquee != nil {
                endMarquee()                    // keep whatever the rectangle had selected so far
                return true
            }
            clipGhost = nil                     // nothing was ever applied to the clip
            groupGhosts = []
            edgeRoom.giveBack()
            return true
        }
    }
    
    // MARK: Project files above the timeline

    private static let filesPanelHeight: CGFloat = 270

    /// A file being dragged out of the Project Files panel: the chip that follows the finger.
    struct FileDrag: Equatable {
        var name: String
        var symbol: String
        var point: CGPoint
    }

    private var filesPanel: some View {
        ProjectFilesPanel(
            projectPath: project.projectPath,
            timeline: timeline,
            commandManager: commandManager,
            playhead: Float(engine.currentTime),
            selectedTrackID: selectedTrackID,
            onAdded: { track, clip in
                // Same as the media importer: select the track, park the playhead
                // at the end of what was added so the next file chains after it.
                selectedTrackID = track.id
                engine.seek(to: Double(clip.startTime + clip.duration))
            },
            onChanged: { rebuildPreview(); saveNow() },     // files moved or went: the project must not name the old ones
            onDeselect: {
                selectedClipID = nil
                selectedClipIDs = []
                updateToolbarState()
            },
            onClose: { withAnimation { activeOverlay = nil } },
            onFileDrag: { item, point in
                if let item { fileDrag = FileDrag(name: item.displayName, symbol: item.kind.symbol, point: point) }
                else { fileDrag = nil }
            },
            dropTarget: { point in fileDropTarget(at: point) }
        )
    }

    /// Where a file dropped at `global` (window coordinates) lands: the track row (== the track count means a NEW track) and the time
    /// under the finger. Nil when the finger is not over the tracks.
    private func fileDropTarget(at global: CGPoint) -> (row: Int, time: Float)? {
        guard let scroll = TimelineScrollRegistry.scrollView, scroll.window != nil else { return nil }
        var visible = scroll.convert(scroll.bounds, to: nil)
        var parent = scroll.superview
        while let view = parent {                      // the vertical scroll view around the rows clips what can be seen
            if let outer = view as? UIScrollView { visible = visible.intersection(outer.convert(outer.bounds, to: nil)); break }
            parent = view.superview
        }
        guard visible.contains(global) else { return nil }
        let local = scroll.convert(global, from: nil)
        let row = max(0, min(Int(floor(local.y / ClipGhostMath.rowHeight)), timeline.tracks.count))
        let pps = max(timelinePPS(width: scroll.bounds.width + Constants.TRACK_LABEL_WIDTH), 1)
        let centerOffset = scroll.bounds.width / 2
        let fps = Float(max(projectFrameRate, 1))
        let raw = max(0, Float((local.x - centerOffset) / pps))
        return (row, (raw * fps).rounded() / fps)
    }

    /// Blank rows to draw below the always-present blank row while a group hangs past the last track (Desktop's phantom
    /// tracks). The real tracks only exist after the drop.
    private var phantomRowCount: Int {
        guard let g = clipGhost, !groupGhosts.isEmpty else { return 0 }
        let lowest = ([g] + groupGhosts).map { $0.trackIndex }.max() ?? 0
        return max(0, lowest - timeline.tracks.count)    // row index trackCount is the blank row that is always there
    }
    
    /// Everything that is drawn as a ghost right now: its real block stays in layout but invisible.
    private var draggingClipIDs: Set<UUID> {
        guard let g = clipGhost else { return [] }
        return Set([g.clip.id] + groupGhosts.map { $0.clip.id })
    }
    
    /// Group drag (Desktop: activeDrag.members). Grabbing a member of a multi-selection drags the whole selection; grabbing one
    /// member of a group takes the whole group (and selects it). Any other clip drags alone, as before.
    private func dragCompanions(for anchor: EditingView.Clip) -> [ClipGhost] {
        let all = allClips()
        var members: [EditingView.Clip]
        if isMultiSelectMode && selectedClipIDs.count > 1 && selectedClipIDs.contains(anchor.id) {
            members = all.filter { selectedClipIDs.contains($0.id) }
        } else {
            members = ClipGrouping.membersOf(anchor, in: all, idOf: { $0.groupId })
            if members.count > 1 {
                isMultiSelectMode = true
                selectedClipID = nil
                selectedTrackID = nil
                selectedClipIDs = Set(members.map { $0.id })
                updateToolbarState()
            }
        }
        return members.filter { $0.id != anchor.id }.map {
            ClipGhost(clip: $0, grabOffsetX: 0, initialStartTime: $0.startTime, initialTrackIndex: $0.trackIndex,
                      startTime: $0.startTime, trackIndex: $0.trackIndex)
        }
    }
    
    /// The grabbed ghost goes where the finger is (snapping to the playhead and to clips that are NOT part of the drag);
    /// the companions follow it by the same time and track delta.
    private func placeGhosts(_ ghost: ClipGhost, at point: CGPoint, centerOffset: CGFloat,
                             pps: CGFloat) -> (anchor: ClipGhost, companions: [ClipGhost]) {
        let excluded = Set(groupGhosts.map { $0.clip.id })
        // A group may hang below the last track by as many rows as it is tall (Desktop): the tracks are created on drop.
        var extraRows = 0
        if !groupGhosts.isEmpty {
            let rows = ([ghost] + groupGhosts).map { $0.initialTrackIndex }
            extraRows = (rows.max() ?? 0) - (rows.min() ?? 0) + 1
        }
        let anchor = ClipGhostMath.moved(ghost, to: point, timeline: timeline, centerOffset: centerOffset, pps: pps,
                                         currentTime: Float(engine.currentTime), excluding: excluded, maxExtraRows: extraRows)
        if groupGhosts.isEmpty { return (anchor, []) }
        let result = ClipGhostMath.groupMoved(anchor: anchor, companions: groupGhosts, trackCount: timeline.tracks.count)
        return (anchor: result.0, companions: result.1)
    }
    
    // MARK: - Marquee (Android: beginMarquee / updateMarquee / endMarquee)
    
    /// Long press on empty space inside the track rows. False on the add-track spacer row, while
    /// tracks are being reordered, or when there are no tracks (the touch then stays a tap / scroll).
    private func beginMarquee(at point: CGPoint) -> Bool {
        guard !isPreview, !isReorderingTracks, !timeline.tracks.isEmpty,
              point.y >= 0, point.y < CGFloat(timeline.tracks.count) * ClipGhostMath.rowHeight else { return false }
        engine.pause()                          // Android: stopPlayback(true)
        let wasMultiple = isMultiSelectMode
        let previousClipID = selectedClipID
        let previousTrackID = selectedTrackID
        if !wasMultiple {
            // A fresh marquee drops the old selection right away, like a file manager.
            selectedTrackID = nil
            selectedClipID = nil
            selectedClipIDs = []
        }
        marquee = MarqueeState(start: point, current: point,
                               baseline: wasMultiple ? selectedClipIDs : [],
                               wasMultiple: wasMultiple,
                               previousClipID: wasMultiple ? nil : previousClipID,
                               previousTrackID: wasMultiple ? nil : previousTrackID)
        updateToolbarState()
        return true
    }
    
    private func updateMarquee(to point: CGPoint, centerOffset: CGFloat, pps: CGFloat) {
        guard var m = marquee else { return }
        m.current = point
        let hits = MarqueeMath.hits(in: m.rect, timeline: timeline, centerOffset: centerOffset, pps: pps)
        if hits != m.lastHits {                 // nothing changed: leave the selection alone
            m.lastHits = hits
            // Touching one member of a group takes the whole group.
            let everything = allClips()
            let touched = ClipGrouping.expand(everything.filter { hits.contains($0.id) }, in: everything, idOf: { $0.groupId })
            let picked = m.baseline.union(touched.map(\.id))
            selectedClipID = nil
            selectedClipIDs = picked
            // The toolbar only switches to the multi one once something is picked (no flicker on an empty drag).
            isMultiSelectMode = picked.isEmpty ? m.wasMultiple : true
            updateToolbarState()
        }
        marquee = m
    }
    
    private func endMarquee() {
        guard let m = marquee else { return }
        marquee = nil
        let picked = selectedClipIDs
        if picked.isEmpty {
            isMultiSelectMode = m.wasMultiple   // nothing was hit: back to how it was
            let alive = Set(allClips().map(\.id))
            selectedClipID = m.previousClipID.flatMap { alive.contains($0) ? $0 : nil }
            selectedTrackID = m.previousTrackID.flatMap { id in timeline.tracks.contains(where: { $0.id == id }) ? id : nil }
        } else if picked.count == 1 {
            // A single clip is a normal selection (its own toolbar), not a multi-selection of one.
            isMultiSelectMode = false
            selectedClipID = picked.first
            selectedClipIDs = []
            selectedTrackID = nil
        }
        updateToolbarState()
    }
    
    // MARK: - Persistence (Android: Timeline.loadTimeline / saveTimeline)
    
    /// Reads the project in the background (a long one took a moment in which the screen didn't answer), then sets the editor up.
    /// Coming back to an editor that has its project only does the second part.
    private func openProject() {
        guard !hasLoadedProject else { editorAppeared(); return }
        guard !isReadingProject else { return }
        isReadingProject = true
        let project = project
        DispatchQueue.global(qos: .userInitiated).async {
            let result = TimelineStore.load(project: project)
            DispatchQueue.main.async {
                take(result)
                isReadingProject = false
                if isOnScreen { editorAppeared() }
            }
        }
    }
    
    /// The project is there and the editor shows.
    private func editorAppeared() {
        setupPreview()
        setupTimelinePinchAndZoom()
        setupSpecificEdit()
        setupToolbars()
        handleEditZoneInteraction()
        if !isPreview {
            EditorActivity.shared.start()
            AppNotifications.shared.cancelProjectReminder()   // back in the editor: last time's reminder isn't needed
            ReverseManager.shared.configure(projectPath: project.projectPath, timeline: timeline, commandManager: commandManager,
                                            onChanged: { rebuildPreview() })
            ReverseManager.shared.syncAll()      // flagged clips without their reversed copy get it made
            ConvertManager.shared.configure(projectPath: project.projectPath, timeline: timeline, onChanged: { rebuildPreview() })
            ConvertManager.shared.syncAll()      // .mkv / .avi ... clips without their playable copy get it made
            ProxyManager.shared.configure(projectPath: project.projectPath, timeline: timeline,
                                          isEnabled: { engine.settings.useProxyPreview },
                                          onChanged: { rebuildPreview(markDirty: false) })
            AudioPitchManager.shared.configure(projectPath: project.projectPath, timeline: timeline,
                                               onChanged: { rebuildPreview(markDirty: false) })   // pitch-shifted copies are made
            askAboutProxies()                    // "Use proxy clips" on and proxies missing (an imported project): ask first
        }
        if hasLoadedProject, !timeline.tracks.isEmpty, !isPreview { rebuildPreview(markDirty: false) }   // the Home preview has no canvas
        if !isPreview {
            // Media the project only points at: the access is held while it is open, and lost media is offered to link again
            // (cancelling keeps the project open; it asks again next time).
            MediaLinks.activeProject = project.projectPath
            MediaLinks.of(project.projectPath).holdAll()
            if !MediaLinks.of(project.projectPath).lostLinks().isEmpty { showLinkMedia = true }
            startLive()
        }
    }
    
    private func take(_ result: TimelineLoadResult) {
        guard !hasLoadedProject else { return }
        timeline.tracks = result.timeline.tracks
        timeline.duration = result.timeline.duration
        engine.settings = result.settings
        ProjectFonts.registerAll(projectPath: project.projectPath)   // imported fonts, usable by name
        loadNote = result.recoveryNote
        // Only after this point may anything be written — an empty timeline can never
        // replace real data that simply hadn't been read yet.
        hasLoadedProject = true
    }
    
    /// The project was edited: it is written once nothing was done for the time chosen in Settings (AutoSave). Playback doesn't
    /// start the wait over: somebody who watches isn't editing.
    private func scheduleAutosave() {
        guard hasLoadedProject, !isPreview else { return }
        EditorActivity.shared.note()
        if AutoSave.isOn { autosave(after: AutoSave.seconds) }     // off: written when the editor is left, and before an export
    }
    
    private func autosave(after seconds: Double) {
        autosaveWork?.cancel()
        let work = DispatchWorkItem {
            // A held finger or a running voiceover take is not cut in half.
            if voiceover.isRecording || EditorActivity.shared.isTouching { EditorActivity.shared.note() }
            let left = AutoSave.seconds - Date().timeIntervalSince(EditorActivity.shared.last)
            if left > 0.01 { autosave(after: left) } else { saveNow() }
        }
        autosaveWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + seconds, execute: work)
    }
    
    private func saveNow() {
        guard hasLoadedProject, !isPreview else { return }
        autosaveWork?.cancel()
        autosaveWork = nil
        do {
            try TimelineStore.save(project: project, timeline: timeline, settings: engine.settings, then: live.memo())
        } catch {
            print("[Project] Timeline not saved (previous file left untouched): \(error)")
        }
    }
    
    /// The project was opened by joining somebody's on this network: go live.
    private func startLive() {
        live.startIfJoined(LiveEditing.Editor(
            projectPath: project.projectPath, timeline: timeline, engine: engine, commands: commandManager,
            selection: { selectedClipID.map { selectedClipIDs.union([$0]) } ?? selectedClipIDs },
            changed: { dropSelectionOfClipsThatAreGone(); scheduleAutosave() },
            rebuild: { rebuildPreview(markDirty: false) },
            save: { saveNow() }))
    }
    
    private func performUndo() {
        commandManager.undo()
        timeline.recalculateDuration()
        dropSelectionOfClipsThatAreGone()
        rebuildPreview()
    }
    
    private func performRedo() {
        commandManager.redo()
        timeline.recalculateDuration()
        dropSelectionOfClipsThatAreGone()
        rebuildPreview()
    }
    
    /// Undo / redo can take a clip off the timeline (a join's result, a split's other half): it must not stay selected.
    private func dropSelectionOfClipsThatAreGone() {
        let alive = Set(allClips().map(\.id))
        var changed = false
        if let id = selectedClipID, !alive.contains(id) { selectedClipID = nil; changed = true }
        if !selectedClipIDs.isSubset(of: alive) { selectedClipIDs.formIntersection(alive); changed = true }
        if changed { updateToolbarState() }
    }
    
    private func allClips() -> [EditingView.Clip] {
        timeline.tracks.flatMap { $0.clips }
    }
    
    /// Duplicates `source`, placing the clone immediately after it on the same track —
    /// equivalent of Android's `new Clip(selectedClip)` + `cloneClip.startTime = ...`.
    /// If the space right after the source is taken, the clone goes to the first gap after it that fits,
    /// so it never covers another clip.
    private func makeClone(of source: EditingView.Clip, pending: [EditingView.Clip] = []) -> EditingView.Clip {
        let clone = source.copy()
        let wanted = source.startTime + source.duration
        if timeline.tracks.indices.contains(source.trackIndex) {
            clone.startTime = timeline.tracks[source.trackIndex]
                .firstFreeStart(from: wanted, duration: source.duration, extra: pending)
        } else {
            clone.startTime = wanted
        }
        return clone
    }
    
    // MARK: - Clip Toolbar Actions (single selection)
    
    private func deleteSelectedClip() {
        guard let id = selectedClipID, let clip = allClips().first(where: { $0.id == id }) else { return }
        commandManager.execute(DeleteClipCommand(timeline: timeline, clip: clip, onDeselect: {
            selectedClipID = nil
            updateToolbarState()
        }))
        timeline.recalculateDuration()
        rebuildPreview()
    }
    
    // MARK: - Join (the opposite of split)
    // Same rules as Desktop and Android (ClipCombiner.swift). The Split button of the clip toolbar reads "Join" while the playhead sits
    // on the seam of the selected clip and its other half; two clips selected in multi-select mode can be joined from that toolbar.
    
    /// The clips the clip toolbar's button would join right now, or nil (then it splits).
    private func joinPairAtPlayhead() -> (left: EditingView.Clip, right: EditingView.Clip)? {
        guard !isMultiSelectMode, let clip = selectedClip else { return nil }
        return ClipCombiner.pairAtSeam(timeline: timeline, selected: clip, time: Float(engine.currentTime), frameRate: projectFrameRate)
    }
    
    private func joinAtPlayhead() {
        guard let pair = joinPairAtPlayhead() else { return }
        startJoin(pair.left, pair.right)
    }
    
    private func joinSelectedClips() {
        let picked = allClips().filter { selectedClipIDs.contains($0.id) }
        guard picked.count == 2 else {
            joinNotice = L("Select exactly two clips to join.")
            return
        }
        startJoin(picked[0], picked[1])
    }
    
    /// Hard rules first (an alert with the reason); then no question when the clips look the same, else one question for all differences.
    private func startJoin(_ a: EditingView.Clip, _ b: EditingView.Clip) {
        let (left, right) = ClipCombiner.inTimelineOrder(a, b)
        let fps = projectFrameRate
        let plan = ClipCombiner.plan(left, right, frameRate: fps)
        guard plan.ok else {
            joinNotice = plan.refusal.message
            return
        }
        guard !plan.differences.isEmpty else {
            finishJoin(left, right, .same)
            return
        }
        // A look that changes the speed changes the length too: it must not run into the next clip.
        let firstFits = ClipCombiner.fits(timeline: timeline, left: left, right: right,
                                          merged: ClipCombiner.combine(left, right, policy: .first, frameRate: fps), frameRate: fps)
        let secondFits = ClipCombiner.fits(timeline: timeline, left: left, right: right,
                                           merged: ClipCombiner.combine(left, right, policy: .second, frameRate: fps), frameRate: fps)
        pendingJoin = ClipCombiner.Request(left: left, right: right, plan: plan, firstFits: firstFits, secondFits: secondFits)
    }
    
    private func finishJoin(_ left: EditingView.Clip, _ right: EditingView.Clip, _ policy: ClipCombiner.Policy) {
        let merged = ClipCombiner.combine(left, right, policy: policy, frameRate: projectFrameRate)
        commandManager.execute(CombineClipsCommand(timeline: timeline, left: left, right: right, merged: merged))
        isMultiSelectMode = false
        selectedClipIDs.removeAll()
        selectedClipID = merged.id
        updateToolbarState()
        timeline.recalculateDuration()
        rebuildPreview()
    }
    
    private func splitSelectedClip() {
        guard let id = selectedClipID, let clip = allClips().first(where: { $0.id == id }) else { return }
        let t = Float(engine.currentTime)
        // Matches Android's guard: `affectedClips.contains(selectedClip)` before splitting.
        guard t > clip.startTime && t < clip.startTime + clip.duration else { return }
        commandManager.execute(SplitClipCommand(timeline: timeline, clip: clip, globalSplitTime: t, frameRate: projectFrameRate))
        timeline.recalculateDuration()
        rebuildPreview()
    }
    
    private func cloneSelectedClip() {
        guard let id = selectedClipID, let clip = allClips().first(where: { $0.id == id }) else { return }
        guard clip.trackIndex >= 0 && clip.trackIndex < timeline.tracks.count else { return }
        let track = timeline.tracks[clip.trackIndex]
        let clone = makeClone(of: clip)
        clone.groupId = nil   // a clone is a new clip, not another member of the group
        commandManager.execute(AddClipCommand(track: track, clip: clone))
        timeline.recalculateDuration()
        rebuildPreview()
    }
    
    // MARK: - Detach audio (same as Desktop / Android)
    
    /// A video with sound of its own to take out.
    private func canDetachAudio(_ clip: EditingView.Clip?) -> Bool {
        guard let c = clip else { return false }
        // Muted or not, reversed or not: the button takes the sound out of this clip. A reversed video gives a reversed audio clip
        // (it plays the same reversed copy); from then on it is its own clip, so reversing the video again doesn't touch it.
        return c.type == .video && c.isClipHasAudio && c.duration > 0
    }
    
    /// "Detach audio": the video's sound becomes an audio clip of its own (same file, part, speed, volume and effects, same start) on
    /// the first track where it fits - or a new one - and the video is muted. ONE undo step.
    private func detachAudioFromSelectedClip() {
        guard let video = selectedClip, canDetachAudio(video) else { return }
        let audio = video.copy()
        audio.type = .audio
        audio.isClipHasAudio = true
        audio.isMute = false
        audio.isReverse = video.isReverse          // the sound plays as it did inside the video
        audio.reversedCopy = video.reversedCopy    // the same reversed copy (kept while either clip is reversed)
        audio.groupId = nil
        // Nothing of the picture comes along.
        audio.chromaKeys = []
        audio.masks = []
        audio.clipEffect = nil
        audio.removeBackground = false
        audio.endTransition = nil
        audio.endTransitionEnabled = false
        audio.opticalFlow = nil
        audio.velocityEffect = nil
        audio.colorGrade = nil
        audio.motionTracking = nil
        audio.motionBlur = nil
        
        var target: EditingView.Track?
        for t in timeline.tracks where t.timelineIndex != video.trackIndex {
            let free = t.clips.allSatisfy { other in
                other.type == .audio
                    && !(audio.startTime < other.startTime + other.duration - 0.0001 && other.startTime < audio.startTime + audio.duration - 0.0001)
            }
            if free { target = t; break }
        }
        let existing = target
        let fresh: EditingView.Track? = existing == nil ? Track(timelineIndex: timeline.tracks.count) : nil
        let tl = timeline
        let wasMuted = video.isMute
        commandManager.execute(GenericCommand(
            description: "Detach audio: \(video.clipName)",
            undo: {
                if let t = fresh { tl.removeTrack(t) } else { existing?.removeClip(audio) }
                video.isMute = wasMuted
                tl.recalculateDuration()
                DispatchQueue.main.async {
                    if self.selectedClipID == audio.id { self.selectedClipID = nil; self.updateToolbarState() }
                    self.rebuildPreview()
                }
            },
            redo: {
                if let t = fresh { t.addClip(audio); tl.addTrack(t) } else { existing?.addClip(audio) }
                video.isMute = true
                tl.recalculateDuration()
                DispatchQueue.main.async { self.rebuildPreview() }
            }))
    }
    
    // MARK: - Clip editing (ports of the Android toolbarClip / toolbarClips handlers)
    
    /// Frame rate from the project's `project.settings` (falls back to Android's default, 30).
    private var projectFrameRate: Int { max(engine.settings.frameRate, 1) }
    
    private var selectedClip: EditingView.Clip? {
        guard let id = selectedClipID else { return nil }
        return allClips().first(where: { $0.id == id })
    }
    
    /// editMediaButton: TEXT clips open the text editor, everything else the property editor.
    // MARK: - Track reorder
    
    private func toggleTrackReorder() {
        withAnimation(.easeInOut(duration: 0.15)) { isReorderingTracks.toggle() }
        if !isReorderingTracks { trackReorder = nil }
    }
    
    private func reorderOffset(forRowAt index: Int) -> CGFloat {
        trackReorder?.offset(forRowAt: index, count: timeline.tracks.count) ?? 0
    }
    
    /// The grabbed row follows the finger with no animation; the rows it passes slide. With no drag
    /// running (including the instant of the drop, when everything lands in its new place) nothing animates.
    private func reorderAnimation(for track: EditingView.Track) -> Animation? {
        guard let drag = trackReorder, drag.trackID != track.id else { return nil }
        return .easeOut(duration: Constants.TRACK_REORDER_SLIDE_SECONDS)
    }
    
    private func trackReorderChanged(_ track: EditingView.Track, translation: CGFloat) {
        let count = timeline.tracks.count
        if trackReorder == nil {
            guard let index = timeline.tracks.firstIndex(where: { $0.id == track.id }) else { return }
            engine.pause()
            UIImpactFeedbackGenerator(style: .medium).impactOccurred()
            trackReorder = TrackReorderDrag(trackID: track.id, startIndex: index, translation: 0)
        }
        guard var drag = trackReorder, drag.trackID == track.id else { return }
        let before = drag.targetIndex(count: count)
        drag.translation = translation
        trackReorder = drag
        if drag.targetIndex(count: count) != before { UISelectionFeedbackGenerator().selectionChanged() }
    }
    
    private func trackReorderEnded() {
        guard let drag = trackReorder else { return }
        let target = drag.targetIndex(count: timeline.tracks.count)
        trackReorder = nil
        guard target != drag.startIndex else { return }
        UIImpactFeedbackGenerator(style: .light).impactOccurred()
        moveTrack(from: drag.startIndex, to: target)
    }
    
    /// One undoable step. Track order is layer order: positions are renumbered (tracks AND their
    /// clips' trackIndex, like Android's reloadTrackIndex) and the preview is rebuilt.
    private func moveTrack(from: Int, to: Int) {
        guard timeline.tracks.indices.contains(from), timeline.tracks.indices.contains(to) else { return }
        let before = timeline.tracks
        var after = before
        let moved = after.remove(at: from)
        after.insert(moved, at: to)
        let timeline = self.timeline
        
        func apply(_ order: [EditingView.Track]) {
            timeline.tracks = order
            timeline.reloadTrackIndex()
            timeline.recalculateDuration()
            rebuildPreview()
        }
        commandManager.execute(GenericCommand(
            description: "Move Track",
            undo: { apply(before) },
            redo: { apply(after) }))
    }
    
    /// Knot tap: open the transition panel for the cut after `clip`.
    private func openTransition(for clip: EditingView.Clip) {
        engine.pause()
        transitionClipID = clip.id
        withAnimation { activeOverlay = .transition }
    }
    
    /// Toolbar "Files": the project's media library (EditingView+ProjectFiles.swift).
    // MARK: Voiceover
    
    /// The microphone button: opens the panel (the session talks to the editor through this host).
    private func openVoiceover() {
        if engine.isPlaying { engine.pause() }
        voiceover.host = makeVoiceoverHost()
        withAnimation { showVoiceover = true }
    }
    
    /// The panel closes; a running take ends and is kept.
    private func closeVoiceover() {
        voiceover.stopFromEditor()
        withAnimation { showVoiceover = false }
    }
    
    private func makeVoiceoverHost() -> VoiceoverSession.Host {
        VoiceoverSession.Host(
            playhead: { Float(engine.currentTime) },
            chooseTrack: { start in
                // The first track that holds only audio clips and is free from `start` on; else a new one at the end.
                for (i, t) in timeline.tracks.enumerated()
                where t.clips.allSatisfy({ $0.type == .audio && $0.startTime + $0.duration <= start }) {
                    return i
                }
                return timeline.tracks.count
            },
            beginPlayback: {
                engine.pause()
                // A selected clip would limit playback to itself.
                selectedClipID = nil
                selectedClipIDs = []
                updateToolbarState()
                voiceoverSavedSpeed = engine.previewSpeed
                voiceoverSavedReverse = engine.playsInReverse
                engine.previewSpeed = 1
                engine.playsInReverse = false
                engine.externalClock = true
                engine.isPlaying = true          // the timeline follows the playhead
                engine.playForVoiceover()
            },
            endPlayback: {
                engine.externalClock = false
                engine.pause()
                engine.previewSpeed = voiceoverSavedSpeed
                engine.playsInReverse = voiceoverSavedReverse
                engine.seek(to: engine.currentTime)
            },
            setProjectMuted: { muted in engine.player.volume = muted ? 0 : 1 },
            setClock: { t in engine.currentTime = t },
            speakerMix: {
                let built = CompositionBuilder.build(timeline: timeline, projectDir: URL(fileURLWithPath: project.projectPath),
                                                     forPreview: engine.settings.useProxyPreview)
                return (built.composition, built.audioMix)
            },
            projectPath: { project.projectPath },
            addClip: { fileName, start, duration, trackIndex, cleanup in
                let clip = Clip(clipName: fileName, startTime: start, duration: duration, trackIndex: trackIndex,
                                type: .audio, isClipHasAudio: true, width: 0, height: 0)
                clip.voiceCleanup = cleanup          // its cleaned copy is already written (VoiceCleanup.swift)
                if trackIndex < timeline.tracks.count {
                    commandManager.execute(AddClipCommand(track: timeline.tracks[trackIndex], clip: clip, onDeselect: {
                        if selectedClipID == clip.id { selectedClipID = nil; updateToolbarState() }
                    }))
                } else {
                    commandManager.execute(AddClipsCommand(timeline: timeline,
                                                           entries: [.init(clip: clip, trackIndex: timeline.tracks.count)],
                                                           onUndo: { if selectedClipID == clip.id { selectedClipID = nil; updateToolbarState() } }))
                }
                timeline.recalculateDuration()
                rebuildPreview()
                selectingClip(clip)
            }
        )
    }
    
    private func openProjectFiles() {
        engine.pause()
        withAnimation { activeOverlay = .projectFiles }
    }
    
    /// Toolbar "Mask": the mask panel (EditingView+Mask.swift) for the selected picture clip. The panel turns on
    /// canvas editing of the mask while it is open.
    private func openMaskEditor() {
        guard let clip = selectedClip, clip.isVisualClip || clip.type == .effect else { return }
        engine.pause()
        MaskEditState.shared.refresh = { [weak engine] in engine?.refreshFrame() }
        withAnimation { activeOverlay = .mask }
    }
    
    /// The several-clips toolbar: a panel for all selected clips it suits (ClipPeers.swift).
    private func openForSeveral(_ panel: OverlayType) {
        guard !selectedClipIDs.isEmpty else { return }
        engine.pause()
        MaskEditState.shared.refresh = { [weak engine] in engine?.refreshFrame() }
        MaskEditState.shared.selected = 0
        withAnimation { activeOverlay = panel }
    }
    
    /// Toolbar "Blend": how the selected picture clip mixes with what is below it (EditingView+Blend.swift).
    /// Toolbar "Crop": the internal crop / zoom / pan of the selected video / image clip (EditingView+Crop.swift).
    private func openCropEditor() {
        guard let clip = selectedClip, clip.type == .video || clip.type == .image else { return }
        engine.pause()
        showCropWindow = true
    }
    
    /// Toolbar "Tracking": the selected clip follows an object in a video clip it overlaps (EditingView+MotionTrackWindow.swift).
    private func openMotionTracking() {
        guard let clip = selectedClip, MotionTrackApply.canFollow(clip) else {
            motionTrackingNote = "Pick a text, picture or video clip first. It will follow an object in a video clip."
            return
        }
        guard !MotionTrackApply.targets(timeline, clip).isEmpty else {
            motionTrackingNote = "Put this clip over a video clip on another track first, then it can follow an object in that video."
            return
        }
        engine.pause()
        showMotionTracking = true
    }
    
    private var motionTrackStage: MotionTrackApply.Stage {
        MotionTrackApply.Stage(canvas: CGSize(width: engine.settings.videoWidth, height: engine.settings.videoHeight),
                               stretch: engine.settings.isStretchToFull, frameRate: projectFrameRate)
    }
    
    /// Toolbar "Freeze": holds the picture at the playhead for 3 s (EditingCommands+Freeze.swift).
    private func freezeSelectedClip() {
        guard let clip = selectedClip else { return }
        let t = Float(engine.currentTime)
        guard FreezeFrame.canFreeze(clip, at: t) else { return }
        engine.pause()
        let projectPath = project.projectPath
        Task {
            guard let still = await FreezeFrame.makeStill(of: clip, at: t, projectPath: projectPath) else { return }
            await MainActor.run {
                commandManager.execute(FreezeFrameCommand(timeline: timeline, clip: clip, time: t, stillName: still, frameRate: projectFrameRate))
                rebuildPreview()
            }
        }
    }
    
    /// Toolbar "Mirror": flips the clip's picture (left / right or top / bottom); one undo step.
    private func mirrorSelectedClip(horizontal: Bool) {
        guard let clip = selectedClip, clip.type == .video || clip.type == .image else { return }
        editPicture(clip, name: horizontal ? "Mirror left / right" : "Mirror top / bottom") {
            if horizontal { $0.videoProperties.flipH.toggle() } else { $0.videoProperties.flipV.toggle() }
        }
    }
    
    /// Toolbar "Rotate": a quarter turn clockwise; the rotation keyframes turn with it.
    private func rotateSelectedClip() {
        guard let clip = selectedClip, clip.type == .video || clip.type == .image else { return }
        editPicture(clip, name: "Rotate 90°") { c in
            c.videoProperties.valueRot += 90
            for i in c.keyframes.keyframes.indices where c.keyframes.keyframes[i].animates(.rot) { c.keyframes.keyframes[i].value.valueRot += 90 }
        }
    }
    
    private func editPicture(_ clip: EditingView.Clip, name: String, _ edit: (EditingView.Clip) -> Void) {
        let before = (clip.videoProperties, clip.keyframes)
        edit(clip)
        let after = (clip.videoProperties, clip.keyframes)
        guard before.0 != after.0 || before.1 != after.1 else { return }
        commandManager.execute(GenericCommand(
            description: name,
            undo: { clip.videoProperties = before.0; clip.keyframes = before.1; rebuildPreview() },
            redo: { clip.videoProperties = after.0; clip.keyframes = after.1; rebuildPreview() }))
        rebuildPreview()
    }
    
    private func openBlendEditor() {
        guard let clip = selectedClip, clip.isVisualClip else { return }
        engine.pause()
        withAnimation { activeOverlay = .blend }
    }
    
    /// Toolbar "Background": the chroma keys of the selected video / image clip (EditingView+Background.swift).
    private func openBackgroundEditor() {
        guard let clip = selectedClip, clip.type == .video || clip.type == .image else { return }
        engine.pause()
        // The panel's ruler drags re-render the paused preview through this hook (as the mask panel does).
        MaskEditState.shared.refresh = { [weak engine] in engine?.refreshFrame() }
        withAnimation { activeOverlay = .background }
    }
    
    /// Toolbar "Reverse" (EditingView+Reverse.swift): makes a reversed copy of the selected video clip's footage and plays it; pressed
    /// again it goes back to the original at once and deletes the copy.
    private func reverseSelectedClip() {
        guard let clip = selectedClip, clip.type == .video else { return }
        engine.pause()
        ReverseManager.shared.toggle(clip)
    }
    
    /// Toolbar "Audio": gain, pan, left / right volume and fades of the selected video or audio clip (EditingView+AudioPanel.swift).
    private func openAudioEditor() {
        guard let clip = selectedClip, clip.type == .audio || (clip.type == .video && clip.isClipHasAudio) else { return }
        engine.pause()
        withAnimation { activeOverlay = .audio }
    }
    
    /// Toolbar "Adjust": colour grading of the selected video or picture clip (EditingView+ColorPanel.swift).
    private func openColorEditor() {
        guard let clip = selectedClip, clip.type == .video || clip.type == .image else { return }
        engine.pause()
        withAnimation { activeOverlay = .adjust }
    }
    
    /// Toolbar "Speed": speed curve, smooth slow motion and velocity effects of the selected video or audio clip (EditingView+SpeedPanel.swift).
    private func openSpeedEditor() {
        guard let clip = selectedClip, clip.hasSource, clip.originalDuration > 0 else { return }
        engine.pause()
        withAnimation { activeOverlay = .speed }
    }
    
    /// Toolbar "Motion": optical flow and motion blur of the selected video clip (EditingView+MotionPanel.swift).
    private func openMotionEditor() {
        guard let clip = selectedClip, clip.type == .video else { return }
        engine.pause()
        // The panel's ruler drags re-render the paused preview through this hook (as the mask panel does).
        MaskEditState.shared.refresh = { [weak engine] in engine?.refreshFrame() }
        withAnimation { activeOverlay = .motion }
    }
    
    private func openClipEditor() {
        guard let clip = selectedClip else { return }
        // The Effect section's strength slider re-renders the paused preview through this hook (as the mask panel does).
        MaskEditState.shared.refresh = { [weak engine] in engine?.refreshFrame() }
        withAnimation {
            switch clip.type {
            case .text: activeOverlay = .textEdit
            case .effect: activeOverlay = .effectEdit      // no picture properties: its own panel
            default: activeOverlay = .videoProperties
            }
        }
    }
    
    /// addKeyframeButton
    private func addKeyframeToSelectedClip() {
        guard let clip = selectedClip else { return }
        let time = Float(engine.currentTime)
        let before = clip.keyframes
        let fps = projectFrameRate
        // Probe on a copy first so an out-of-range / duplicate press doesn't push a no-op undo entry.
        // This button keys EVERY property, from the look at the playhead (so nothing jumps); the diamonds
        // in the clip properties key a single property.
        var probe = before
        let local = time - clip.startTime
        guard local >= 0, local <= clip.duration else { return }
        let look = before.resolved(base: clip.videoProperties, clipStartTime: clip.startTime, at: time)
        if let i = probe.keyframes.firstIndex(where: { abs($0.time - local) <= EditingView.minimumKeyframeSpacing }) {
            // A keyframe of some properties is already here: make it hold all of them.
            guard probe.keyframes[i].channels != nil else { return }
            probe.keyframes[i].channels = nil
            probe.keyframes[i].value = look
        } else {
            probe.keyframes.append(EditingView.Keyframe(time: local, value: look, easing: Constants.KEYFRAME_DEFAULT_EASING))
            probe.sortKeyframes()
            probe.reassignKeyframes(frameRate: fps)
        }
        let after = probe
        commandManager.execute(GenericCommand(
            description: "Add Keyframe: \(clip.clipName)",
            undo: { clip.keyframes = before },
            redo: { clip.keyframes = after }
        ))
        rebuildPreview()
    }
    
    /// "Copy keys": the selected clip's keyframes go on the pasteboard (KeyframeClipboard.swift).
    private func copyKeyframes() {
        guard let clip = selectedClip, !clip.keyframes.keyframes.isEmpty else { return }
        cancelPendingCut()                      // the pasteboard no longer holds the cut
        _ = writePasteboard(clip.keyframes)
    }
    
    /// "Paste keys": every selected clip gets the copied keyframes in place of its own, as one undo step.
    private func pasteKeyframes() {
        guard let text = UIPasteboard.general.string, let keys = KeyframeClipboard.parse(text) else {
            keyframeNotice = L("Copy a clip's keyframes first.")
            return
        }
        let clips = orderedSelectionClips()
        guard !clips.isEmpty else { return }
        let new = KeyframeClipboard.pasted(keys, frameRate: projectFrameRate)
        let batch = BatchCommand("Paste keyframes")
        for c in clips {
            let old = c.keyframes, oldTracking = c.motionTracking, oldDuration = c.duration
            let speedMoves = old.isAnimated(.speed) || new.isAnimated(.speed)      // the clip's length follows its speed
            batch.add(GenericCommand(description: "Keyframes: \(c.clipName)",
                                     undo: { c.keyframes = old; c.motionTracking = oldTracking; c.duration = oldDuration },
                                     redo: { c.keyframes = new; c.motionTracking = nil; if speedMoves { c.refitDuration() } }))
        }
        commandManager.execute(batch)
        timeline.recalculateDuration()
        rebuildPreview()
    }
    
    /// restateButton — reset a clip's properties to defaults.
    private func restateSelectedClip() {
        guard let clip = selectedClip else { return }
        restate([clip])
    }
    
    private func restateSelectedClips() {
        restate(allClips().filter { selectedClipIDs.contains($0.id) })
    }
    
    private func restate(_ clips: [EditingView.Clip]) {
        guard !clips.isEmpty else { return }
        let batch = BatchCommand("Restate")
        for c in clips {
            let old = c.videoProperties
            batch.add(GenericCommand(description: "Restate: \(c.clipName)",
                                     undo: { c.videoProperties = old },
                                     redo: { c.videoProperties = EditingView.VideoProperties() }))
        }
        commandManager.execute(batch)
        rebuildPreview()
    }
    
    // MARK: - Clips Toolbar Actions (multi-select)
    
    private func deleteSelectedClips() {
        let clips = allClips().filter { selectedClipIDs.contains($0.id) }
        guard !clips.isEmpty else { return }
        let batch = BatchCommand("Delete Multiple Clips")
        for clip in clips { batch.add(DeleteClipCommand(timeline: timeline, clip: clip)) }
        commandManager.execute(batch)
        selectedClipIDs.removeAll()
        updateToolbarState()
        timeline.recalculateDuration()
        rebuildPreview()
    }
    
    private func cloneSelectedClips() {
        let clips = allClips().filter { selectedClipIDs.contains($0.id) }
        guard !clips.isEmpty else { return }
        let batch = BatchCommand("Clone Multiple Clips")
        var pending: [Int: [EditingView.Clip]] = [:]     // clones already placed, per track
        var placed: [(track: EditingView.Track, clone: EditingView.Clip)] = []
        for clip in clips where clip.trackIndex >= 0 && clip.trackIndex < timeline.tracks.count {
            let track = timeline.tracks[clip.trackIndex]
            let clone = makeClone(of: clip, pending: pending[clip.trackIndex] ?? [])
            pending[clip.trackIndex, default: []].append(clone)
            placed.append((track: track, clone: clone))
        }
        // The copies form their own groups: they never join the groups of the originals.
        ClipGrouping.remapForCopy(placed.map { $0.clone }, idOf: { $0.groupId }, setId: { $0.groupId = $1 })
        for p in placed { batch.add(AddClipCommand(track: p.track, clip: p.clone)) }
        commandManager.execute(batch)
        timeline.recalculateDuration()
        rebuildPreview()
    }
    
    // MARK: - Clipboard: copy / cut / paste / duplicate track (Desktop: handleCopy / handleCut / handlePaste / pasteTrack)
    //
    // Copy writes the selected clips to the pasteboard as a JSON ARRAY of clips (the same format Desktop and Android write; with no
    // clip selected, the selected track as one track object). Cut writes the same and dims the clips: they are only MOVED when pasted.
    // Paste puts the group at the playhead keeping its layout (gaps in time, spacing between tracks): the earliest pasted clip starts
    // at the playhead (right after the selection when the playhead sits on its start), the topmost clip goes on the topmost selected
    // track (or the selected track, else its own track). Missing tracks are created. One undo step each.
    
    private var selectedTrack: EditingView.Track? {
        guard let id = selectedTrackID else { return nil }
        return timeline.tracks.first(where: { $0.id == id })
    }
    
    /// The selected clips (single or multi) in timeline order: track, then start time.
    private func orderedSelectionClips() -> [EditingView.Clip] {
        let ids: Set<UUID> = selectedClipID.map { Set([$0]) } ?? selectedClipIDs
        return allClips().filter { ids.contains($0.id) }.sorted { ($0.trackIndex, $0.startTime) < ($1.trackIndex, $1.startTime) }
    }
    
    private func writePasteboard<T: Encodable>(_ value: T) -> String? {
        guard let data = try? JSONEncoder().encode(value), let json = String(data: data, encoding: .utf8) else { return nil }
        UIPasteboard.general.string = json
        return json
    }
    
    private func copySelection() {
        let clips = orderedSelectionClips()
        if !clips.isEmpty {
            cancelPendingCut()                  // a new copy replaces the cut
            _ = writePasteboard(clips)
        } else if let track = selectedTrack {
            cancelPendingCut()
            _ = writePasteboard(track)
        }
    }
    
    private func cutSelection() {
        let clips = orderedSelectionClips()
        guard !clips.isEmpty else { return }
        cancelPendingCut()
        guard let json = writePasteboard(clips) else { return }
        pendingCutPayload = json
        for c in clips { c.isCutPending = true }
    }
    
    private func cancelPendingCut() {
        for c in allClips() where c.isCutPending { c.isCutPending = false }
        pendingCutPayload = nil
    }
    
    private func pasteFromClipboard() {
        guard let text = UIPasteboard.general.string, let data = text.data(using: .utf8) else { return }
        let cutClips = allClips().filter { $0.isCutPending }
        if !cutClips.isEmpty {
            if text == pendingCutPayload { pasteCut(cutClips); return }     // moves the cut clips
            cancelPendingCut()                  // the pasteboard moved on: a normal paste
        }
        guard let root = try? JSONSerialization.jsonObject(with: data) else { return }   // not JSON: ignored
        if let obj = root as? [String: Any], obj["clips"] != nil, obj["type"] == nil {
            pasteTrack(data)
            return
        }
        var pasted: [EditingView.Clip] = []
        if root is [Any] {
            pasted = (try? JSONDecoder().decode([EditingView.Clip].self, from: data)) ?? []
        } else if let one = try? JSONDecoder().decode(EditingView.Clip.self, from: data) {
            pasted = [one]
        }
        guard !pasted.isEmpty else { return }
        pasteClips(pasted)
    }
    
    /// A clip read from the pasteboard may come from another project or platform: derive what a loaded clip needs.
    private func prepareForPaste(_ clips: [EditingView.Clip]) {
        for c in clips where c.originalDuration <= 0 {
            c.originalDuration = c.startClipTrim + c.duration + c.endClipTrim
        }
        // The copies form their own groups: they never join the groups of the originals.
        ClipGrouping.remapForCopy(clips, idOf: { $0.groupId }, setId: { $0.groupId = $1 })
    }
    
    private func pasteClips(_ pasted: [EditingView.Clip], at drop: ClipPresetsView.Drop? = nil) {
        prepareForPaste(pasted)
        let plan = drop.map {
            ClipGroupMath.planPaste(groupMinStart: pasted.map { $0.startTime }.min() ?? 0, groupMinTrack: max(0, pasted.map { $0.trackIndex }.min() ?? 0),
                                    anchorStart: $0.time, baseTrack: $0.row)
        } ?? computePastePlan(pasted)
        var entries: [AddClipsCommand.Entry] = []
        for c in pasted {
            let newTrack = max(0, c.trackIndex + plan.trackShift)
            let newStart = max(0, c.startTime + plan.timeShift)
            let shift = newStart - c.startTime
            if c.endTransition != nil {         // keep its settings, move it along with the clip
                c.endTransition?.trackIndex = newTrack
                c.endTransition?.startTime += shift
            }
            c.startTime = newStart
            c.trackIndex = newTrack
            entries.append(AddClipsCommand.Entry(clip: c, trackIndex: newTrack))
        }
        let ids = Set(pasted.map { $0.id })
        commandManager.execute(AddClipsCommand(timeline: timeline, entries: entries, onUndo: {
            if let cid = selectedClipID, ids.contains(cid) { selectedClipID = nil }
            selectedClipIDs.subtract(ids)
            updateToolbarState()
        }))
        selectAfterPaste(pasted)
        timeline.recalculateDuration()
        rebuildPreview()
    }
    
    /// Paste after a cut: the SAME clips are moved to the paste position (keeping their identity and settings) instead of being
    /// copied and the old ones deleted. The cut is then used up: pasting again inserts copies as usual.
    private func pasteCut(_ group: [EditingView.Clip]) {
        let ordered = group.sorted { ($0.trackIndex, $0.startTime) < ($1.trackIndex, $1.startTime) }
        let plan = computePastePlan(ordered, ignoring: Set(ordered.map { $0.id }))
        let entries = ordered.map {
            MoveClipsCommand.Entry(clip: $0, fromStart: $0.startTime, toStart: max(0, $0.startTime + plan.timeShift),
                                   fromTrack: $0.trackIndex, toTrack: max(0, $0.trackIndex + plan.trackShift))
        }
        let nothingChanges = entries.allSatisfy { abs($0.toStart - $0.fromStart) < 1e-6 && $0.toTrack == $0.fromTrack }
        cancelPendingCut()
        guard !nothingChanges else { return }
        commandManager.execute(MoveClipsCommand(timeline: timeline, entries: entries))
        selectAfterPaste(ordered)
        timeline.recalculateDuration()
        rebuildPreview()
    }
    
    /// Where a pasted (or cut-and-pasted) group lands — Desktop's computePastePlan.
    /// - Parameter ignoring: clips that must not count as "the selection" (the cut clips, which are about to move).
    private func computePastePlan(_ group: [EditingView.Clip], ignoring: Set<UUID> = []) -> (timeShift: Float, trackShift: Int) {
        let groupMinStart = group.map { $0.startTime }.min() ?? 0
        let groupMinTrack = max(0, group.map { $0.trackIndex }.min() ?? 0)
        let current = Float(engine.currentTime)
        var anchorStart = max(0, current)
        var baseTrack = groupMinTrack
        let selection = orderedSelectionClips().filter { !ignoring.contains($0.id) }
        if !selection.isEmpty {
            baseTrack = selection.map { $0.trackIndex }.min() ?? baseTrack
            let selMinStart = selection.map { $0.startTime }.min() ?? 0
            let selMaxEnd = selection.map { $0.startTime + $0.duration }.max() ?? 0
            if abs(current - selMinStart) < 0.001 { anchorStart = selMaxEnd }
        } else if let track = selectedTrack {
            baseTrack = track.timelineIndex     // a track is selected, no clip: paste onto that track
        }
        return ClipGroupMath.planPaste(groupMinStart: groupMinStart, groupMinTrack: groupMinTrack,
                                       anchorStart: anchorStart, baseTrack: baseTrack)
    }
    
    /// The pasted clips become the selection (one clip: a normal selection with its own toolbar).
    private func selectAfterPaste(_ clips: [EditingView.Clip]) {
        selectedTrackID = nil
        if clips.count == 1 {
            isMultiSelectMode = false
            selectedClipIDs = []
            selectedClipID = clips[0].id
        } else {
            isMultiSelectMode = true
            selectedClipID = nil
            selectedClipIDs = Set(clips.map { $0.id })
        }
        updateToolbarState()
    }
    
    /// A copied track goes right below the selected track (or at the end); one undo step.
    private func pasteTrack(_ data: Data) {
        guard let copy = try? JSONDecoder().decode(EditingView.Track.self, from: data) else { return }
        insertTrackCopy(copy)
    }
    
    /// Duplicate track: a deep copy of the selected track (new clips, groups of its own) right below it.
    private func duplicateSelectedTrack() {
        guard let track = selectedTrack,
              let data = try? JSONEncoder().encode(track),
              let copy = try? JSONDecoder().decode(EditingView.Track.self, from: data) else { return }
        insertTrackCopy(copy)
    }
    
    private func insertTrackCopy(_ copy: EditingView.Track) {
        prepareForPaste(copy.clips)
        var at = timeline.tracks.count
        if let sel = selectedTrack, let i = timeline.tracks.firstIndex(where: { $0.id == sel.id }) { at = i + 1 }
        let copyID = copy.id
        commandManager.execute(InsertTrackCommand(timeline: timeline, track: copy, at: at, onUndo: {
            if selectedTrackID == copyID { selectedTrackID = nil }
            updateToolbarState()
        }))
        selectedTrackID = copy.id
        selectedClipID = nil
        selectedClipIDs = []
        isMultiSelectMode = false
        updateToolbarState()
        timeline.recalculateDuration()
        rebuildPreview()
    }
    
    // MARK: - Clip and track files (see EditingView+FileExchange.swift)

    /// "Export" on the clip toolbar: the selected clip as a JSON file (several clips: a JSON array).
    private func exportSelectedClipsFile() {
        let clips = orderedSelectionClips()
        guard !clips.isEmpty else { return }
        let data = clips.count == 1 ? prettyJSON(clips[0]) : prettyJSON(clips)
        guard let data else { fileExchangeNote = L("The clip could not be saved."); return }
        let name = clips.count == 1 ? safeExportFileName(clips[0].clipName) : "selection"
        jsonExport = JSONExport(name: "export_clip_" + name, data: data)       // Android's name
    }

    /// "Export track" on the track toolbar: the selected track as a JSON file.
    private func exportSelectedTrackFile() {
        guard let track = selectedTrack else { return }
        guard let data = prettyJSON(track) else { fileExchangeNote = L("The track could not be saved."); return }
        jsonExport = JSONExport(name: "export_track_\(track.timelineIndex)", data: data)    // Android's name
    }

    /// A clip file goes in like a paste (its earliest clip at the playhead, on the selected track); a track file goes right below the
    /// selected track (or at the end). One undo step each. Their clips name files of the project they came from: a missing file shows
    /// as missing media.
    private func importJSONFile(_ kind: JSONImportKind, _ url: URL) {
        let access = url.startAccessingSecurityScopedResource()
        defer { if access { url.stopAccessingSecurityScopedResource() } }
        guard let data = try? Data(contentsOf: url) else { fileExchangeNote = L("The file could not be read."); return }
        let root = try? JSONSerialization.jsonObject(with: data)
        if (root as? [String: Any])?["format"] as? String == ClipPreset.format {
            do { addPreset(try ClipPreset.parse(data)) } catch { fileExchangeNote = error.localizedDescription }
            return
        }
        let isTrackFile = (root as? [String: Any]).map { $0["clips"] != nil && $0["type"] == nil } ?? false
        switch kind {
        case .clip:
            if isTrackFile { fileExchangeNote = L("This file is a track. Use Import track."); return }
            var imported: [EditingView.Clip] = []
            if root is [Any] {
                imported = (try? JSONDecoder().decode([EditingView.Clip].self, from: data)) ?? []
            } else if let one = try? JSONDecoder().decode(EditingView.Clip.self, from: data) {
                imported = [one]
            }
            guard !imported.isEmpty else { fileExchangeNote = L("This file is not a clip."); return }
            pasteClips(imported)
        case .track:
            guard isTrackFile, let track = try? JSONDecoder().decode(EditingView.Track.self, from: data) else {
                fileExchangeNote = L("This file is not a track.")
                return
            }
            insertTrackCopy(track)
        }
    }

    /// "Save preset" on the clip toolbars: the selected clips (the dialog asks for the name).
    private func savePreset() {
        let clips = orderedSelectionClips()
        if !clips.isEmpty { presetClips = clips }
    }

    private var presetCanvas: (width: Int, height: Int, frameRate: Int) {
        (engine.settings.videoWidth, engine.settings.videoHeight, projectFrameRate)
    }

    /// A preset picked in the list goes in like a paste, at the playhead or where it was dropped.
    private func addPreset(_ preset: ClipPreset, at drop: ClipPresetsView.Drop? = nil) {
        do {
            let hasMedia = !preset.media.isEmpty
            pasteClips(try preset.clips(forProject: project.projectPath, frameRate: projectFrameRate), at: drop)
            if preset.usesMissingFont(inProject: project.projectPath) { presetToast = L("This preset uses a font that isn't in the project.") }
            else if hasMedia { presetToast = L("Added. Open Files and replace the grey file with your own.") }
        } catch { fileExchangeNote = error.localizedDescription }
    }

    // MARK: - Default / Track Toolbar Actions
    
    /// "Cut" on the Default toolbar and "Cut" on the Track toolbar both call this — Android
    /// wires both `toolbarDefault` and `toolbarTrack`'s `splitMediaButton` to the identical
    /// handler: split the selected clip if the playhead is over it, else split every clip
    /// the playhead intersects.
    private func splitAtPlayhead() {
        let t = Float(engine.currentTime)
        let affected = timeline.clipsAtCurrentTime(t)
        if let id = selectedClipID, let clip = affected.first(where: { $0.id == id }) {
            commandManager.execute(SplitClipCommand(timeline: timeline, clip: clip, globalSplitTime: t, frameRate: projectFrameRate))
        } else if !affected.isEmpty {
            let batch = BatchCommand("Split Clips at Playhead")
            // Several clips of one group cut at once: their right halves form a group of their own (a lone one stays in the group).
            let rightIds = ClipGrouping.rightHalfIds(affected, idOf: { $0.groupId })
            for (clip, rightId) in zip(affected, rightIds) {
                batch.add(SplitClipCommand(timeline: timeline, clip: clip, globalSplitTime: t, frameRate: projectFrameRate, rightHalfGroupId: rightId))
            }
            commandManager.execute(batch)
        } else {
            return
        }
        timeline.recalculateDuration()
        rebuildPreview()
    }
    
    /// Delete-track button: a track that still holds clips asks first (it takes every clip with it).
    private func deleteSelectedTrack() {
        guard let id = selectedTrackID, let track = timeline.tracks.first(where: { $0.id == id }) else { return }
        if track.clips.isEmpty {
            performDeleteTrack(id: id)
        } else {
            pendingTrackDeletion = id
        }
    }
    
    /// Goes through the command manager so it can be undone, and so the undo history stays consistent.
    private func performDeleteTrack(id: UUID) {
        guard let track = timeline.tracks.first(where: { $0.id == id }) else { return }
        commandManager.execute(DeleteTrackCommand(timeline: timeline, track: track, onDeselect: {
            let removed = Set(track.clips.map(\.id))
            selectedTrackID = nil
            if let cid = selectedClipID, removed.contains(cid) { selectedClipID = nil }
            selectedClipIDs.subtract(removed)
            updateToolbarState()
        }))
        rebuildPreview()
    }
    
    // MARK: - Auto captions and Translate (TextAi/)

    /// The Captions / Translate buttons: stop playback and open the sheet.
    private func openTextAi(_ kind: TextAiKind) {
        engine.pause()
        textAiSheet = kind
    }

    /// What the two sheets need from the editor. Every change they make is ONE undo step (and rebuilds the preview).
    private func textAiHost() -> TextAiHost {
        TextAiHost(
            timeline: timeline,
            projectPath: project.projectPath,
            frameRate: projectFrameRate,
            videoHeight: engine.settings.videoHeight,
            selectedClips: {
                let ids = selectedClipIDs.union(selectedClipID.map { [$0] } ?? [])
                return allClips().filter { ids.contains($0.id) }
            },
            captionPicks: captionPicks,
            placeCaptions: { clips, replaceOld in placeCaptionClips(clips, replaceOld: replaceOld) },
            replaceTexts: { pairs in applyTranslatedTexts(pairs) },
            addTranslatedCopies: { pairs in placeTranslatedCopies(pairs) })
    }

    /// Puts the generated captions on ONE new track (or, replacing the previous captions, on the track they were on), as a single undo
    /// step. They already share one group id, so the whole transcript moves as one.
    private func placeCaptionClips(_ clips: [EditingView.Clip], replaceOld: Bool) {
        guard !clips.isEmpty else { return }
        let batch = BatchCommand("Generate captions")
        var track = timeline.tracks.count                 // a new track on top
        if replaceOld {
            let old = allClips().filter { ($0.groupId ?? "").hasPrefix(CaptionsModel.groupPrefix) }
            if !old.isEmpty {
                if let first = old.first?.trackIndex, old.allSatisfy({ $0.trackIndex == first }) { track = first }
                for c in old {
                    batch.add(DeleteClipCommand(timeline: timeline, clip: c, onDeselect: { clearSelectionAfterTextAi() }))
                }
            }
        }
        let entries = clips.map { AddClipsCommand.Entry(clip: $0, trackIndex: track) }
        batch.add(AddClipsCommand(timeline: timeline, entries: entries, onUndo: { clearSelectionAfterTextAi() }))
        commandManager.execute(batch)
        timeline.recalculateDuration()
        rebuildPreview()
    }

    /// Replaces the text of the clips in one undo step.
    private func applyTranslatedTexts(_ pairs: [(clip: EditingView.Clip, text: String)]) {
        guard !pairs.isEmpty else { return }
        let batch = BatchCommand("Translate text")
        for p in pairs {
            batch.add(ClipPropertyCommand<String?>(clip: p.clip, propertyName: "text", oldValue: p.clip.textContent,
                                                   newValue: p.text, setter: { clip, value in clip.textContent = value }))
        }
        commandManager.execute(batch)
        rebuildPreview()
    }

    /// Adds each translated twin at the time of its original, as one undo step. The twins of one track go on one new track above
    /// everything (so twins never overlap each other), the twins of another track on the next new track.
    private func placeTranslatedCopies(_ pairs: [(original: EditingView.Clip, twin: EditingView.Clip)]) {
        guard !pairs.isEmpty else { return }
        let first = timeline.tracks.count
        var rowOfTrack: [Int: Int] = [:]
        var entries: [AddClipsCommand.Entry] = []
        for p in pairs {
            let row = rowOfTrack[p.original.trackIndex] ?? rowOfTrack.count
            rowOfTrack[p.original.trackIndex] = row
            entries.append(AddClipsCommand.Entry(clip: p.twin, trackIndex: first + row))
        }
        commandManager.execute(AddClipsCommand(timeline: timeline, entries: entries, onUndo: { clearSelectionAfterTextAi() }))
        timeline.recalculateDuration()
        rebuildPreview()
    }

    private func clearSelectionAfterTextAi() {
        selectedClipID = nil
        selectedClipIDs = []
        updateToolbarState()
    }
    
    /// Equivalent of Android's `addTextButton` handler — adds a default "Simple text" clip
    /// to the selected track at the playhead. Preview compositing for text clips isn't
    /// implemented yet (that's the AVFoundation/Core Animation overlay work tracked
    /// separately), so the clip appears on the timeline but won't render in the player.
    private func addTextClip() {
        guard let id = selectedTrackID, let trackIndex = timeline.tracks.firstIndex(where: { $0.id == id }) else { return }
        // At the playhead, or the first gap after it that fits, so the text never covers another clip.
        let start = timeline.tracks[trackIndex].firstFreeStart(from: Float(engine.currentTime), duration: 3)
        let clip = Clip(clipName: "TEXT", startTime: start, duration: 3, trackIndex: trackIndex, type: .text, isClipHasAudio: false, width: 0, height: 0)
        clip.textContent = "Simple text"
        clip.fontSize = 30
        commandManager.execute(AddClipCommand(track: timeline.tracks[trackIndex], clip: clip))
        timeline.recalculateDuration()
        rebuildPreview()
    }
    
    /// Equivalent of Android's `addEffectButton` handler: places an EFFECT clip (an adjustment layer,
    /// see EditingView+Effects.swift) and opens the effect picker so the style is chosen right away.
    private func addEffectClip() {
        guard let id = selectedTrackID, let trackIndex = timeline.tracks.firstIndex(where: { $0.id == id }) else { return }
        let start = Float(engine.currentTime)
        let clip = Clip(clipName: "EFFECT", startTime: start, duration: 3, trackIndex: trackIndex, type: .effect, isClipHasAudio: false, width: 0, height: 0)
        clip.effect = EffectTemplate(type: nil, style: EffectCatalog.styles[0].key, duration: 3, offset: Double(start))
        commandManager.execute(AddClipCommand(track: timeline.tracks[trackIndex], clip: clip))
        timeline.recalculateDuration()
        rebuildPreview()
        selectedClipID = clip.id
        updateToolbarState()
        withAnimation { activeOverlay = .effectEdit }
    }
    
    /// Equivalent of Android's `selectAllButton` — enters multi-select and selects every
    /// clip on the currently-selected track.
    private func selectAllInTrack() {
        guard let id = selectedTrackID, let track = timeline.tracks.first(where: { $0.id == id }) else { return }
        isMultiSelectMode = true
        selectedClipID = nil
        // A clip of a group brings the whole group along, even from other tracks.
        selectedClipIDs = Set(ClipGrouping.expand(track.clips, in: allClips(), idOf: { $0.groupId }).map { $0.id })
        updateToolbarState()
    }
    
    /// Equivalent of Android's `autoSnapButton` — lines clips up back-to-back in start-time
    /// order, removing gaps and overlaps within the selected track.
    private func autoSnapTrack() {
        guard let id = selectedTrackID, let track = timeline.tracks.first(where: { $0.id == id }) else { return }
        track.sortClips()
        guard track.clips.count > 1 else { return }
        for i in 1..<track.clips.count {
            let prev = track.clips[i - 1]
            track.clips[i].startTime = prev.startTime + prev.duration
        }
        timeline.recalculateDuration()
        rebuildPreview()
    }
    
    private func handleFileImport(_ result: Result<[URL], Error>) {
        guard let trackID = selectedTrackID,
              let trackIndex = timeline.tracks.firstIndex(where: { $0.id == trackID }) else { return }
        
        switch result {
        case .success(let urls):
            Task {
                for url in urls {
                    // NOTE: startAccessingSecurityScopedResource() returning false does NOT
                    // always mean access failed - it can simply mean the resource doesn't
                    // require scoping. Gating on it here caused every imported file to be
                    // silently skipped. We still track it so we only stop what we started.
                    let didStartAccessing = url.startAccessingSecurityScopedResource()
                    defer {
                        if didStartAccessing {
                            url.stopAccessingSecurityScopedResource()
                        }
                    }
                    
                    // Shared with the Project Files panel (ProjectFiles.swift): a different file with
                    // a taken name gets "name (1).ext" instead of silently standing in for the old
                    // one, and audio files become AUDIO clips (they used to become VIDEO).
                    let filename: String
                    do {
                        filename = try ProjectLibrary.importFile(url, projectPath: project.projectPath)
                    } catch {
                        print("File copy error: \(error)")
                        continue
                    }
                    let targetUrl = ProjectLibrary.mediaURL(project.projectPath, filename)
                    // .mkv / .avi ...: wait for the playable copy (it has the duration), or skip a file that can't be converted
                    if MediaCompat.needsConversion(filename), !(await ConvertManager.shared.convertAndWait(source: filename)) { continue }
                    let info = await MediaProbe.probe(targetUrl)
                    let hasAudio = info.hasAudio
                    let trackWidth = info.width
                    let trackHeight = info.height
                    let finalDuration = max(0.5, info.duration) // Guard against 0 duration
                    let type: EditingView.ClipType = info.kind == .audio ? .audio : (info.kind == .image ? .image : .video)

                    await MainActor.run {
                        let newClip = Clip(
                            clipName: filename,
                            startTime: Float(engine.currentTime),
                            duration: Float(finalDuration),
                            trackIndex: trackIndex,
                            type: type,
                            isClipHasAudio: hasAudio,
                            width: trackWidth,
                            height: trackHeight
                        )
                        timeline.tracks[trackIndex].clips.append(newClip)
                        engine.seek(to: engine.currentTime + Double(finalDuration))
                        // Recompute from actual clip end times (max of startTime + duration
                        // across every track), matching Android's Track.getTrackEndTime() /
                        // Timeline.recalculateDuration() — NOT the old placeholder, which only
                        // tracked how far the playhead had moved and had no real relationship
                        // to where clips actually end.
                        timeline.recalculateDuration()
                    }
                }
                
                await MainActor.run {
                    rebuildPreview()
                }
            }
        case .failure(let error):
            print("Failed to import media: \(error)")
        }
    }
    
    private func addTrack() {
        let newTrack = Track(timelineIndex: timeline.tracks.count)
        withAnimation { timeline.tracks.append(newTrack) }
        scheduleAutosave()
    }
    
    // MARK: - Helpers
    
    private func formatTime(_ seconds: Double) -> String {
        let m = Int(seconds) / 60
        let s = Int(seconds) % 60
        let cs = Int((seconds.truncatingRemainder(dividingBy: 1)) * 100)
        return String(format: "%02d:%02d.%02d", m, s, cs)
    }
}

// MARK: - Tracking Horizontal ScrollView

/// A UIScrollView-backed horizontal scroll wrapper.
///
/// SwiftUI's `ScrollView` + a `GeometryReader`/`PreferenceKey` in `.background()` is a common
/// trick for reading scroll offset, but it does not reliably re-run on every frame of an
/// interactive drag — especially when nested inside another ScrollView, as the timeline is here
/// (vertical ScrollView containing this horizontal one). That gap is what caused the time
/// readout and ruler to look frozen while the timeline content visibly scrolled: the content
/// moved via the ScrollView's own rendering, but `offset` (and therefore `engine.currentTime`)
/// never got updated to match.
///
/// `UIScrollView.scrollViewDidScroll(_:)` fires on every scroll frame, guaranteed, so driving
/// the offset binding from there keeps the ruler/readout in sync with the actual scroll position.
/// The timeline's horizontal scroll view, for turning a screen point into a (track, time): a file dragged out of Project Files.
enum TimelineScrollRegistry {
    static weak var scrollView: UIScrollView?
}

struct TrackingHScrollView<Content: View>: UIViewRepresentable {
    @Binding var offset: CGFloat
    let contentWidth: CGFloat
    let contentHeight: CGFloat
    /// Fired from `scrollViewWillBeginDragging`, which UIKit calls only for a genuine
    /// user touch-drag — never for the programmatic `contentOffset.x` writes this same
    /// view makes in `updateUIView`. Safe hook for "user grabbed the timeline" logic
    /// (e.g. pausing playback) without misfiring on our own scroll-syncing.
    var onDragBegin: (() -> Void)? = nil
    /// Raw contentOffset.x on every scroll frame that comes from the user's finger (dragging or
    /// the deceleration after a flick) — never for our own programmatic offset writes.
    var onUserScroll: ((CGFloat) -> Void)? = nil
    /// The finger lifted and any flick deceleration finished.
    var onUserScrollEnd: (() -> Void)? = nil
    /// Long press anywhere on the content, in CONTENT coordinates. For `.began` the return value
    /// decides whether the gesture may begin (false = nothing to drag here); for the other phases
    /// it is ignored.
    var onLongPress: ((ClipLongPressPhase, CGPoint) -> Bool)? = nil
    /// Asked every frame while a long press is active: how fast (points a second) a finger at an edge scrolls the
    /// timeline (selection rectangle, a clip that is moved). 0 = it doesn't.
    var edgeScrollSpeed: (() -> CGFloat)? = nil
    let content: Content

    init(offset: Binding<CGFloat>, contentWidth: CGFloat, contentHeight: CGFloat, onDragBegin: (() -> Void)? = nil, onUserScroll: ((CGFloat) -> Void)? = nil, onUserScrollEnd: (() -> Void)? = nil, onLongPress: ((ClipLongPressPhase, CGPoint) -> Bool)? = nil, edgeScrollSpeed: (() -> CGFloat)? = nil, @ViewBuilder content: () -> Content) {
        self._offset = offset
        self.contentWidth = contentWidth
        self.contentHeight = contentHeight
        self.onDragBegin = onDragBegin
        self.onUserScroll = onUserScroll
        self.onUserScrollEnd = onUserScrollEnd
        self.onLongPress = onLongPress
        self.edgeScrollSpeed = edgeScrollSpeed
        self.content = content()
    }

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeUIView(context: Context) -> UIScrollView {
        let scrollView = UIScrollView()
        scrollView.showsHorizontalScrollIndicator = false
        scrollView.showsVerticalScrollIndicator = false
        scrollView.delegate = context.coordinator
        scrollView.backgroundColor = .clear
        TimelineScrollRegistry.scrollView = scrollView

        let hosting = UIHostingController(rootView: content)
        hosting.view.backgroundColor = .clear
        scrollView.addSubview(hosting.view)
        context.coordinator.hostingController = hosting
        
        // Long press = pick up a clip. Moving before it fires (scrubbing) fails it and the
        // scroll view takes the touch as usual — that is what keeps scrubbing from grabbing clips.
        let longPress = UILongPressGestureRecognizer(target: context.coordinator.longPressHandler,
                                                     action: #selector(ClipLongPressHandler.handle(_:)))
        longPress.minimumPressDuration = 0.4
        longPress.allowableMovement = 10
        // Once it fires, the content (SwiftUI tap/trim gestures) must not also see the touch,
        // otherwise releasing the drag could also "tap" a clip.
        longPress.cancelsTouchesInView = true
        longPress.delegate = context.coordinator.longPressHandler
        scrollView.addGestureRecognizer(longPress)
        return scrollView
    }

    func updateUIView(_ uiView: UIScrollView, context: Context) {
        context.coordinator.parent = self
        context.coordinator.longPressHandler.onLongPress = onLongPress
        context.coordinator.longPressHandler.edgeScrollSpeed = edgeScrollSpeed
        context.coordinator.hostingController?.rootView = content

        let size = CGSize(width: contentWidth, height: contentHeight)
        context.coordinator.hostingController?.view.frame = CGRect(origin: .zero, size: size)
        if uiView.contentSize != size {
            uiView.contentSize = size
        }
        // Only push programmatic changes (e.g. playback-driven seeks) into the UIScrollView;
        // avoid fighting the user's own finger during an active drag.
        // Not while a long-press gesture drives the offset itself (edge scrolling): the binding lags a run-loop behind.
        if !context.coordinator.longPressHandler.isGestureActive && !TimelineTrimScroller.shared.isScrolling && abs(uiView.contentOffset.x - offset) > 0.5 {
            uiView.contentOffset.x = offset
        }
    }

    class Coordinator: NSObject, UIScrollViewDelegate {
        var parent: TrackingHScrollView
        var hostingController: UIHostingController<Content>?
        /// Non-generic on purpose: @objc selectors inside a class nested in a generic type are fragile.
        let longPressHandler = ClipLongPressHandler()
        init(_ parent: TrackingHScrollView) { self.parent = parent }

        private var isUserScrolling = false
        func scrollViewWillBeginDragging(_ scrollView: UIScrollView) {
            isUserScrolling = true
            parent.onDragBegin?()
        }

        func scrollViewDidEndDragging(_ scrollView: UIScrollView, willDecelerate decelerate: Bool) {
            if !decelerate {
                isUserScrolling = false
                parent.onUserScrollEnd?()
            }
        }

        func scrollViewDidEndDecelerating(_ scrollView: UIScrollView) {
            isUserScrolling = false
            parent.onUserScrollEnd?()
        }

        func scrollViewDidScroll(_ scrollView: UIScrollView) {
            let newOffset = scrollView.contentOffset.x
            if isUserScrolling { parent.onUserScroll?(newOffset) }
            DispatchQueue.main.async {
                self.parent.offset = newOffset
            }
        }
    }
}

// MARK: - Sub-Views

/// Track label shown in the left 50dp column
private struct TrackLabelView: View {
    @ObservedObject var track: EditingView.Track
    /// Reorder mode: show the grip. Dragging it moves the track (EditingView+TrackReorder.swift).
    var showGrip: Bool = false
    var isDragging: Bool = false
    var onDragChanged: (CGFloat) -> Void = { _ in }
    var onDragEnded: () -> Void = {}
    /// The track's sound switch was tapped ("Mute track", like Desktop and Android).
    var onToggleMute: () -> Void = {}
    
    var body: some View {
        VStack(spacing: 4) {
            if showGrip {
                Image(systemName: "line.3.horizontal")
                    .font(.system(size: 20, weight: .semibold))
                    .foregroundColor(isDragging ? Color.mdPrimary : .white)
            }
            Text("T\(track.timelineIndex + 1)")
                .font(.system(size: 11, weight: .bold))
                .foregroundColor(.white.opacity(0.7))
            if !showGrip {
                Button(action: onToggleMute) {
                    Image(systemName: track.muted ? "speaker.slash.fill" : "speaker.wave.2.fill")
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundColor(track.muted ? Color.red.opacity(0.85) : .white.opacity(0.7))
                        .frame(width: 30, height: 24)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(Text(L(track.muted ? "Unmute track" : "Mute track")))
            }
        }
        .frame(width: Constants.TRACK_LABEL_WIDTH, height: Constants.TRACK_HEIGHT)
        .background(Color(hex: isDragging ? "#33405A" : "#222222"))
        .overlay(
            Rectangle()
                .stroke(Color.white.opacity(0.1), lineWidth: 0.5)
        )
        .shadow(color: .black.opacity(isDragging ? 0.6 : 0), radius: 6, y: 2)
        .contentShape(Rectangle())
        // The whole label is the handle while grips are shown. High priority so the vertical scroll
        // view doesn't take the drag; it is disabled while a track is being moved anyway.
        .highPriorityGesture(
            DragGesture(minimumDistance: 2)
                .onChanged { onDragChanged($0.translation.height) }
                .onEnded { _ in onDragEnded() },
            including: showGrip ? .all : .none
        )
    }
}

/// One track row in the timeline scroll area
private struct TrackRowView: View {
    @ObservedObject var track: EditingView.Track
    var isSelected: Bool = false
    var selectedClipID: UUID?
    var selectedClipIDs: Set<UUID> = []
    var pps: CGFloat
    /// Full scrollable width of the timeline (tied to timeline.duration), NOT just
    /// however wide this track's clips happen to be. Without this, each row's
    /// background/scroll-content only extends as far as its own clips, so the
    /// ScrollView runs out of content to scroll through well before the ruler's
    /// actual end — this is what caused scrolling to get "blocked halfway".
    var rowWidth: CGFloat
    /// Needed by ClipBlockView for whole-clip move: snapping looks at sibling clips
    /// across the whole timeline, and cross-track drops need every track to reassign into.
    @ObservedObject var timeline: EditingView.Timeline
    var currentTime: Float
    var trackRowHeight: CGFloat = Constants.TRACK_HEIGHT
    /// The clip whose ghost is being dragged: its real block is hidden meanwhile (Android: INVISIBLE).
    var draggingClipIDs: Set<UUID> = []
    /// Project path + scroll window: lets each block build only the thumbnails/bars on screen.
    var media: ClipMediaContext = .empty
    /// Project frame rate: a trim handle drag ends on whole frames. 0 = no snapping.
    var frameRate: Int = 0
    
    var onClipTap: (EditingView.Clip) -> Void
    var onTap: () -> Void
    /// Fired after a move/resize commits — parent uses this to rebuild the preview.
    var onClipMoved: () -> Void = {}
    /// Fired once when a trim-handle drag ends with a change (clip, before, after); nil = just `onClipMoved`.
    var onClipTrimmed: ((EditingView.Clip, EditingView.ClipTrimState, EditingView.ClipTrimState) -> Void)? = nil
    /// Fired the instant a whole-clip move drag begins — parent pauses playback,
    /// matching the timeline-scroll drag's same behavior.
    var onClipDragBegin: () -> Void = {}
    /// A keyframe diamond was tapped: the argument is its time on the timeline (Android: setCurrentTime).
    var onKeyframeTap: (Float) -> Void = { _ in }
    /// A finished edit of a clip's opacity / volume curve: (clip, before, after, name).
    var onCurveEdit: ((EditingView.Clip, EditingView.ClipCurve.Snap, EditingView.ClipCurve.Snap, String) -> Void)? = nil
    /// Transition knots between touching clips (hidden while a clip is selected, like Android).
    var showKnots: Bool = false
    var onKnotTap: (EditingView.Clip) -> Void = { _ in }
    
    /// Is the clip on screen, or within a screen of it? Only those get a block: a long project used to build (and re-evaluate on
    /// every scroll and playback tick) a block for every clip of every track. The selected and dragged clips always keep theirs.
    private func isNearScreen(_ clip: EditingView.Clip) -> Bool {
        let viewport = media.viewportWidth > 0 ? media.viewportWidth : 1200   // before the first layout: assume a wide screen
        let margin = max(400, viewport)
        let left = media.centerOffset + CGFloat(clip.startTime) * pps
        let right = left + CGFloat(clip.duration) * pps
        return right >= media.scrollOffset - margin && left <= media.scrollOffset + viewport + margin
    }
    

    private var clipsOnScreen: [EditingView.Clip] {
        track.clips.filter { clip in
            clip.id == selectedClipID || selectedClipIDs.contains(clip.id) || draggingClipIDs.contains(clip.id) || isNearScreen(clip)
        }
    }
    
    var body: some View {
        ZStack(alignment: .topLeading) {
            Color(hex: isSelected ? "#333333" : "#1A1A1A")
            // Absolute positioning by startTime — NOT an HStack. An HStack packs
            // clips left-to-right in array order with a fixed gap, which silently
            // ignores clip.startTime; it only looked right when there happened to
            // be a single clip starting at 0. Real (loaded, or multi-clip) data
            // needs each block placed at its actual time, including gaps, exactly
            // like Android's clipView.setX(getTimeInX(data.startTime)).
            ForEach(clipsOnScreen) { clip in
                ClipBlockView(
                    clip: clip,
                    timeline: timeline,
                    isSelected: selectedClipID == clip.id,
                    isMultiSelected: selectedClipIDs.contains(clip.id),
                    isGhostSource: draggingClipIDs.contains(clip.id),
                    media: media,
                    frameRate: frameRate,
                    pps: pps,
                    currentTime: currentTime,
                    trackRowHeight: trackRowHeight,
                    onMoved: onClipMoved,
                    onTrimmed: onClipTrimmed,
                    onDragBegin: onClipDragBegin,
                    onKeyframeTap: onKeyframeTap,
                    onCurveEdit: onCurveEdit,
                    onTap: { onClipTap(clip) }
                )
                // Vertical inset centres the clip block in the row (TRACK_HEIGHT - 2 * inset tall). The block places itself along
                // the row (see ClipBlockView's body).
                .offset(y: Constants.TRACK_CLIP_INSET)
            }
            
            // Knots sit on the cut between two touching pictures (EditingView+Transitions.swift).
            if showKnots {
                ForEach(Array(TransitionPlan.adjacentPairs(in: track.clips).enumerated()), id: \.offset) { _, pair in
                    if TransitionPlan.isPicture(pair.a) && TransitionPlan.isPicture(pair.b) && isNearScreen(pair.a) {
                        TransitionKnotHost(clipA: pair.a, room: CGFloat(min(pair.a.duration, pair.b.duration)) * pps, onTap: { onKnotTap(pair.a) })
                            .position(x: CGFloat(pair.a.startTime + pair.a.duration) * pps,
                                      y: Constants.TRACK_HEIGHT / 2)
                    }
                }
            }
        }
        .frame(width: rowWidth, height: Constants.TRACK_HEIGHT, alignment: .leading)
        .overlay(
            Rectangle()
                .stroke(isSelected ? Color.mdPrimary : Color.white.opacity(0.08), lineWidth: isSelected ? 2 : 0.5)
        )
        .onTapGesture {
            onTap()
        }
    }
}

/// A single clip block on the timeline
private struct ClipBlockView: View {
    @ObservedObject var clip: EditingView.Clip
    /// "Applying Reverse... 52.6%" in the label while a feature is processed.
    @ObservedObject private var processing = ProcessingTracker.shared
    /// Needed for whole-clip move: snapping against sibling clips, and reassigning
    /// tracks on drop. Equivalent of Android's access to the shared `timeline` field
    /// from inside `handleClipInteraction`.
    @ObservedObject var timeline: EditingView.Timeline
    var isSelected: Bool
    var isMultiSelected: Bool = false
    /// True while this clip's ghost is being dragged: the block stays in layout but is invisible.
    var isGhostSource: Bool = false
    var media: ClipMediaContext = .empty
    /// Project frame rate: a trim handle drag ends on whole frames. 0 = no snapping.
    var frameRate: Int = 0
    var pps: CGFloat
    var currentTime: Float
    var trackRowHeight: CGFloat = Constants.TRACK_HEIGHT
    /// Fired once a move/resize commits, so the parent can rebuild the preview.
    var onMoved: () -> Void = {}
    /// Fired once when a trim-handle drag ends with a change (clip, before, after); nil = just `onMoved`.
    var onTrimmed: ((EditingView.Clip, EditingView.ClipTrimState, EditingView.ClipTrimState) -> Void)? = nil
    /// Fired the instant a whole-clip move drag begins (not on trim-handle drags),
    /// matching Android's `stopPlayback` call the moment a clip drag starts.
    var onDragBegin: () -> Void = {}
    var onKeyframeTap: (Float) -> Void = { _ in }
    /// One finished edit of the opacity / volume curve drawn on the clip: (clip, before, after, name). nil = nothing records it.
    var onCurveEdit: ((EditingView.Clip, EditingView.ClipCurve.Snap, EditingView.ClipCurve.Snap, String) -> Void)? = nil
    var onTap: () -> Void = {}
    
    /// The clip as it was when the current handle drag began, and where the finger landed (identifies the drag).
    @State private var trimBase: EditingView.ClipTrimState? = nil
    @State private var trimStart: CGPoint = .zero
    @State private var trimMap: EditingView.ClipTimeMap? = nil
    /// How far the timeline was scrolled when the drag began.
    @State private var trimOffset: CGFloat = 0
    /// Also reset when the system takes the touch away (a call, a sheet): there is no `onEnded` then.
    @GestureState private var isTrimming = false
    
    // Derived values for the clip block
    var blockWidth: CGFloat {
        max(20, CGFloat(clip.duration) * pps)
    }
    
    private var hasMediaVisual: Bool {
        !media.projectPath.isEmpty && (clip.type == .video || clip.type == .image || clip.type == .audio)
    }
    
    /// Android tints the placeholder block by type: text red (0xAAFF0000), effect yellow (0xAAFFFF00).
    /// Everything else keeps the app's primary colour behind its thumbnails / waveform.
    private var blockFill: Color {
        switch clip.type {
        case .text:   return Color(red: 1, green: 0, blue: 0).opacity(Constants.CLIP_TINT_ALPHA)
        case .effect: return Color(red: 1, green: 1, blue: 0).opacity(Constants.CLIP_TINT_ALPHA)
        default:      return Color.mdPrimary.opacity(0.8)
        }
    }
    
    private var isTinted: Bool { clip.type == .text || clip.type == .effect }
    
    /// Hue of this clip's group outline, nil when the clip is not in a group (a group needs two or more members).
    /// Cheap for the common case: a clip without an id returns before any other clip is looked at.
    private var groupHue: Double? {
        guard let gid = clip.groupId, !gid.isEmpty else { return nil }
        var members = 0
        for track in timeline.tracks {
            for other in track.clips where other.groupId == gid {
                members += 1
                if members >= 2 { return ClipGrouping.hue(for: gid) }
            }
        }
        return nil
    }
    
    private var borderColor: Color {
        if isMultiSelected { return .orange }
        if isSelected { return .white }
        return .clear
    }
    
    private func trimHandle(_ systemName: String, grab: CGFloat, alignment: Alignment) -> some View {
        ZStack {
            Rectangle()
                .fill(Color.white)
                .frame(width: 12)
            Image(systemName: systemName)
                .font(.system(size: 10))
                .foregroundColor(.black)
        }
        .frame(width: grab, alignment: alignment)
        .contentShape(Rectangle())
    }
    
    /// Drag a clip edge. The translation is measured in the GLOBAL space: the block (and the handle with it) moves while
    /// the edge is dragged, and in the handle's own space that feedback fought the finger. Each drag starts from a snapshot
    /// of the clip and applies `snapshot + finger movement` through `ClipTrimMath` (source limits, time 0, minimum length).
    private func trimGesture(leftEdge: Bool) -> some Gesture {
        DragGesture(minimumDistance: 1, coordinateSpace: .global)
            .updating($isTrimming) { _, trimming, _ in trimming = true }
            .onChanged { value in
                if trimBase == nil || trimStart != value.startLocation {
                    trimBase = clip.trimState
                    trimMap = clip.timeMap
                    trimStart = value.startLocation
                    trimOffset = TimelineTrimScroller.offset
                }
                guard let base = trimBase, let map = trimMap else { return }
                let offset0 = trimOffset, way = value.translation.width, playhead = currentTime
                // Called again while the timeline scrolls under a finger held at its edge: that way counts too.
                TimelineTrimScroller.shared.moved(fingerX: value.location.x) {
                    trim(leftEdge: leftEdge, by: way + TimelineTrimScroller.offset - offset0, base: base, map: map, playhead: playhead)
                }
            }
            .onEnded { _ in
                TimelineTrimScroller.shared.ended()
                let base = trimBase
                trimBase = nil
                trimMap = nil
                // The handle moves freely while dragging; on release both edges settle on whole frames.
                if base != nil, frameRate > 0 {
                    clip.apply(trim: EditingView.ClipTrimMath.snapToFrames(
                        clip.trimState, frameRate: frameRate, sourceLimited: clip.isSourceLimited, map: clip.timeMap))
                }
                if let base, let onTrimmed, clip.trimState != base {
                    onTrimmed(clip, base, clip.trimState)
                } else {
                    onMoved()
                }
            }
    }
    
    /// Trims the clip as it was (`base`) by a way in points. Returns where the edge is now, along the scroll view's content.
    private func trim(leftEdge: Bool, by points: CGFloat, base: EditingView.ClipTrimState, map: EditingView.ClipTimeMap, playhead: Float) -> CGFloat {
        // The edge catches the playhead and the clips around it (their edges are on frames, so the release keeps it there).
        let edge = leftEdge ? base.startTime : base.startTime + base.duration
        let delta = timeline.snappedEdge(of: clip, at: edge + Float(points / pps), currentTime: playhead, pixelsPerSecond: pps) - edge
        let limited = clip.isSourceLimited
        clip.apply(trim: leftEdge
                   ? EditingView.ClipTrimMath.leftEdge(base: base, delta: delta, sourceLimited: limited, map: map)
                   : EditingView.ClipTrimMath.rightEdge(base: base, delta: delta, sourceLimited: limited, map: map))
        let now = clip.startTime + (leftEdge ? 0 : clip.duration)
        if !leftEdge {
            TimelineEdgeRoom.shared.need(Double(now), project: Double(timeline.duration), screen: Double(media.viewportWidth / 2 / max(pps, 1)))
        }
        return media.centerOffset + CGFloat(now) * pps
    }
    
    var body: some View {
        ZStack {
            RoundedRectangle(cornerRadius: 4)
                .fill(blockFill)
            
            // Video/image: tile strip. Audio: waveform. Others: nothing (the plain fill above).
            ClipVisualContent(clip: clip, displayStartTime: clip.startTime, pps: pps,
                              blockWidth: blockWidth, height: Constants.TRACK_CLIP_HEIGHT, media: media)
                .clipShape(RoundedRectangle(cornerRadius: 4))
            
            // Over thumbnails/waveforms the label sits top-left on a soft shadow so it stays readable.
            Text(clip.timelineLabel)
                .font(.system(size: 10, weight: hasMediaVisual ? .semibold : .regular))
                .foregroundColor(.white)
                .shadow(color: .black.opacity(hasMediaVisual || isTinted ? 0.85 : 0), radius: 2)
                .lineLimit(1)
                .padding(.horizontal, hasMediaVisual ? 6 : 16)
                .padding(.top, hasMediaVisual ? 4 : 0)
                .frame(maxWidth: .infinity, maxHeight: .infinity,
                       alignment: hasMediaVisual ? .topLeading : .leading)
            
            // Clips Grouping: a dashed outline, one hue per group, on every clip that really is in a group.
            if let hue = groupHue {
                RoundedRectangle(cornerRadius: 4)
                    .strokeBorder(Color(hue: hue, saturation: 0.55, brightness: 1),
                                  style: StrokeStyle(lineWidth: 1.5, dash: [5, 3]))
                    .allowsHitTesting(false)
            }
            
            // The clip's opacity line (over the picture) and volume line (over the waveform); the points are editable while it is selected.
            if !isGhostSource && !EditingView.ClipCurve.channels(of: clip).isEmpty {
                ClipCurveOverlay(clip: clip, pps: pps, blockWidth: blockWidth, height: Constants.TRACK_CLIP_HEIGHT,
                                 editable: isSelected && !isMultiSelected, frameRate: frameRate,
                                 onSeek: onKeyframeTap,
                                 onEdit: { name, before, after in onCurveEdit?(clip, before, after, name) })
                    .frame(width: blockWidth, height: Constants.TRACK_CLIP_HEIGHT)
            }
            
            if isSelected || isMultiSelected {
                RoundedRectangle(cornerRadius: 4)
                    .stroke(borderColor, lineWidth: 2)
            }
            
            // Keyframe diamonds (Android: addKeyframeUi — visible only while this clip is selected).
            // Tap = move the playhead to that keyframe. Drawn under the trim handles so a keyframe
            // at the very start/end can't make the handle harder to grab: those are pulled 8 pt
            // inside the block (visual only; the tap still goes to the exact time).
            if isSelected && !isMultiSelected && !isGhostSource {
                ForEach(Array(clip.keyframes.keyframes.enumerated()), id: \.offset) { _, key in
                  // A point on a curve is shown there, not as a diamond; one past the clip's end (trimmed, or pasted from a longer clip) isn't shown.
                  if !EditingView.ClipCurve.drawnAsCurvePoint(clip, key), KeyframeCut.inside(key.time, clip) {
                    let exact = CGFloat(key.time) * pps
                    let x = min(max(exact, 8), max(8, blockWidth - 8))
                    let active = abs(key.time + clip.startTime - currentTime) <= Constants.KEYFRAME_KNOT_ACTIVE_SECONDS
                    Rectangle()
                        .fill(active ? Color.mdPrimary : Color.white)
                        .overlay(Rectangle().stroke(Color.black.opacity(0.55), lineWidth: 1))
                        .frame(width: Constants.KEYFRAME_KNOT_SIZE, height: Constants.KEYFRAME_KNOT_SIZE)
                        .rotationEffect(.degrees(45))
                        .frame(width: Constants.KEYFRAME_KNOT_HIT, height: Constants.KEYFRAME_KNOT_HIT)
                        .contentShape(Rectangle())
                        .onTapGesture { onKeyframeTap(clip.startTime + key.time) }
                        .position(x: x, y: Constants.TRACK_CLIP_HEIGHT / 2)
                  }
                }
            }
            
            // Mask keyframes: a teal diamond along the bottom edge, tap = jump to it.
            if isSelected && !isMultiSelected && !isGhostSource {
                ForEach(Array(Set(clip.masks.flatMap { $0.keys.map { $0.time } })).filter { KeyframeCut.inside($0, clip) }.sorted(), id: \.self) { keyTime in
                    let exact = CGFloat(keyTime) * pps
                    let x = min(max(exact, 8), max(8, blockWidth - 8))
                    let active = abs(keyTime + clip.startTime - currentTime) <= Constants.KEYFRAME_KNOT_ACTIVE_SECONDS
                    Rectangle()
                        .fill(active ? Color.white : Color.mdSecondary)
                        .overlay(Rectangle().stroke(Color.black.opacity(0.55), lineWidth: 1))
                        .frame(width: Constants.KEYFRAME_KNOT_SIZE, height: Constants.KEYFRAME_KNOT_SIZE)
                        .rotationEffect(.degrees(45))
                        .frame(width: Constants.KEYFRAME_KNOT_HIT, height: Constants.KEYFRAME_KNOT_HIT)
                        .contentShape(Rectangle())
                        .onTapGesture { onKeyframeTap(clip.startTime + keyTime) }
                        .position(x: x, y: Constants.TRACK_CLIP_HEIGHT - 10)
                }
            }
            
            // Trim handles — only for a true single selection, and hidden mid-move
            // (Android: `dragContext.clip.toggleHandlesVisibility(false)` on ACTION_MOVE
            // of the clip body, restored on ACTION_UP). The grab area is wider than the white bar
            // (up to 28 pt, half the block on a very short clip).
            if isSelected && !isMultiSelected && !isGhostSource {
                let grab = Swift.min(28, blockWidth / 2)
                HStack(spacing: 0) {
                    trimHandle("chevron.compact.left", grab: grab, alignment: .leading)
                        .gesture(trimGesture(leftEdge: true))
                    Spacer(minLength: 0)
                    trimHandle("chevron.compact.right", grab: grab, alignment: .trailing)
                        .gesture(trimGesture(leftEdge: false))
                }
            }
        }
        .frame(width: blockWidth, height: Constants.TRACK_CLIP_HEIGHT)
        .clipped()
        // No drag gesture here on purpose: a plain touch on a clip is a tap (select) or the start of a
        // timeline scrub. Moving a clip is a long-press + ghost, handled at the scroll-view level.
        .opacity(isGhostSource ? 0 : (clip.isCutPending ? 0.4 : 1))   // a pending Cut waits dimmed until it is pasted
        .onTapGesture { onTap() }
        // Placed here and not by the track row: this view redraws when the clip changes, the row doesn't. With the offset out there
        // a drag of the left handle changed only the width, so the RIGHT end moved until the finger lifted.
        .offset(x: CGFloat(clip.startTime) * pps)
        .onChange(of: isTrimming) { trimming in
            if !trimming { TimelineTrimScroller.shared.ended() }
        }
    }
}

/// Time ruler showing tick marks
private struct TimelineRulerView: View {
    let currentTime: Double
    let totalDuration: Double
    let pps: CGFloat
    /// The whole project fitted to the width (Home preview): ticks start at the left edge and thin out to a readable step.
    var fitted: Bool = false
    
    var body: some View {
        GeometryReader { geo in
            Canvas { context, size in
                if fitted {
                    let steps: [Double] = [1, 2, 5, 10, 15, 30, 60, 120, 300, 600, 1200, 3600]
                    let step = steps.first { CGFloat($0) * pps >= 44 } ?? 3600
                    var t = 0.0
                    while CGFloat(t) * pps <= size.width + 1 {
                        let x = CGFloat(t) * pps
                        context.stroke(
                            Path { p in
                                p.move(to: CGPoint(x: x, y: size.height))
                                p.addLine(to: CGPoint(x: x, y: size.height - 12))
                            },
                            with: .color(.white.opacity(0.6)), lineWidth: 1)
                        let label = String(format: "%02d:%02d", Int(t) / 60, Int(t) % 60)
                        context.draw(
                            Text(label).font(.system(size: 9)).foregroundColor(.white.opacity(0.6)),
                            at: CGPoint(x: x + 2, y: 2), anchor: .topLeading)
                        t += step
                    }
                    return
                }
                let totalWidth = max(size.width, CGFloat(totalDuration) * pps + size.width)
                
                // Draw tick marks every second
                var t: CGFloat = 0
                while t * pps < totalWidth {
                    let x = size.width / 2 + t * pps - CGFloat(currentTime) * pps
                    let isMajor = Int(t) % 5 == 0
                    let tickHeight: CGFloat = isMajor ? 12 : 6
                    
                    context.stroke(
                        Path { p in
                            p.move(to: CGPoint(x: x, y: size.height))
                            p.addLine(to: CGPoint(x: x, y: size.height - tickHeight))
                        },
                        with: .color(.white.opacity(isMajor ? 0.6 : 0.3)),
                        lineWidth: 1
                    )
                    
                    if isMajor {
                        let label = String(format: "%02d:%02d", Int(t) / 60, Int(t) % 60)
                        context.draw(
                            Text(label).font(.system(size: 9)).foregroundColor(.white.opacity(0.6)),
                            at: CGPoint(x: x + 2, y: 2),
                            anchor: .topLeading
                        )
                    }
                    t += 1
                }
            }
        }
        .background(Color(hex: "#1A1A1A"))
    }
}

// MARK: - Toolbar Views

/// Default toolbar — view_toolbar_default.xml
/// Android buttons: addTrackButton, splitMediaButton, projectFilesViewerButton, importTrackButton ("Import track": a track file).
private struct DefaultToolbarView: View {
    var onAddTrack: () -> Void = {}
    var onSplit: () -> Void = {}
    var onFiles: () -> Void = {}
    var onImport: () -> Void = {}
    var onImportTrack: () -> Void = {}
    var onPaste: () -> Void = {}
    var onPresets: () -> Void = {}
    var onVoiceover: () -> Void = {}
    var onCaptions: () -> Void = {}
    var onTranslate: () -> Void = {}
    var body: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 0) {
                // Files and Import first: they are what an empty project needs, and the row scrolls sideways (Files used to be 6th,
                // off the screen on a narrow phone).
                ToolbarButton(icon: "folder", label: "Files") { onFiles() }
                ToolbarButton(icon: "square.and.arrow.down", label: "Import") { onImport() }
                ToolbarButton(icon: "tray.and.arrow.down", label: "Import track") { onImportTrack() }
                ToolbarButton(icon: "rectangle.stack.badge.plus", label: "Add Track") { onAddTrack() }
                ToolbarButton(icon: "scissors", label: "Cut") { onSplit() }
                ToolbarButton(icon: "doc.on.clipboard", label: "Paste") { onPaste() }
                ToolbarButton(icon: "bookmark", label: "Presets") { onPresets() }
                ToolbarButton(icon: "mic", label: "Voiceover") { onVoiceover() }
                ToolbarButton(icon: "captions.bubble", label: "Captions") { onCaptions() }
                ToolbarButton(icon: "character.bubble", label: "Translate") { onTranslate() }
            }
            .padding(.horizontal, 4)
        }
    }
}

/// Clip toolbar — view_toolbar_clip.xml
/// Buttons: Delete, Split, Clone, Edit, Keyframe, SelectMultiple, Copy keys, Paste keys, Restate, Export (the clip as a JSON file).
private struct ClipToolbarView: View {
    var onDelete: () -> Void = {}
    var onSplit: () -> Void = {}
    /// The playhead sits on the seam of this clip and its other half: Split turns into Join.
    var canJoin = false
    var onJoin: () -> Void = {}
    var onClone: () -> Void = {}
    var onCopy: () -> Void = {}
    var onCut: () -> Void = {}
    var onPaste: () -> Void = {}
    var onEdit: () -> Void = {}
    var onMask: () -> Void = {}
    var onBlend: () -> Void = {}
    var onCrop: () -> Void = {}
    var onTracking: () -> Void = {}
    var onBackground: () -> Void = {}
    var onMotion: () -> Void = {}
    var onAdjust: () -> Void = {}
    var onSpeed: () -> Void = {}
    var onAudio: () -> Void = {}
    /// A video with sound is selected: "Detach" splits its sound into an audio clip.
    var canDetachAudio = false
    var onDetachAudio: () -> Void = {}
    var onReverse: () -> Void = {}
    var onFreeze: () -> Void = {}
    var onMirror: () -> Void = {}
    var onRotate: () -> Void = {}
    var onMultiToggle: () -> Void = {}
    var onKeyframe: () -> Void = {}
    /// The clip has keyframes to copy.
    var canCopyKeys = false
    var onCopyKeys: () -> Void = {}
    var onPasteKeys: () -> Void = {}
    var onRestate: () -> Void = {}
    var onCaptions: () -> Void = {}
    var onTranslate: () -> Void = {}
    var onSavePreset: () -> Void = {}
    var onExport: () -> Void = {}
    var body: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 0) {
                ToolbarButton(icon: "trash", label: "Delete") { onDelete() }
                ToolbarButton(icon: canJoin ? "arrow.triangle.merge" : "scissors", label: canJoin ? "Join" : "Split") {
                    if canJoin { onJoin() } else { onSplit() }
                }
                ToolbarButton(icon: "doc.on.doc", label: "Clone") { onClone() }
                ToolbarButton(icon: "square.on.square", label: "Copy") { onCopy() }
                ToolbarButton(icon: "scissors", label: "Cut") { onCut() }
                ToolbarButton(icon: "doc.on.clipboard", label: "Paste") { onPaste() }
                ToolbarButton(icon: "pencil.and.outline", label: "Edit") { onEdit() }
                ToolbarButton(icon: "theatermasks", label: "Mask") { onMask() }
                ToolbarButton(icon: "crop", label: "Crop") { onCrop() }
                ToolbarButton(icon: "square.stack.3d.up", label: "Blend") { onBlend() }
                ToolbarButton(icon: "person.and.background.dotted", label: "Background") { onBackground() }
                ToolbarButton(icon: "speaker.wave.2", label: "Audio") { onAudio() }
                if canDetachAudio { ToolbarButton(icon: "waveform", label: "Detach audio") { onDetachAudio() } }
                ToolbarButton(icon: "camera.filters", label: "Adjust") { onAdjust() }
                ToolbarButton(icon: "speedometer", label: "Speed") { onSpeed() }
                ToolbarButton(icon: "wind", label: "Motion") { onMotion() }
                ToolbarButton(icon: "scope", label: "Tracking") { onTracking() }
                ToolbarButton(icon: "backward.fill", label: "Reverse") { onReverse() }
                ToolbarButton(icon: "pause.circle", label: "Freeze") { onFreeze() }
                ToolbarButton(icon: "arrow.left.and.right.righttriangle.left.righttriangle.right", label: "Mirror") { onMirror() }
                ToolbarButton(icon: "rotate.right", label: "Rotate") { onRotate() }
                ToolbarButton(icon: "diamond", label: "Keyframe") { onKeyframe() }
                ToolbarButton(icon: "list.bullet", label: "Multi") { onMultiToggle() }
                ToolbarButton(icon: "diamond.fill", label: "Copy keys", enabled: canCopyKeys) { onCopyKeys() }
                ToolbarButton(icon: "diamond.inset.filled", label: "Paste keys") { onPasteKeys() }
                ToolbarButton(icon: "arrow.counterclockwise", label: "Restate") { onRestate() }
                ToolbarButton(icon: "captions.bubble", label: "Captions") { onCaptions() }
                ToolbarButton(icon: "character.bubble", label: "Translate") { onTranslate() }
                ToolbarButton(icon: "bookmark", label: "Save preset") { onSavePreset() }
                ToolbarButton(icon: "square.and.arrow.up", label: "Export") { onExport() }
            }
            .padding(.horizontal, 4)
        }
    }
}

/// Track toolbar — view_toolbar_track.xml
/// Android buttons: addMediaButton, deleteTrackButton, splitMediaButton, addTextButton,
/// addEffectButton, selectAllButton, autoSnapButton, importClipButton, exportTrackButton (a clip file in, the track as a file out).
private struct TrackToolbarView: View {
    var onAddMedia: () -> Void
    var onDeleteTrack: () -> Void = {}
    var onSplit: () -> Void = {}
    var onAddText: () -> Void = {}
    var onAddEffect: () -> Void = {}
    var onSelectAll: () -> Void = {}
    var onAutoSnap: () -> Void = {}
    var onCopy: () -> Void = {}
    var onPaste: () -> Void = {}
    var onDuplicate: () -> Void = {}
    var onImportClip: () -> Void = {}
    var onExportTrack: () -> Void = {}
    
    var body: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 0) {
                ToolbarButton(icon: "photo.badge.plus", label: "Add media") { onAddMedia() }
                ToolbarButton(icon: "trash", label: "Delete") { onDeleteTrack() }
                ToolbarButton(icon: "scissors", label: "Cut") { onSplit() }
                ToolbarButton(icon: "textformat", label: "Text") { onAddText() }
                ToolbarButton(icon: "wand.and.stars", label: "Effect") { onAddEffect() }
                ToolbarButton(icon: "checklist", label: "Select All") { onSelectAll() }
                ToolbarButton(icon: "arrow.left.and.line.vertical.and.arrow.right", label: "Auto-snap") { onAutoSnap() }
                ToolbarButton(icon: "square.on.square", label: "Copy") { onCopy() }
                ToolbarButton(icon: "doc.on.clipboard", label: "Paste") { onPaste() }
                ToolbarButton(icon: "plus.square.on.square", label: "Duplicate") { onDuplicate() }
                ToolbarButton(icon: "square.and.arrow.down.on.square", label: "Import clip") { onImportClip() }
                ToolbarButton(icon: "square.and.arrow.up.on.square", label: "Export track") { onExportTrack() }
            }
            .padding(.horizontal, 4)
        }
    }
}

/// Clips (multi-select) toolbar — view_toolbar_clips.xml
/// Android buttons: deleteMediaButton, cloneMediaButton, editMediaButton, selectMultipleButton,
/// restateButton. Edit/Paste keys/Restate for a multi-selection stay
/// no-ops here (batch keyframe UI is separate work); "Done" exits multi-select mode.
private struct ClipsToolbarView: View {
    var canGroup = false
    var canUngroup = false
    var onGroup: () -> Void = {}
    var onUngroup: () -> Void = {}
    /// Exactly two clips are selected.
    var canJoin = false
    var onJoin: () -> Void = {}
    var onDelete: () -> Void = {}
    var onClone: () -> Void = {}
    var onCopy: () -> Void = {}
    var onCut: () -> Void = {}
    var onPaste: () -> Void = {}
    var onMultiToggle: () -> Void = {}
    var onProperties: () -> Void = {}
    var onPanel: (EditingView.OverlayType) -> Void = { _ in }
    var onPasteKeys: () -> Void = {}
    var onRestate: () -> Void = {}
    var onCaptions: () -> Void = {}
    var onTranslate: () -> Void = {}
    var onSavePreset: () -> Void = {}
    var onExport: () -> Void = {}
    var body: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 0) {
                ToolbarButton(icon: "trash", label: "Delete") { onDelete() }
                ToolbarButton(icon: "doc.on.doc", label: "Clone") { onClone() }
                ToolbarButton(icon: "square.on.square", label: "Copy") { onCopy() }
                ToolbarButton(icon: "scissors", label: "Cut") { onCut() }
                ToolbarButton(icon: "doc.on.clipboard", label: "Paste") { onPaste() }
                ToolbarButton(icon: "link", label: "Group", enabled: canGroup) { onGroup() }
                ToolbarButton(icon: "link", label: "Ungroup", slashed: true, enabled: canUngroup) { onUngroup() }
                ToolbarButton(icon: "arrow.triangle.merge", label: "Join", enabled: canJoin) { onJoin() }
                ToolbarButton(icon: "slider.horizontal.3", label: "Properties") { onProperties() }
                ToolbarButton(icon: "sparkles", label: "Animation") { onPanel(.animation) }
                ToolbarButton(icon: "wand.and.stars", label: "Effect") { onPanel(.clipEffect) }
                ToolbarButton(icon: "textformat", label: "Text style") { onPanel(.textEdit) }
                ToolbarButton(icon: "theatermasks", label: "Mask") { onPanel(.mask) }
                ToolbarButton(icon: "person.and.background.dotted", label: "Background") { onPanel(.background) }
                ToolbarButton(icon: "square.stack.3d.up", label: "Blend") { onPanel(.blend) }
                ToolbarButton(icon: "speaker.wave.2", label: "Audio") { onPanel(.audio) }
                ToolbarButton(icon: "camera.filters", label: "Adjust") { onPanel(.adjust) }
                ToolbarButton(icon: "speedometer", label: "Speed") { onPanel(.speed) }
                ToolbarButton(icon: "wind", label: "Motion") { onPanel(.motion) }
                ToolbarButton(icon: "diamond.inset.filled", label: "Paste keys") { onPasteKeys() }
                ToolbarButton(icon: "arrow.counterclockwise", label: "Restate") { onRestate() }
                ToolbarButton(icon: "captions.bubble", label: "Captions") { onCaptions() }
                ToolbarButton(icon: "character.bubble", label: "Translate") { onTranslate() }
                ToolbarButton(icon: "bookmark", label: "Save preset") { onSavePreset() }
                ToolbarButton(icon: "square.and.arrow.up", label: "Export") { onExport() }
                ToolbarButton(icon: "checkmark.circle", label: "Done") { onMultiToggle() }
            }
            .padding(.horizontal, 4)
        }
    }
}

/// Reusable toolbar icon button — equivalent of NavigationIconLayout
private struct ToolbarButton: View {
    let icon: String
    let label: String
    var slashed = false      // a diagonal bar over the icon (Ungroup)
    var enabled = true
    let action: () -> Void
    
    var body: some View {
        Button(action: action) {
            VStack(spacing: 3) {
                Image(systemName: icon)
                    .font(.system(size: 20))
                    .foregroundColor(.white)
                    .overlay {
                        if slashed {
                            Capsule().fill(Color.white).frame(width: 26, height: 2)
                                .overlay(Capsule().stroke(Color(hex: "#1A1A1A"), lineWidth: 1))
                                .rotationEffect(.degrees(-45))
                        }
                    }
                Text(LocalizedStringKey(label))
                    .font(.system(size: 9))
                    .foregroundColor(.white.opacity(0.7))
            }
            .frame(width: 60, height: 56)
        }
        .disabled(!enabled)
        .opacity(enabled ? 1 : 0.35)
    }
}


#Preview {
    EditingView(project: ProjectData(
        projectPath: "/preview",
        projectTitle: "My Project",
        projectTimestamp: 1700000000000,
        projectSize: 0,
        projectDuration: 0
    ), isPreview: false)
}

struct ScrollOffsetPreferenceKey: PreferenceKey {
    static var defaultValue: CGFloat = 0
    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) {
        value = nextValue()
    }
}

/// PreferenceKey for tracking the horizontal scroll offset of the timeline track area.
/// Reported as a positive offset (pixels scrolled from leading edge).
/// Used to derive currentTime = scrollOffset / pixelsPerSecond — matching the Android formula.
private struct TimelineScrollOffsetKey: PreferenceKey {
    static var defaultValue: CGFloat = 0
    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) {
        value = nextValue()
    }
}
