import SwiftUI
import AVFoundation
import Combine

// MARK: - Voiceover (Desktop / Android parity: DoubleClips-Voiceover-Spec + their VoiceoverController / Panel)
//
// A microphone button in the default toolbar opens a panel docked to the bottom of the editor. Record opens the
// microphone, remembers the playhead and the target track, applies Mute project (the player's volume goes to 0, the
// clock keeps running) and plays the timeline forward at normal speed; the take's own clock moves the playhead, also past
// the end of the timeline. A temporary clip grows on the track with the live waveform. Stop (the record button, the play
// button, or closing the panel) ends the take; it is cleaned up (Echo reduction / Enhance voice, VoiceDSP.swift), written
// as Clips/VoiceoverN.wav (+ the 22.05 kHz preview copy Desktop and Android read) and added as ONE undo step.

extension EditingView {

    /// Renders the speakers' mix of [t0, t0 + seconds) as mono Float samples at `rate` (background thread). The
    /// composition is the one the preview plays (muted tracks / clips are left out of it already).
    enum VoiceoverReference {
        static func render(composition: AVComposition, audioMix: AVAudioMix?, t0: Double, seconds: Double, rate: Int) -> [Float] {
            let want = Int(seconds * Double(rate))
            var out = [Float]()
            out.reserveCapacity(want)
            let tracks = composition.tracks(withMediaType: .audio)
            guard !tracks.isEmpty, let reader = try? AVAssetReader(asset: composition) else {
                return [Float](repeating: 0, count: want)
            }
            let end = composition.duration.seconds
            if t0 < end {
                reader.timeRange = CMTimeRange(start: CMTime(seconds: t0, preferredTimescale: 600),
                                               end: CMTime(seconds: min(end, t0 + seconds), preferredTimescale: 600))
                let pcm: [String: Any] = [
                    AVFormatIDKey: kAudioFormatLinearPCM,
                    AVSampleRateKey: rate,
                    AVNumberOfChannelsKey: 1,
                    AVLinearPCMBitDepthKey: 32,
                    AVLinearPCMIsFloatKey: true,
                    AVLinearPCMIsBigEndianKey: false,
                    AVLinearPCMIsNonInterleaved: false
                ]
                let output = AVAssetReaderAudioMixOutput(audioTracks: tracks, audioSettings: pcm)
                output.audioMix = audioMix
                output.audioTimePitchAlgorithm = .timeDomain        // what the preview player uses
                if reader.canAdd(output) {
                    reader.add(output)
                    if reader.startReading() {
                        while out.count < want, let buffer = output.copyNextSampleBuffer() {
                            guard let block = CMSampleBufferGetDataBuffer(buffer) else { continue }
                            let bytes = CMBlockBufferGetDataLength(block)
                            var chunk = [Float](repeating: 0, count: bytes / 4)
                            chunk.withUnsafeMutableBytes { raw in
                                _ = CMBlockBufferCopyDataBytes(block, atOffset: 0, dataLength: bytes, destination: raw.baseAddress!)
                            }
                            out.append(contentsOf: chunk.prefix(want - out.count))
                        }
                        reader.cancelReading()
                    }
                }
            }
            if out.count < want { out += [Float](repeating: 0, count: want - out.count) }   // silence past the end
            return out
        }
    }
}

// MARK: - Session (the controller)

final class VoiceoverSession: ObservableObject {

    enum State { case idle, recording, processing }

    /// What the editor offers the session (closures set by EditingView when the panel opens).
    struct Host {
        var playhead: () -> Float
        /// An existing audio-only track that is free from `start` on, else `tracks.count` (a new one at the end).
        var chooseTrack: (Float) -> Int
        var beginPlayback: () -> Void
        var endPlayback: () -> Void
        var setProjectMuted: (Bool) -> Void
        /// The take's clock, as timeline seconds: moves the playhead while recording.
        var setClock: (Double) -> Void
        /// The preview's composition and mix (main thread), for the echo reference.
        var speakerMix: () -> (AVComposition, AVAudioMix?)?
        var projectPath: () -> String
        /// Adds the audio clip as ONE undo step and selects it.
        var addClip: (_ fileName: String, _ start: Float, _ duration: Float, _ track: Int, _ cleanup: String?) -> Void
    }

