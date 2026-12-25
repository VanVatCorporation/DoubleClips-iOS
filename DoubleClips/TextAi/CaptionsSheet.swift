import SwiftUI
import Combine

/// Auto captions: sends the audio of the timeline (or of the selected clips) to the speech-to-text service, optionally has the
/// transcript translated, and puts the result on ONE new track of text clips that share one group id (so the whole transcript moves
/// as one). The same flow as the Android and desktop editors' Captions.
@MainActor
final class CaptionsModel: ObservableObject {
    /// Caption clips share a group id with this prefix: "delete current captions" finds them by it.
    static let groupPrefix = "cap-"
    static let auto = "auto"
    private static let captionOffsetY: Float = 0.30
    private static let minClipDuration: Float = 0.1
    private static let prefLanguage = "captions_language"
    private static let prefWords = "captions_words_per_clip"
    /// The choices of "Words per caption"; 0 = as the speech service hears it, usually a sentence.
    static let wordChoices = [0, 1, 2, 3, 4, 5, 6, 8, 10, 12, 15]

    let host: TextAiHost
    private let stt = OpenEditzServices.stt

    // What the user chose
    /// The clips to listen to (none = the whole timeline) and the text clip to copy. Kept by the editor between two openings.
    @Published var audioPicks: [UUID] { didSet { host.captionPicks.audio = audioPicks } }
    @Published var lookPicks: [UUID] { didSet { host.captionPicks.look = lookPicks } }
    @Published var spoken = CaptionsModel.auto {
        didSet { if languagesReady { UserDefaults.standard.set(spoken, forKey: Self.prefLanguage) } }
    }
    @Published var translateTo = ""                      // "" = don't translate (translation always starts off: it costs credits)
    @Published var keepOriginal = false
    /// The most words one caption shows (0 = automatic).
    @Published var wordsPerClip = CaptionsModel.wordChoices.first { $0 == UserDefaults.standard.integer(forKey: CaptionsModel.prefWords) } ?? 0 {
        didSet { UserDefaults.standard.set(wordsPerClip, forKey: Self.prefWords) }
    }
    @Published var deleteOld = false

    // What is known
    @Published private(set) var languages: [ServiceLanguage] = []
    @Published private(set) var languagesReady = false
    @Published private(set) var me: SttClient.Me?

    // The run
    @Published private(set) var status = ""
    @Published private(set) var statusIsError = false
    @Published private(set) var running = false
    @Published private(set) var canceling = false
    @Published private(set) var progress: Double?
    @Published private(set) var transcript = ""
    /// A refusal for lack of quota: the alert offers "Get more resources".
    @Published var quotaMessage: String?

    private let cancelFlag = TextAiCancelFlag()
    private var jobId: String?

    init(host: TextAiHost) {
        self.host = host
        audioPicks = host.captionPicks.audio
        lookPicks = host.captionPicks.look
    }

    // MARK: - State

    var signedIn: Bool { SttClient.hasSession }
    var translating: Bool { !translateTo.isEmpty }

    /// {start, end} in timeline seconds of what will be transcribed; nil when there is nothing to do.
    var range: (start: Double, end: Double)? {
        let chosen = clips(audioPicks)
        if !chosen.isEmpty { return CaptionAudio.rangeOf(chosen) }
        let end = Double(host.timeline.duration)
        return end > 0 ? (0, end) : nil
    }

    /// The chosen clips that are still on the timeline.
    func clips(_ ids: [UUID]) -> [EditingView.Clip] {
        let all = host.timeline.tracks.flatMap { $0.clips }
        return ids.compactMap { id in all.first { $0.id == id } }
    }

    /// What the two buttons would take right now.
    var selectedAudio: [EditingView.Clip] {
        host.selectedClips().filter { $0.type == .audio || ($0.type == .video && $0.isClipHasAudio) }
    }
    var selectedText: [EditingView.Clip] { Array(host.selectedClips().filter { $0.type == .text }.prefix(1)) }

    /// Why Generate is off, or nil.
    var problem: String? {
        guard signedIn else { return L("Sign in from the Profile tab to use this.") }
        if let m = me, !m.ready { return L("Auto captions are offline right now. Try again in a little while.") }
        if translating, let m = me, !m.translateReady { return L("Translation is offline right now. Try again in a little while.") }
        guard let r = range else {
            return L("The timeline is empty.")
        }
        if let m = me, m.maxAudioSeconds > 0, r.end - r.start > Double(m.maxAudioSeconds) {
            return Lf("That is longer than the %lld minutes one run can take. Choose a shorter part.", Int((Double(m.maxAudioSeconds) / 60).rounded(.up)))
        }
        return nil
    }

