import SwiftUI
import AVFoundation
import Combine
import UniformTypeIdentifiers

// MARK: - The texts and sounds of a template (Android / Desktop: TemplateContent + TemplateContentClips)
//
// What the person using a template can change besides the pictures. A text or sound its author locked is not listed. A text can
// always get other words; its font and colour only change when the author allowed it (`allowTemplateStyle`). Clips that play the
// same sound file (one song cut in pieces) are ONE sound: the pieces keep their places in the song. Whatever isn't touched is left
// exactly as the template has it.

struct TemplateText: Identifiable {
    let number: Int
    let start: Double, duration: Double
    let original: String
    let styleAllowed: Bool
    let originalColor: String
    /// The words now. Empty = the text is left out.
    var text: String
    /// nil = the template's own colour.
    var color: String?
    /// nil = the template's own font, "" = the system font.
    var font: String?
    
    var id: Int { number }
    var styleChanged: Bool { styleAllowed && (color != nil || font != nil) }
    var isChanged: Bool { text != original || styleChanged }
    var isRemoved: Bool { text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
    
    mutating func reset() { text = original; color = nil; font = nil }
}

struct TemplateSound: Identifiable {
    /// What a sound that is shorter than the template needs does for the rest of the time.
    enum Fix { case loop, silence }
    /// The shortest piece of sound worth playing, and the shortest part of a file that can be chosen (seconds).
    static let minPiece = 0.05, minWindow = 0.5
    
    let number: Int
    let original: String
    /// Seconds of the template's own file, and where the template starts in it.
    let originalLength: Double, originalStart: Double
    /// Per clip: seconds after `originalStart` it starts at, and seconds of sound it plays.
    let offsets: [Double], needs: [Double]
    
    /// The person's own file; nil = the template's.
    private(set) var path: String?
    private(set) var fileName = ""
    private(set) var length = 0.0
    /// The part of the file that may play.
    private(set) var windowStart = 0.0, windowEnd = 0.0
    /// The answer to "this sound is too short"; nil = not asked yet.
    var fix: Fix?
    
    var id: Int { number }
    
    init(number: Int, original: String, originalLength: Double, originalStart: Double, offsets: [Double], needs: [Double]) {
        self.number = number
        self.original = original
        self.originalLength = originalLength
        self.originalStart = originalStart
        self.offsets = offsets
        self.needs = needs
        reset()
    }
    
    mutating func reset() {
        path = nil
        fileName = ""
        length = originalLength
        windowStart = originalStart
        windowEnd = originalEnd
        fix = nil
    }
    
    mutating func replace(path: String, fileName: String, length: Double) {
        self.path = path
        self.fileName = fileName
        self.length = length
        windowStart = 0
        windowEnd = length
        fix = nil
    }
    
    /// Chooses the part that plays; an answer given for another part is asked again when this one is short as well.
    mutating func setWindow(_ from: Double, _ to: Double) {
        let end = min(max(to, Self.minWindow), max(length, Self.minWindow))
        let begin = max(0, min(from, end - Self.minWindow))
        guard abs(begin - windowStart) >= 1e-3 || abs(end - windowEnd) >= 1e-3 else { return }
        windowStart = begin
        windowEnd = end
        fix = nil
    }
    
    /// Seconds of the file the template plays, from its first piece to the end of its last.
    var needed: Double { zip(offsets, needs).map { $0 + $1 }.max() ?? 0 }
    private var originalEnd: Double { max(originalLength, originalStart + needed) }
    var window: Double { windowEnd - windowStart }
    var playsUntil: Double { windowStart + min(window, needed) }
    var isReplaced: Bool { path != nil }
    var canTrim: Bool { length > Self.minWindow }
    var isChanged: Bool { isReplaced || abs(windowStart - originalStart) > 1e-3 || abs(windowEnd - originalEnd) > 1e-3 }
    var isShort: Bool { isChanged && window < needed - Self.minPiece }
    var needsAnswer: Bool { isShort && fix == nil }
    
    /// What clip `index` of this sound plays, one after the other. Empty = nothing is left for it.
    func pieces(of index: Int) -> [(start: Double, length: Double)] {
        Self.pieces(windowStart, windowEnd, offset: offsets[index], need: needs[index], loop: fix == .loop)
    }
    