    @Published private(set) var state: State = .idle
    @Published private(set) var statusText = L("Recording not started")
    @Published private(set) var timerSeconds: Double = 0
    @Published private(set) var meterLevel: Double = 0
    @Published private(set) var meterPeak: Double = 0
    @Published var errorMessage: String?
    @Published private(set) var devices: [VoiceRecorder.Device] = []

    // live clip on the timeline
    @Published private(set) var liveTrack: Int?
    @Published private(set) var liveStart: Float = 0
    @Published private(set) var liveSeconds: Double = 0
    @Published private(set) var livePeaks: [Float] = []

    // settings (remembered, same defaults as Desktop / Android)
    @Published var deviceID: String { didSet { UserDefaults.standard.set(deviceID, forKey: "voiceover.device") } }
    @Published var volume: Double { didSet { UserDefaults.standard.set(volume, forKey: "voiceover.volume"); recorder?.gain = volume / 100 } }
    @Published var echoReduction: Bool { didSet { UserDefaults.standard.set(echoReduction, forKey: "voiceover.echo") } }
    @Published var muteProject: Bool { didSet { UserDefaults.standard.set(muteProject, forKey: "voiceover.mute") } }
    @Published var enhanceVoice: Bool { didSet { UserDefaults.standard.set(enhanceVoice, forKey: "voiceover.enhance") } }

    var host: Host?
    var isRecording: Bool { state == .recording }

    private var recorder: VoiceRecorder?
    private var timer: Timer?
    private var tickCount = 0
    private let levelLock = NSLock()
    private var lastRms = 0.0, lastPeak = 0.0
    private var startTime: Float = 0
    private var track = 0
    private var echo = false, enhance = false, muted = true

    init() {
        let d = UserDefaults.standard
        deviceID = d.string(forKey: "voiceover.device") ?? ""
        volume = d.object(forKey: "voiceover.volume") as? Double ?? 100
        echoReduction = d.object(forKey: "voiceover.echo") as? Bool ?? false
        muteProject = d.object(forKey: "voiceover.mute") as? Bool ?? true
        enhanceVoice = d.object(forKey: "voiceover.enhance") as? Bool ?? false
    }

    var microphoneStatus: String {
        L(VoiceRecorder.microphoneAvailable ? "Microphone connected" : "No microphone found")
    }

    func reloadDevices() {
        devices = VoiceRecorder.listInputs(defaultLabel: L("System default"))
        if !devices.contains(where: { $0.id == deviceID }) { deviceID = "" }
    }

    func toggleRecording() {
        switch state {
        case .idle:
            VoiceRecorder.requestPermission { [weak self] ok in
                guard let self else { return }
                if ok { self.startRecording() } else { self.errorMessage = L("The microphone permission is needed to record a voiceover.") }
            }
        case .recording:
            stopRecording()
        case .processing:
            break
        }
    }

    /// The play button while recording, or the panel closing: ends the take and keeps it.
    func stopFromEditor() {
        if isRecording { stopRecording() }
    }

    /// The editor is going away: drop a running take without making a clip.
    func shutdown() {
        guard isRecording, let host else { return }
        timer?.invalidate(); timer = nil
        recorder?.abort()
        recorder = nil
        host.setProjectMuted(false)
        host.endPlayback()
        liveTrack = nil
        state = .idle
    }