    var estimate: Double? {
        guard let m = me, let r = range else { return nil }
        return SttPricing.estimate(seconds: max(0, r.end - r.start), creditsPerAudioMinute: m.creditsPerAudioMinute,
                                   minBilledSeconds: m.minBilledSeconds, autoDetectSurcharge: m.autoDetectSurchargeCredits,
                                   wordTimestampsMultiplier: m.wordTimestampsMultiplier, autoDetect: spoken == Self.auto, words: wordsPerClip > 0 && !translating,
                                   translateCreditsPerAudioMinute: m.translateCreditsPerAudioMinute, translate: translating)
    }

    var canGenerate: Bool { !running && problem == nil && me != nil && languagesReady }

    /// What the status line shows: the progress / result of the run, or the reason Generate is off.
    var line: (text: String, isError: Bool) {
        if running { return (status, statusIsError) }
        if let p = problem { return (p, false) }
        return (status, statusIsError)
    }

    // MARK: - Loading

    func onAppear() {
        Task { await loadMe() }
        Task { await loadLanguages() }
    }

    func loadMe() async {
        guard signedIn else { me = nil; return }
        do { me = try await stt.me() }
        catch { if !running { setStatus(describeServiceError(error), error: true) } }
    }

    private func loadLanguages() async {
        guard !languagesReady, signedIn else { return }
        do {
            let all = try await stt.languages().sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
            languages = all
            let saved = UserDefaults.standard.string(forKey: Self.prefLanguage) ?? Self.auto
            spoken = (saved == Self.auto || all.contains { $0.code == saved }) ? saved : Self.auto
            languagesReady = true
        } catch {
            // the sheet stays on auto-detect with Generate disabled: reopening it retries
        }
    }

    private func setStatus(_ text: String, error: Bool = false) {
        status = text
        statusIsError = error
    }

    // MARK: - The job

    func requestCancel() {
        cancelFlag.set(true)
        canceling = true
        setStatus(L("Canceling…"))
        if let id = jobId { Task { try? await stt.cancel(id: id) } }       // the final read tells how it ended
    }

    func generate() {
        guard canGenerate, let r = range else { return }
        let code: String? = spoken == Self.auto ? nil : spoken
        let target: String? = translating ? translateTo : nil
        let bothLines = target != nil && keepOriginal
        let replace = deleteOld, perClip = wordsPerClip
        let ids = Set(clips(audioPicks).map { $0.id })
        let mix = ids.isEmpty ? host.timeline : CaptionAudio.onlyClips(of: host.timeline, ids: ids)
        // The look is fixed NOW, so editing the clip while the job runs changes nothing.
        let pattern: EditingView.Clip? = clips(lookPicks).first?.copy()

        cancelFlag.set(false)
        canceling = false
        jobId = nil
        running = true
        progress = nil
        transcript = ""
        setStatus(L("Preparing the audio…"))
        Task { await run(rangeStart: r.start, rangeEnd: r.end, code: code, target: target, bothLines: bothLines, perClip: perClip,
                         replaceOld: replace, mix: mix, pattern: pattern) }
    }