    /// The parts of a file that fill `need` seconds, starting `offset` seconds into the chosen part. Looping goes round the chosen
    /// part; without it the sound stops where the part ends.
    static func pieces(_ from: Double, _ to: Double, offset: Double, need: Double, loop: Bool) -> [(start: Double, length: Double)] {
        let window = to - from
        guard window >= minPiece, need > 0 else { return [] }
        var at = max(0, offset)
        if !loop { return window - at >= minPiece ? [(from + at, min(need, window - at))] : [] }
        var out: [(start: Double, length: Double)] = []
        at = at.truncatingRemainder(dividingBy: window)
        var left = need
        while left > 1e-3, out.count < 5000 {
            if window - at < minPiece { at = 0 }
            let length = min(left, window - at)
            if length < minPiece, !out.isEmpty { break }           // a sliver nobody hears
            out.append((from + at, length))
            left -= length
            at = 0
        }
        return out
    }
}

struct TemplateContent {
    var texts: [TemplateText] = []
    var sounds: [TemplateSound] = []
    
    static func time(_ seconds: Double) -> String {
        let s = max(0, seconds), minutes = Int(s / 60)
        return String(format: "%d:%04.1f", minutes, s - Double(minutes * 60))
    }
    
    // MARK: Reading a timeline
    
    /// The unlocked clips of a type in time order, the top row first on a tie.
    private static func open(_ timeline: EditingView.Timeline, _ type: EditingView.ClipType) -> [EditingView.Clip] {
        var found: [(clip: EditingView.Clip, row: Int)] = []
        for track in timeline.tracks {
            for clip in track.clips where clip.type == type && !clip.isLockedForTemplate { found.append((clip, track.timelineIndex)) }
        }
        found.sort { $0.clip.startTime != $1.clip.startTime ? $0.clip.startTime < $1.clip.startTime : $0.row < $1.row }
        return found.map(\.clip)
    }
    