    private func startRecording() {
        guard let host else { return }
        statusText = L("Waiting to record")
        let r = VoiceRecorder()
        r.gain = volume / 100
        r.onLevel = { [weak self] rms, peak in
            guard let self else { return }
            self.levelLock.lock(); self.lastRms = rms; self.lastPeak = peak; self.levelLock.unlock()
        }
        let device = devices.first(where: { $0.id == deviceID && !$0.id.isEmpty })
        do {
            try r.start(device: device, systemEchoReduction: echoReduction)
        } catch {
            _ = r.stop()
            state = .idle
            statusText = L("Recording not started")
            errorMessage = L("The microphone could not be opened.") + "\n\n" + error.localizedDescription
            return
        }
        reloadDevices()                    // the session lists its inputs once it can record
        recorder = r
        startTime = host.playhead()
        track = host.chooseTrack(startTime)
        echo = echoReduction
        enhance = enhanceVoice
        muted = muteProject
        host.setProjectMuted(muted)
        liveStart = startTime
        liveSeconds = 0
        livePeaks = []
        liveTrack = track
        host.beginPlayback()
        timerSeconds = 0
        tickCount = 0
        state = .recording
        statusText = L("Recording")
        let t = Timer(timeInterval: 1.0 / 30.0, repeats: true) { [weak self] _ in self?.tick() }
        RunLoop.main.add(t, forMode: .common)       // keeps ticking while the timeline is scrolled
        timer = t
    }

    private func tick() {
        guard let r = recorder, let host else { return }
        let seconds = r.seconds
        timerSeconds = seconds
        host.setClock(Double(startTime) + seconds)
        levelLock.lock(); let rms = lastRms, peak = lastPeak; levelLock.unlock()
        let level = min(1, sqrt(rms) * 1.6)
        meterLevel = level > meterLevel ? level : 0.85 * meterLevel + 0.15 * level
        meterPeak = peak
        statusText = seconds > 1.5 && r.isSilentSoFar
            ? L("No sound is coming in - check the microphone and its permission") : L("Recording")
        tickCount += 1
        if tickCount % 2 == 0 {
            liveSeconds = seconds
            livePeaks = r.copyPeaks()
        }
    }