    private func run(rangeStart: Double, rangeEnd: Double, code: String?, target: String?, bothLines: Bool, perClip: Int, replaceOld: Bool,
                     mix: EditingView.Timeline, pattern: EditingView.Clip?) async {
        let flag = cancelFlag
        var audio: URL?
        var heard: [SttClient.Segment] = []
        var translated: [Int: String] = [:]          // segment id -> its translation
        var translatedCount = 0                       // how many items the server has sent (translationSince)
        var last: SttClient.Job?
        var failure: String?
        var quotaRefusal: ServiceError?
        do {
            let file = try await CaptionAudio.extract(timeline: mix, projectPath: host.projectPath,
                                                      rangeStart: rangeStart, rangeEnd: rangeEnd, isCancelled: { flag.isSet })
            audio = file
            if flag.isSet { throw CancellationError() }

            setStatus(L("Sending the audio…"))
            var job = try await stt.submit(audio: file, language: code, wordTimestamps: perClip > 0 && target == nil, translateTo: target)
            let id = job.id
            jobId = id
            last = job
            if flag.isSet { try? await stt.cancel(id: id) }
            var errors = 0
            while true {
                do {
                    job = try await stt.job(id: id, since: heard.count, translationSince: translatedCount)
                    errors = 0
                } catch let e as ServiceError where e.code == "not_found" || e.isUnauthorized {
                    throw e
                } catch {
                    errors += 1
                    if errors >= 5 { throw error }
                    try await Task.sleep(nanoseconds: 2_000_000_000)
                    continue
                }
                last = job
                let fresh = job.segments
                heard.append(contentsOf: fresh)
                if let t = job.translation {
                    translatedCount += t.items.count
                    for item in t.items { translated[item.id] = item.text }
                }
                showProgress(job, fresh)
                if job.isOver { break }
                try await Task.sleep(nanoseconds: 1_500_000_000)
            }
        } catch is CancellationError {
            cancelFlag.set(true)
        } catch let e as CaptionAudio.Failure {
            failure = e.message
        } catch let e as ServiceError {
            if e.isQuota {
                quotaRefusal = e
                failure = L("Not enough compute quota for this.")
            } else if e.isTosRequired {
                // The popup was shown (and the call repeated if accepted): getting here means the user declined, or could not be asked.
                failure = L("Accept the Terms of Service to use auto captions. Signing in again will ask you.")
            } else {
                failure = describeServiceError(e)
            }
        } catch {
            failure = describeServiceError(error)
        }
        if let audio { try? FileManager.default.removeItem(at: audio) }
        if let quotaRefusal { quotaMessage = quotaRefusalText(quotaRefusal) }
        finish(last: last, heard: heard, translated: translated, target: target, bothLines: bothLines, perClip: perClip, failure: failure,
               rangeStart: rangeStart, rangeEnd: rangeEnd, pattern: pattern, replaceOld: replaceOld)
    }

    private func showProgress(_ job: SttClient.Job, _ fresh: [SttClient.Segment]) {
        guard running else { return }
        if job.phase == "queued" || job.status == "queued" {
            setStatus(job.position > 0 ? Lf("Waiting in line (%lld ahead)…", job.position) : L("Waiting for a free slot…"))
            progress = nil
        } else {
            setStatus(job.phase == "translating" ? L("Translating…") : L("Listening…"))
            progress = job.progress
        }
        if !fresh.isEmpty {
            let added = fresh.map { $0.text.trimmingCharacters(in: .whitespacesAndNewlines) }.joined(separator: "\n")
            transcript += (transcript.isEmpty ? "" : "\n") + added
        }
    }

    // MARK: - The result

    private func finish(last: SttClient.Job?, heard: [SttClient.Segment], translated: [Int: String], target: String?, bothLines: Bool, perClip: Int,
                        failure: String?, rangeStart: Double, rangeEnd: Double, pattern: EditingView.Clip?, replaceOld: Bool) {
        let canceled = cancelFlag.isSet
        let jobFailed = last?.isFailed ?? false
        let jobError = last?.errorMessage
        let charged = last?.chargedCredits ?? 0
        let detected = last?.language
        var message: String
        var error = false

        if canceled {
            message = L("Canceled. The part that was not processed is refunded.")
        } else if let failure {
            message = failure
            error = true
        } else {
            // done, or failed half way: whatever was heard is kept.
            // What each caption says: the original, or (when translating) the translation of the same segment, falling back to the
            // original wherever a segment has none; with both lines, the original above it. Then cut to the words per caption: at the
            // times the words were said when they are known (they are only for the original).
            let useTranslation = target != nil && !translated.isEmpty
            var segs: [CaptionPlanner.Seg] = []
            for sg in heard {
                let t = useTranslation ? translated[sg.id] : nil
                let translation = t?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false ? t : nil
                let said = translation != nil ? nil : sg.words?.map { CaptionPlanner.Seg(start: $0.start, end: $0.end, text: $0.text) }
                segs += CaptionPlanner.split(.init(start: sg.start, end: sg.end, text: translation ?? sg.text,
                                                   above: translation != nil && bothLines ? sg.text : nil), words: said, perClip: perClip)
            }
            let fps = host.frameRate > 0 ? host.frameRate : 30
            let specs = CaptionPlanner.plan(segs, offset: rangeStart, limit: rangeEnd, fps: fps, minDuration: Self.minClipDuration)
            if specs.isEmpty {
                message = (jobFailed && jobError != nil) ? jobError! : L("No speech was found in that part.")
                error = jobFailed
            } else {
                let group = Self.groupPrefix + String(ClipGrouping.newId().dropFirst(2))
                var clips: [EditingView.Clip] = []
                for spec in specs {
                    clips.append(makeClip(spec, text: spec.text, group: group, pattern: pattern))
                }
                host.placeCaptions(clips, replaceOld)
                message = Lf("%lld captions added", clips.count)
                if let detected, !detected.isEmpty { message += " • " + detected }
                if useTranslation, let target { message += " → " + target }
                if charged > 0 { message += " • " + Lf("%@ credits", creditsText(charged)) }
                if target != nil, let note = translationNote(last?.translation, translatedSome: useTranslation) { message += "\n" + note }
                if jobFailed {
                    message += "\n" + L("The run stopped early, so these captions may be incomplete.")
                    error = true
                }
            }
        }
        running = false
        canceling = false
        progress = nil
        transcript = ""
        setStatus(message, error: error)
        Task { await loadMe() }
    }