    private static func textClips(_ timeline: EditingView.Timeline) -> [EditingView.Clip] {
        open(timeline, .text).filter { !($0.textContent ?? "").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
    }
    
    private static func soundClips(_ timeline: EditingView.Timeline) -> [[EditingView.Clip]] {
        var order: [String] = [], byFile: [String: [EditingView.Clip]] = [:]
        for c in open(timeline, .audio) where !c.clipName.isEmpty && c.duration > 0 {
            if byFile[c.clipName] == nil { order.append(c.clipName) }
            byFile[c.clipName, default: []].append(c)
        }
        return order.compactMap { byFile[$0] }
    }
    
    init() {}
    
    init(_ timeline: EditingView.Timeline?) {
        guard let timeline else { return }
        for (i, c) in Self.textClips(timeline).enumerated() {
            let words = c.textContent ?? ""
            texts.append(TemplateText(number: i + 1, start: Double(c.startTime), duration: Double(c.duration), original: words,
                                      styleAllowed: c.allowTemplateStyle, originalColor: (c.textStyle ?? .init()).colorHex, text: words))
        }
        for (i, clips) in Self.soundClips(timeline).enumerated() {
            let base = clips.map { Double($0.startClipTrim) }.min() ?? 0
            sounds.append(TemplateSound(number: i + 1, original: clips[0].clipName,
                                        originalLength: clips.map { Double($0.originalDuration) }.max() ?? 0, originalStart: base,
                                        offsets: clips.map { Double($0.startClipTrim) - base },
                                        needs: clips.map { $0.timeMap.sourceOffset(atLocal: Double($0.duration)) }))
        }
    }
    
    /// Is this content still about this timeline (the template may have been posted again in between)?
    func matches(_ timeline: EditingView.Timeline) -> Bool {
        let now = TemplateContent(timeline)
        return now.texts.map(\.original) == texts.map(\.original) && now.sounds.map(\.original) == sounds.map(\.original)
            && now.sounds.map(\.needs.count) == sounds.map(\.needs.count)
    }
    
    /// The template's files that are not needed any more: sounds the person replaced which nothing else plays.
    func replacedFiles(_ timeline: EditingView.Timeline) -> Set<String> {
        let gone = Set(sounds.filter(\.isReplaced).map(\.original))
        let replaced = Set(Self.soundClips(timeline).filter { gone.contains($0[0].clipName) }.joined().map { ObjectIdentifier($0) })
        let others = timeline.tracks.flatMap(\.clips).filter { !replaced.contains(ObjectIdentifier($0)) }.map(\.clipName)
        return gone.subtracting(others)
    }
    
    // MARK: Putting the changes in
    
    /// Copies the person's sounds into `clipsDirectory` and puts every change into the timeline. Returns the names of the files whose
    /// loudness has to be measured again (Normalize).
    @MainActor
    func apply(to timeline: EditingView.Timeline, clipsDirectory: URL, frameRate: Int) throws -> Set<String> {
        let textClips = Self.textClips(timeline), soundClips = Self.soundClips(timeline)
        for (clip, text) in zip(textClips, texts) where text.isChanged {
            if text.isRemoved {
                for track in timeline.tracks { track.clips.removeAll { $0 === clip } }
                continue
            }
            clip.textContent = text.text
            guard text.styleChanged else { continue }
            var style = clip.textStyle ?? .init()
            if let color = text.color { style.colorHex = color }
            if let font = text.font { style.fontName = font; style.fontFile = "" }
            clip.textStyle = style
        }
        var measure = Set<String>()
        for (clips, sound) in zip(soundClips, sounds) where sound.isChanged {
            var name: String?
            if let path = sound.path {
                let ext = (path as NSString).pathExtension
                let file = "template-sound-\(sound.number)." + (ext.isEmpty ? "m4a" : ext.lowercased())
                let destination = clipsDirectory.appendingPathComponent(file)
                try? FileManager.default.removeItem(at: destination)
                try FileManager.default.copyItem(at: URL(fileURLWithPath: path), to: destination)
                name = file
            }
            measure.insert(name ?? sound.original)
            for (i, clip) in clips.enumerated() {
                Self.put(sound, index: i, file: name, on: clip, in: timeline, frameRate: frameRate)
            }
        }
        return measure
    }
    
    @MainActor
    private static func put(_ sound: TemplateSound, index: Int, file: String?, on clip: EditingView.Clip,
                            in timeline: EditingView.Timeline, frameRate: Int) {
        guard let track = timeline.tracks.first(where: { $0.clips.contains { $0 === clip } }),
              let place = track.clips.firstIndex(where: { $0 === clip }) else { return }
        var pieces = sound.pieces(of: index)
        guard !pieces.isEmpty else { track.clips.remove(at: place); return }
        if clip.isReverse { pieces.reverse() }
        // When each piece starts and ends on the clip's own time, at the clip's speed (or along its speed curve).
        let map = clip.timeMap
        var at = [0.0], played = 0.0
        for p in pieces {
            played += p.length
            at.append(min(map.localTime(forSourceOffset: played), Double(clip.duration)))
        }
        if let file {
            clip.clipName = file
            clip.reversedCopy = nil                                  // these belong to the maker's file
            clip.reverseSource = nil
        }
        clip.originalDuration = Float(sound.length)
        let source = clip.copy()
        var before = clip
        for (i, p) in pieces.enumerated() {
            let piece = i == 0 ? clip : source.copy()
            if i > 0 {
                piece.startTime = source.startTime + Float(at[i])
                TemplateRenderer.continuePiece(piece, from: Float(at[i]), frameRate: frameRate)
                track.clips.insert(piece, at: place + i)
                TemplateRenderer.handOverEnd(before, to: piece)
                before = piece
            }
            piece.startClipTrim = Float(p.start)
            piece.endClipTrim = Float(max(0, sound.length - p.start - p.length))
            piece.duration = Float(at[i + 1] - at[i])
        }
    }
}

// MARK: - The rows under the clips

struct TemplateContentSection: View {
    @ObservedObject var model: TemplateExportModel
    let template: TemplateData
    
    private struct Ref: Identifiable { let id: Int }
    @State private var text: Ref?
    @State private var sound: Ref?
    
    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            if !model.content.texts.isEmpty {
                ExportSection(title: "Text") {
                    ForEach(Array(model.content.texts.enumerated()), id: \.element.id) { index, t in
                        row(t.number, t.isRemoved ? L("Removed") : t.text.replacingOccurrences(of: "\n", with: " "),
                            "\(TemplateContent.time(t.start)) – \(TemplateContent.time(t.start + t.duration))", t.isChanged) { text = Ref(id: index) }
                    }
                }
            }
            if !model.content.sounds.isEmpty {
                ExportSection(title: "Sound") {
                    ForEach(Array(model.content.sounds.enumerated()), id: \.element.id) { index, s in
                        row(s.number, s.isReplaced ? s.fileName : L("The template's sound"), part(s), s.isChanged) { sound = Ref(id: index) }
                    }
                }
            }
        }
        .disabled(model.isPreparing)
        .sheet(item: $text) { ref in
            TemplateTextSheet(text: $model.content.texts[ref.id]).presentationDetents([.medium, .large])
        }
        .sheet(item: $sound) { ref in
            let own = model.content.sounds[ref.id].original
            TemplateSoundSheet(sound: $model.content.sounds[ref.id],
                               templateFile: own.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed)
                                   .flatMap { template.resolvedContentLink.isEmpty ? nil : URL(string: template.resolvedContentLink + $0) })
                .presentationDetents([.medium, .large])
        }
    }
    
    private func part(_ s: TemplateSound) -> String {
        let span = "\(TemplateContent.time(s.windowStart)) – \(TemplateContent.time(s.playsUntil))"
        guard s.isShort, let fix = s.fix else { return span }
        return span + ", " + L(fix == .loop ? "repeats" : "then silence")
    }
    
    private func row(_ number: Int, _ what: String, _ detail: String, _ changed: Bool, open: @escaping () -> Void) -> some View {
        Button(action: open) {
            HStack(spacing: 12) {
                Text("\(number)").font(.system(size: 15, weight: .bold)).foregroundColor(.secondary)
                VStack(alignment: .leading, spacing: 2) {
                    Text(verbatim: what).font(.system(size: 15)).foregroundColor(.primary).lineLimit(2)
                    Text(verbatim: detail).font(.system(size: 12)).foregroundColor(changed ? Color.mdPrimary : .secondary)
                }
                Spacer()
                Image(systemName: "pencil").foregroundColor(Color.mdPrimary)
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 10)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }
}