    private func stopRecording() {
        guard let r = recorder, let host else { return }
        timer?.invalidate(); timer = nil
        recorder = nil
        let take = r.stop()
        let rate = r.sampleRate
        let systemHandled = r.systemEchoCancelled
        host.endPlayback()
        host.setProjectMuted(false)
        meterLevel = 0; meterPeak = 0

        if take.count < rate / 10 {                            // under 0.1 s: a mis-click
            liveTrack = nil
            state = .idle
            statusText = L("Recording not started")
            timerSeconds = 0
            return
        }
        state = .processing
        statusText = L("Processing...")

        let start = startTime, onTrack = track
        let doEcho = echo, doEnhance = enhance, wasMuted = muted
        let search = (doEcho || doEnhance) && !wasMuted && !systemHandled
        // The speakers' mix is built here (main thread), read on the worker.
        let mix = search ? host.speakerMix() : nil
        let projectPath = host.projectPath()
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            self?.process(take: take, rate: rate, start: start, onTrack: onTrack, doEcho: doEcho, doEnhance: doEnhance,
                          mix: search ? mix : nil, search: search, projectPath: projectPath)
        }
    }

    /// Echo reduction: the project's sound the microphone heard + steady noise out, lightly. Enhance voice: the same at a
    /// higher level (it also takes the project's sound out), plus clicks, gate, presence and level. Same as Desktop / Android.
    private func process(take: [Float], rate: Int, start: Float, onTrack: Int, doEcho: Bool, doEnhance: Bool,
                         mix: (AVComposition, AVAudioMix?)?, search: Bool, projectPath: String) {
        var x = take
        var withoutProject: [Float]?      // the take with the project's sound taken out (only when the canceller ran)
        var note: String?
        if doEcho || doEnhance {
            let label = L(doEnhance ? "Enhancing voice..." : "Reducing echo...")
            status(label)
            var echoEstimate: [Float]?
            if search, let mix {
                let ref = EditingView.VoiceoverReference.render(composition: mix.0, audioMix: mix.1, t0: Double(start),
                                                                seconds: Double(take.count) / Double(rate), rate: rate)
                let res = EchoCanceller.cancel(mic: x, reference: ref, rate: rate) { [weak self] p in
                    self?.status("\(label) \(Int((p * 50).rounded()))%")
                }
                x = res.output
                if res.applied { withoutProject = res.output }
                echoEstimate = res.echoEstimate
                if !res.applied && doEcho && !doEnhance { note = L("no project sound was heard") }
            }
            let from = search ? 50.0 : 0.0
            let options = doEnhance ? VoiceEnhancer.Options.enhance() : VoiceEnhancer.Options.echoCleanup()
            x = VoiceEnhancer.process(x, rate: rate, options: options, echoEstimate: echoEstimate) { [weak self] p in
                self?.status("\(label) \(Int((from + p * (100 - from)).rounded()))%")
            }
        }
        do {
            let projectDir = URL(fileURLWithPath: projectPath)
            let clipsDir = projectDir.appendingPathComponent(Constants.DEFAULT_CLIP_DIRECTORY)
            let base = Self.nextName(clipsDir)
            let fileName = base + ".wav"
            // Non-destructive (VoiceCleanup.swift): the clip's file is the untouched take; the cleaned version is its voice
            // clean-up copy, so the Audio panel can switch it off or change it later. The take without the project's sound is
            // kept too: it can only be made now, while the project's mix as it played is known.
            try WavFiles.writeMono16(clipsDir.appendingPathComponent(fileName), samples: take, rate: rate)
            // The preview copy Desktop and Android read for every audio clip: PreviewClips/<name>.wav, 22.05 kHz mono.
            try? WavFiles.writeMono16(projectDir.appendingPathComponent(Constants.DEFAULT_PREVIEW_CLIP_DIRECTORY).appendingPathComponent(fileName),
                                      samples: WavFiles.resample(take, from: rate, to: 22050), rate: 22050)
            let mode: String? = doEnhance ? VoiceCleanupMedia.enhance : (doEcho ? VoiceCleanupMedia.echo : nil)
            if let mode {
                if let withoutProject {
                    try? WavFiles.writeMono16(VoiceCleanupMedia.sourceTakeURL(projectPath: projectPath, clipName: fileName),
                                              samples: withoutProject, rate: rate)
                }
                try? WavFiles.writeMono16(VoiceCleanupMedia.url(projectPath: projectPath, clipName: fileName, mode: mode), samples: x, rate: rate)
            }
            let duration = Float(take.count) / Float(rate)
            DispatchQueue.main.async { [weak self] in
                self?.finish(fileName: fileName, start: start, duration: duration, track: onTrack, note: note, cleanup: mode)
            }
        } catch {
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                self.liveTrack = nil
                self.state = .idle
                self.statusText = L("Recording not started")
                self.errorMessage = L("The recording could not be saved.") + "\n\n" + error.localizedDescription
            }
        }
    }

    private var lastStatusPost = Date.distantPast
    private func status(_ text: String) {
        // Progress comes very often from the worker: a few updates a second are plenty.
        let now = Date()
        if now.timeIntervalSince(lastStatusPost) < 0.1 { return }
        lastStatusPost = now
        DispatchQueue.main.async { [weak self] in
            if self?.state == .processing { self?.statusText = text }
        }
    }

    private func finish(fileName: String, start: Float, duration: Float, track: Int, note: String?, cleanup: String?) {
        liveTrack = nil
        host?.addClip(fileName, start, duration, track, cleanup)
        state = .idle
        statusText = note.map { L("Done") + " (\($0))" } ?? L("Recording not started")
        timerSeconds = 0
    }

    /// "Voiceover1", "Voiceover2", ... the first one not used in the project's clip folder.
    static func nextName(_ clipsDir: URL) -> String {
        var n = 1
        while FileManager.default.fileExists(atPath: clipsDir.appendingPathComponent("Voiceover\(n).wav").path) { n += 1 }
        return "Voiceover\(n)"
    }

    static func formatTimer(_ seconds: Double) -> String {
        let total = Int(seconds * 100)
        return String(format: "%02d:%02d:%02d", total / 6000, (total / 100) % 60, total % 100)
    }
}