    /// One line about the translation when it did not (fully) happen; nil when all is well. The transcript is always kept.
    private func translationNote(_ tr: SttClient.Translation?, translatedSome: Bool) -> String? {
        guard let tr else { return translatedSome ? nil : L("The translation did not run, so the captions are in the original language.") }
        if tr.isSkipped {
            if tr.skipReason == "same_language" { return L("The speech is already in that language, so nothing was translated.") }
            if tr.skipReason == "unknown_source" { return L("The spoken language could not be told, so nothing was translated. Choose the spoken language and try again.") }
            return L("There was nothing to translate.")
        }
        if tr.isFailed && translatedSome { return L("The translation stopped early, so some captions are in the original language.") }
        if tr.isFailed || !translatedSome { return L("The translation failed, so the captions are in the original language.") }
        return nil
    }

    private func makeClip(_ spec: CaptionPlanner.Spec, text: String, group: String, pattern: EditingView.Clip?) -> EditingView.Clip {
        let c: EditingView.Clip
        if let pattern {
            // The chosen text clip is the pattern: everything of it (look, place, animations) except time, words and grouping.
            c = pattern.copy()
            c.startTime = spec.start
            c.duration = spec.duration
            c.originalDuration = spec.duration
            c.startClipTrim = 0
            c.endClipTrim = 0
            c.endTransition = nil
            c.endTransitionEnabled = false
            c.templateGroup = nil
            c.isLockedForTemplate = false
        } else {
            c = EditingView.Clip(clipName: "Caption", startTime: spec.start, duration: spec.duration, trackIndex: 0,
                                 type: .text, isClipHasAudio: false, width: 0, height: 0)
            c.fontSize = 36
            if host.videoHeight > 0 { c.videoProperties.valuePosY = Self.captionOffsetY * Float(host.videoHeight) }
        }
        c.textContent = text
        c.groupId = group
        return c
    }
}

/// Like the "choose file" field of a web page, for clips: a button that takes what is selected on the timeline, and what was taken,
/// each with an x.
private struct ClipPickRows: View {
    let button: LocalizedStringKey
    let none: LocalizedStringKey
    @Binding var picks: [UUID]
    let chosen: [EditingView.Clip]
    let selected: [EditingView.Clip]
    private let most = 5

    var body: some View {
        Button { picks = selected.map { $0.id } } label: {
            HStack {
                Text(button)
                if !selected.isEmpty { Text(verbatim: "(\(selected.count))") }
            }
        }
        .disabled(selected.isEmpty)
        if chosen.isEmpty {
            VStack(alignment: .leading, spacing: 2) {
                Text(none)
                if selected.isEmpty { Text("To choose, close this, select on the timeline and open captions again.") }
            }
            .font(.caption)
            .foregroundStyle(.secondary)
        }
        ForEach(chosen.prefix(most)) { clip in
            row(Text(verbatim: title(clip))) { picks.removeAll { $0 == clip.id } }
        }
        if chosen.count > most {
            let rest = Set(chosen.dropFirst(most).map { $0.id })
            row(Text("+\(rest.count) more")) { picks.removeAll { rest.contains($0) } }
        }
    }