// MARK: - One text

struct TemplateTextSheet: View {
    @Binding var text: TemplateText
    @Environment(\.dismiss) private var dismiss
    @State private var draft: TemplateText
    @State private var choosingFont = false
    
    init(text: Binding<TemplateText>) {
        _text = text
        _draft = State(initialValue: text.wrappedValue)
    }
    
    private var fontTitle: String {
        guard let font = draft.font else { return L("The template's font") }
        return TextFonts.curated.first { $0.name == font }?.title ?? font
    }
    
    var body: some View {
        NavigationStack {
            Form {
                Section {
                    TextField(text.original, text: $draft.text, axis: .vertical).lineLimit(2...6)
                } footer: {
                    Text("Leave it empty to remove this text.")
                }
                if draft.styleAllowed {
                    Section {
                        ColorPicker("Color", selection: Binding(
                            get: { Color(uiColor: HexColor.ui(draft.color ?? draft.originalColor)) },
                            set: { draft.color = HexColor.string(UIColor($0)) }))
                        Menu {
                            Button("The template's font") { draft.font = nil }
                            ForEach(TextFonts.curated) { entry in Button(entry.title) { draft.font = entry.name } }
                            Button("More…") { choosingFont = true }
                        } label: {
                            HStack {
                                Text("Font").foregroundColor(.primary)
                                Spacer()
                                Text(verbatim: fontTitle).foregroundColor(.secondary)
                            }
                        }
                    }
                }
                Section { Button("Use the original") { text.reset(); dismiss() } }
            }
            .navigationTitle(Lf("Text %d", text.number))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) { Button("Done") { text = draft; dismiss() } }
            }
            .sheet(isPresented: $choosingFont) {
                EditingView.AllFontsSheet(selected: draft.font ?? "") { draft.font = $0 }
            }
        }
    }
}

// MARK: - One sound

struct TemplateSoundSheet: View {
    @Binding var sound: TemplateSound
    let templateFile: URL?
    @Environment(\.dismiss) private var dismiss
    @State private var draft: TemplateSound
    @State private var lower: Double
    @State private var upper: Double
    @State private var choosing = false
    @State private var asking = false
    @State private var problem: String?
    @StateObject private var player = TemplateSoundPlayer()
    
    init(sound: Binding<TemplateSound>, templateFile: URL?) {
        _sound = sound
        self.templateFile = templateFile
        let s = sound.wrappedValue
        _draft = State(initialValue: s)
        _lower = State(initialValue: s.windowStart)
        _upper = State(initialValue: s.windowEnd)
    }
    
    private var source: URL? { draft.path.map { URL(fileURLWithPath: $0) } ?? templateFile }
    private var plays: Double { min(upper - lower, draft.needed) }
    