// MARK: - Panel

struct VoiceoverPanelView: View {
    @ObservedObject var session: VoiceoverSession
    let onClose: () -> Void
    @State private var showSettings = false

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Text(L("Voiceover")).font(.system(size: 14, weight: .bold)).foregroundColor(.white)
                Spacer()
                Button(action: onClose) {
                    Image(systemName: "xmark").font(.system(size: 15, weight: .bold)).foregroundColor(.white.opacity(0.8))
                        .frame(width: 32, height: 32)
                }
            }
            .padding(.horizontal, 14)
            .padding(.top, 8)

            HStack(spacing: 16) {
                Button(action: { session.toggleRecording() }) {
                    ZStack {
                        Circle().stroke(Color.white.opacity(0.85), lineWidth: 3).frame(width: 58, height: 58)
                        if session.state == .recording {
                            RoundedRectangle(cornerRadius: 4).fill(Color.red).frame(width: 22, height: 22)
                        } else {
                            Circle().fill(Color.red).frame(width: 44, height: 44)
                        }
                    }
                }
                .disabled(session.state == .processing)
                .opacity(session.state == .processing ? 0.4 : 1)
                .accessibilityLabel(Text(L(session.isRecording ? "Click to end recording" : "Click to start recording")))

                VStack(alignment: .leading, spacing: 4) {
                    Text(VoiceoverSession.formatTimer(session.timerSeconds))
                        .font(.system(size: 22, weight: .semibold, design: .monospaced)).foregroundColor(.white)
                    Text(session.statusText).font(.system(size: 12)).foregroundColor(.white.opacity(0.7)).lineLimit(2)
                    VoiceoverMeter(level: session.meterLevel)
                        .frame(height: 10)
                }
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 8)

            Button(action: { withAnimation { showSettings.toggle() } }) {
                HStack {
                    Image(systemName: "slider.horizontal.3")
                    Text(L("Settings"))
                    Spacer()
                    Image(systemName: showSettings ? "chevron.down" : "chevron.up")
                }
                .font(.system(size: 13, weight: .semibold))
                .foregroundColor(.white.opacity(0.8))
                .padding(.horizontal, 14).padding(.vertical, 8)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)

            if showSettings {
                ScrollView {
                    settings.padding(.horizontal, 14).padding(.bottom, 10)
                }
                .frame(maxHeight: 300)
            }
        }
        .background(Color(hex: "#1E1E1E"))
        .clipShape(RoundedRectangle(cornerRadius: 14))
        .shadow(color: .black.opacity(0.5), radius: 10, y: -2)
        .onAppear { session.reloadDevices() }
        .alert(L("Voiceover"), isPresented: Binding(get: { session.errorMessage != nil },
                                                    set: { if !$0 { session.errorMessage = nil } })) {
            Button("OK", role: .cancel) { }
        } message: {
            Text(session.errorMessage ?? "")
        }
    }

    private var settings: some View {
        let idle = session.state == .idle
        return VStack(alignment: .leading, spacing: 12) {
            VStack(alignment: .leading, spacing: 4) {
                Text(L("Input device")).font(.system(size: 13, weight: .semibold)).foregroundColor(.white)
                Picker("", selection: $session.deviceID) {
                    ForEach(session.devices) { d in Text(d.name).tag(d.id) }
                }
                .pickerStyle(.menu)
                .disabled(!idle)
                Text(session.microphoneStatus).font(.system(size: 11)).foregroundColor(.white.opacity(0.6))
            }
            VStack(alignment: .leading, spacing: 4) {
                HStack {
                    Text(L("Volume")).font(.system(size: 13, weight: .semibold)).foregroundColor(.white)
                    Spacer()
                    Text("\(Int(session.volume))").font(.system(size: 13, design: .monospaced)).foregroundColor(.white.opacity(0.8))
                }
                Slider(value: $session.volume, in: 0...100, step: 1)
            }
            toggleRow("Echo reduction",
                      hint: "Removes the project's sound picked up from the speakers and the steady background noise, keeping your voice as it is (best effort; headphones are better).",
                      isOn: $session.echoReduction, enabled: idle)
            toggleRow("Mute project", hint: "Sounds in all clips will be turned off while recording.",
                      isOn: $session.muteProject, enabled: idle)
            toggleRow("Enhance voice",
                      hint: "Does what Echo reduction does, more strongly, and also removes rumble, pops and mouth clicks and evens out the level.",
                      isOn: $session.enhanceVoice, enabled: session.state != .processing)
        }
    }

    private func toggleRow(_ title: String, hint: String, isOn: Binding<Bool>, enabled: Bool) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Toggle(isOn: isOn) {
                Text(L(title)).font(.system(size: 13, weight: .semibold)).foregroundColor(.white)
            }
            .tint(Color.mdPrimary)
            .disabled(!enabled)
            Text(L(hint)).font(.system(size: 11)).foregroundColor(.white.opacity(0.55)).fixedSize(horizontal: false, vertical: true)
        }
    }
}