    private func row(_ name: Text, remove: @escaping () -> Void) -> some View {
        HStack {
            name.lineLimit(1).truncationMode(.middle)
            Spacer()
            Button(action: remove) { Image(systemName: "xmark.circle.fill").foregroundStyle(.secondary) }
                .buttonStyle(.borderless)
                .accessibilityLabel(Text("Remove"))
        }
    }

    private func title(_ clip: EditingView.Clip) -> String {
        let text = (clip.textContent ?? "").replacingOccurrences(of: "\n", with: " ").trimmingCharacters(in: .whitespaces)
        let name = clip.type == .text && !text.isEmpty ? text : clip.clipName
        let s = Double(clip.startTime)
        return name + " · " + String(format: "%d:%04.1f", Int(s / 60), s.truncatingRemainder(dividingBy: 60))
    }
}

struct CaptionsSheet: View {
    @StateObject private var model: CaptionsModel
    @Environment(\.dismiss) private var dismiss
    @Environment(\.openURL) private var openURL

    init(host: TextAiHost) {
        _model = StateObject(wrappedValue: CaptionsModel(host: host))
    }

    @State private var showPlans = false

    var body: some View {
        NavigationStack {
            Form {
                Section(header: Text("Which audio")) {
                    ClipPickRows(button: "Use selected clips", none: "No clips chosen: the whole timeline is used.",
                                 picks: $model.audioPicks, chosen: model.clips(model.audioPicks), selected: model.selectedAudio)
                        .disabled(model.running)
                }
                Section {
                    Picker("Spoken language", selection: $model.spoken) {
                        Text("Auto-detect").tag(CaptionsModel.auto)
                        ForEach(model.languages) { l in Text(verbatim: l.name).tag(l.code) }
                    }
                    Picker("Translate to", selection: $model.translateTo) {
                        Text("Don't translate").tag("")
                        ForEach(model.languages) { l in Text(verbatim: l.name).tag(l.code) }
                    }
                    if model.translating {
                        Toggle("Also show the original text (two lines)", isOn: $model.keepOriginal)
                    }
                    Picker("Words per caption", selection: $model.wordsPerClip) {
                        ForEach(CaptionsModel.wordChoices, id: \.self) { n in
                            Text(verbatim: n == 0 ? L("Automatic (by sentence)") : n == 1 ? L("1 word") : Lf("Up to %lld words", n)).tag(n)
                        }
                    }
                    .disabled(model.running)
                }
                Section(header: Text("Copy a text clip with its keyframes")) {
                    ClipPickRows(button: "Use selected text", none: "No text clip chosen: the plain caption look is used.",
                                 picks: $model.lookPicks, chosen: model.clips(model.lookPicks), selected: model.selectedText)
                        .disabled(model.running)
                }
                Section {
                    Toggle("Delete current captions", isOn: $model.deleteOld)
                }
                if model.running && !model.transcript.isEmpty {
                    Section {
                        Text(model.transcript).font(.caption).foregroundStyle(.secondary).lineLimit(6)
                    }
                }
                Section {
                    TextAiFooter(status: model.line.text, statusIsError: model.line.isError, running: model.running,
                                 progress: model.progress, creditsUsed: model.me?.creditsUsed ?? 0,
                                 creditsLimit: model.me?.creditsLimit ?? 0, signedIn: model.signedIn, cost: model.estimate)
                } footer: {
                    Text("The audio of these clips is sent to Van Vat Corp's own server to be turned into text. It is deleted afterwards and never goes to another AI company.")
                }
                Section {
                    if model.running {
                        Button(role: .cancel) { model.requestCancel() } label: { Text("Cancel").frame(maxWidth: .infinity) }
                            .disabled(model.canceling)
                    }
                    Button { model.generate() } label: { Text("Generate captions").frame(maxWidth: .infinity) }
                        .buttonStyle(.borderedProminent)
                        .disabled(!model.canGenerate)
                }
            }
            .navigationTitle("Auto captions")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Close") { dismiss() }.disabled(model.running)
                }
            }
        }
        .interactiveDismissDisabled(model.running)       // a job keeps running only while the sheet is locked open (use Cancel)
        .onAppear { model.onAppear() }
        .alert("Compute quota", isPresented: Binding(get: { model.quotaMessage != nil }, set: { if !$0 { model.quotaMessage = nil } })) {
            SeePlansButton(isPresented: $showPlans)
            Button("OK", role: .cancel) {}
        } message: { Text(model.quotaMessage ?? "") }
        .plansSheet($showPlans)
        .openEditzTerms()
    }
}