    var body: some View {
        NavigationStack {
            Form {
                Section {
                    Text(verbatim: draft.isReplaced ? draft.fileName : L("The template's sound"))
                    if draft.canTrim {
                        TrimRangeSlider(lower: $lower, upper: $upper, bounds: 0...max(draft.length, upper), minimumGap: TemplateSound.minWindow)
                            .frame(height: 34)
                    }
                    Text(Lf("Plays %@ – %@ of %@", TemplateContent.time(lower), TemplateContent.time(lower + plays), TemplateContent.time(draft.length)))
                        .font(.footnote).foregroundColor(.secondary)
                    if let source {
                        Button { player.isPlaying ? player.stop() : player.play(source, from: lower, to: lower + plays) } label: {
                            Label(player.isPlaying ? "Stop" : "Listen", systemImage: player.isPlaying ? "stop.fill" : "play.fill")
                        }
                    }
                    if let problem = problem ?? player.problem { Text(L(problem)).font(.footnote).foregroundColor(.red) }
                } footer: {
                    Text(Lf("The template plays %@ of this sound.", TemplateContent.time(draft.needed)))
                }
                Section {
                    Button("Choose another sound…") { player.stop(); choosing = true }
                    Button("Use the original") { sound.reset(); dismiss() }
                }
            }
            .navigationTitle(Lf("Sound %d", draft.number))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) { Button("Done", action: finish) }
            }
            .fileImporter(isPresented: $choosing, allowedContentTypes: [.audio]) { result in
                if case .success(let url) = result { Task { await take(url) } }
            }
            .alert(Lf("Sound %d is shorter than the template needs", draft.number), isPresented: $asking) {
                Button("Repeat it") { answer(.loop) }
                Button("Silence after it") { answer(.silence) }
                Button("Don't use it", role: .cancel) { sound.reset(); dismiss() }
            } message: {
                Text(Lf("Your sound is %@ and the template plays %@. What should happen for the rest?",
                        TemplateContent.time(draft.window), TemplateContent.time(draft.needed)))
            }
            .onChange(of: lower) { player.stop() }
            .onChange(of: upper) { player.stop() }
        }
        .onDisappear { player.stop() }
    }
    
    private func finish() {
        player.stop()
        draft.setWindow(lower, upper)
        if draft.needsAnswer { asking = true } else { sound = draft; dismiss() }
    }
    
    private func answer(_ fix: TemplateSound.Fix) {
        draft.fix = fix
        sound = draft
        dismiss()
    }
    
    /// Copies the picked file out of the picker's reach (this screen's folder, cleared when it closes) and starts with all of it.
    private func take(_ url: URL) async {
        problem = nil
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        let folder = TemplateExportModel.soundDirectory
        let copy = folder.appendingPathComponent("sound-\(UUID().uuidString.prefix(8)).\(url.pathExtension.isEmpty ? "m4a" : url.pathExtension.lowercased())")
        do {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            try FileManager.default.copyItem(at: url, to: copy)
            let asset = AVURLAsset(url: copy)
            let length = try await asset.load(.duration).seconds
            guard length.isFinite, length >= TemplateSound.minPiece, try await !asset.loadTracks(withMediaType: .audio).isEmpty else {
                throw CocoaError(.fileReadCorruptFile)
            }
            draft.replace(path: copy.path, fileName: url.lastPathComponent, length: length)
            lower = draft.windowStart
            upper = draft.windowEnd
        } catch {
            try? FileManager.default.removeItem(at: copy)
            problem = "That file isn't a sound this device can read."
        }
    }
}

/// Plays one part of a file or link.
@MainActor
final class TemplateSoundPlayer: ObservableObject {
    @Published private(set) var isPlaying = false
    @Published private(set) var problem: String?
    private var player: AVPlayer?
    private var watch: AnyObject?
    private var task: Task<Void, Never>?
    
    func play(_ url: URL, from: Double, to: Double) {
        stop()
        problem = nil
        isPlaying = true
        try? AVAudioSession.sharedInstance().setCategory(.playback)
        let item = AVPlayerItem(url: url), p = AVPlayer(playerItem: item)
        player = p
        item.forwardPlaybackEndTime = CMTime(seconds: max(from + 0.1, to), preferredTimescale: 600)
        watch = NotificationCenter.default.addObserver(forName: .AVPlayerItemDidPlayToEndTime, object: item, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.stop() }
        }
        task = Task { [weak self] in
            await p.seek(to: CMTime(seconds: from, preferredTimescale: 600), toleranceBefore: .zero, toleranceAfter: .zero)
            guard !Task.isCancelled else { return }
            p.play()
            while !Task.isCancelled {                                  // a file that can't be read says so a little later
                if item.status == .failed { self?.stop(); self?.problem = "This sound can't be played here."; return }
                try? await Task.sleep(nanoseconds: 200_000_000)
            }
        }
    }
    
    func stop() {
        task?.cancel()
        task = nil
        player?.pause()
        player = nil
        if let watch { NotificationCenter.default.removeObserver(watch) }
        watch = nil
        isPlaying = false
    }
}