/// 28 bars: green, yellow above 65 %, red above 85 % (the shared panel contract).
private struct VoiceoverMeter: View {
    let level: Double
    var body: some View {
        GeometryReader { geo in
            let bars = 28
            let gap: CGFloat = 2
            let w = (geo.size.width - gap * CGFloat(bars - 1)) / CGFloat(bars)
            HStack(spacing: gap) {
                ForEach(0..<bars, id: \.self) { i in
                    let f = Double(i + 1) / Double(bars)
                    let on = f <= level + 1e-9
                    let color: Color = f > 0.85 ? .red : (f > 0.65 ? .yellow : .green)
                    RoundedRectangle(cornerRadius: 1).fill(on ? color : Color.white.opacity(0.12)).frame(width: max(1, w))
                }
            }
        }
        .frame(maxWidth: 220)
    }
}

// MARK: - Live clip

/// The take as it grows: an audio-clip block with the live waveform. Only the part on screen is drawn (a long take at a
/// high zoom would otherwise need a huge canvas). Placed in the track area's coordinates (x = time * pps).
struct VoiceoverLiveClipView: View {
    let start: Float
    let seconds: Double
    let peaks: [Float]
    let pps: CGFloat
    /// The track area's visible time range.
    let visibleFrom: Double
    let visibleTo: Double

    var body: some View {
        let s = Double(start), e = Double(start) + seconds
        let from = max(s, visibleFrom), to = min(e, visibleTo)
        if to > from {
            Canvas { ctx, size in
                let rect = CGRect(origin: .zero, size: size)
                ctx.fill(Path(roundedRect: rect, cornerRadius: 4), with: .color(Color(hex: "#1565C0").opacity(0.85)))
                let blocks = peaks.count / 2
                guard blocks > 0 else { return }
                let mid = size.height / 2
                let amp = size.height / 2 - 4
                var path = Path()
                var x: CGFloat = 0            // one bar per point
                while x < size.width {
                    let t = from + Double(x / pps)
                    let b = Int((t - s) / 0.02)
                    if b >= 0 && b < blocks {
                        let lo = CGFloat(peaks[2 * b]), hi = CGFloat(peaks[2 * b + 1])
                        path.move(to: CGPoint(x: x, y: mid - max(0.5, hi * amp)))
                        path.addLine(to: CGPoint(x: x, y: mid - min(-0.5, lo * amp)))
                    }
                    x += 1
                }
                ctx.stroke(path, with: .color(.white.opacity(0.85)), lineWidth: 1)
            }
            .frame(width: max(0, CGFloat(to - from) * pps), height: Constants.TRACK_CLIP_HEIGHT)
            .offset(x: CGFloat(from) * pps)
            .allowsHitTesting(false)
        }
    }
}
