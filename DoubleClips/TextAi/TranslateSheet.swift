import SwiftUI
import Combine

/// Translates the text of text clips, whatever made them (captions, titles, anything typed). Which clips: the selected text clips and every
/// text clip in the same group as one of them (the captions of one run are one group), or all the text on the timeline. The result either
/// replaces the text in place or is added as copies on new tracks; both are one undo step. The same as the Android and desktop editors' Translate.
@MainActor
final class TranslateModel: ObservableObject {
    /// Copies made here share a group id with this prefix (captions use "cap-", so "delete current captions" leaves them alone).
    static let groupPrefix = "tr-"
    private static let prefSource = "translate_source"
    private static let prefTarget = "translate_target"

    let host: TextAiHost
    private let client = OpenEditzServices.translate

    // What the user chose
    @Published var allScope = false                       // false = the selected text and its group
    @Published var source = "en" {
        didSet { if languagesReady { UserDefaults.standard.set(source, forKey: Self.prefSource) } }
    }
    @Published var target = "vi" {
        didSet { if languagesReady { UserDefaults.standard.set(target, forKey: Self.prefTarget) } }
    }
    @Published var asCopies = false                       // false = replace the text

    // What is known
    @Published private(set) var languages: [ServiceLanguage] = []
    @Published private(set) var languagesReady = false
    @Published private(set) var me: TranslateClient.Me?

    // The run
    @Published private(set) var status = ""
    @Published private(set) var statusIsError = false
    @Published private(set) var running = false
    @Published private(set) var canceling = false
    @Published private(set) var progress: Double?
    @Published var quotaMessage: String?

    private let cancelFlag = TextAiCancelFlag()

    init(host: TextAiHost) { self.host = host }

    // MARK: - What will be translated

    struct Snapshot {
        let clips: [EditingView.Clip]
        let plan: TranslatePlan
        let problem: String?
        let estimate: Double?
    }

    private static func isText(_ c: EditingView.Clip) -> Bool {
        c.type == .text && !(c.textContent ?? "").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    /// The text clips to translate now, in timeline order.
    private func targets() -> [EditingView.Clip] {
        let all = host.timeline.tracks.flatMap { $0.clips }
        var picked: [EditingView.Clip] = []
        var seen = Set<UUID>()
        func add(_ c: EditingView.Clip) { if seen.insert(c.id).inserted { picked.append(c) } }
        if allScope {
            for c in all where Self.isText(c) { add(c) }
        } else {
            var groups = Set<String>()
            for c in host.selectedClips() where Self.isText(c) {
                add(c)
                if let g = c.groupId, !g.isEmpty { groups.insert(g) }
            }
            if !groups.isEmpty { for c in all where Self.isText(c) && groups.contains(c.groupId ?? "") { add(c) } }
        }
        return picked.sorted { $0.trackIndex != $1.trackIndex ? $0.trackIndex < $1.trackIndex : $0.startTime < $1.startTime }
    }

    var signedIn: Bool { TranslateClient.hasSession }

    var snapshot: Snapshot {
        let clips = targets()
        let m = me
        let plan = TranslatePlan.of(clips.map { $0.textContent }, maxItems: m?.maxItems ?? 20,
                                    maxCharsPerItem: m?.maxCharsPerItem ?? 500, maxCharsPerRequest: m?.maxCharsPerRequest ?? 1500)
        var problem: String?
        if !signedIn { problem = L("Sign in from the Profile tab to use this.") }
        else if let m, !m.ready { problem = L("Translation is offline right now. Try again in a little while.") }
        else if clips.isEmpty { problem = allScope ? L("There is no text on the timeline.") : L("Select the text clips to translate on the timeline.") }
        else if plan.texts.isEmpty { problem = Lf("None of that text can be translated (each text can have at most %lld characters).", m?.maxCharsPerItem ?? 500) }
        else if source == target { problem = L("Choose two different languages.") }
        let estimate = (m != nil && !plan.texts.isEmpty) ? m!.estimate(chars: plan.chars) : nil
        return Snapshot(clips: clips, plan: plan, problem: problem, estimate: estimate)
    }

    func canTranslate(_ s: Snapshot) -> Bool { !running && s.problem == nil && me != nil && languagesReady }

    /// What the status line shows: the progress / result of the run, or the reason Translate is off.
    func line(_ s: Snapshot) -> (text: String, isError: Bool) {
        if running { return (status, statusIsError) }
        if let p = s.problem { return (p, false) }
        return (status, statusIsError)
    }

    // MARK: - Loading

    func onAppear() {
        Task { await loadMe() }
        Task { await loadLanguages() }
    }

    func loadMe() async {
        guard signedIn else { me = nil; return }
        do { me = try await client.me() }
        catch { if !running { setStatus(describeServiceError(error), error: true) } }
    }

    private func loadLanguages() async {
        guard !languagesReady, signedIn else { return }
        do {
            let all = try await client.languages().sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
            languages = all
            func pick(_ saved: String?, _ fallback: String) -> String {
                if let saved, all.contains(where: { $0.code == saved }) { return saved }
                if all.contains(where: { $0.code == fallback }) { return fallback }
                return all.first?.code ?? fallback
            }
            source = pick(UserDefaults.standard.string(forKey: Self.prefSource), "en")
            target = pick(UserDefaults.standard.string(forKey: Self.prefTarget), AppLanguage.currentCode == "vi" ? "en" : "vi")
            languagesReady = true
        } catch {
            // Translate stays disabled: reopening the sheet retries
        }
    }

    private func setStatus(_ text: String, error: Bool = false) {
        status = text
        statusIsError = error
    }

    // MARK: - Translate

    func requestCancel() {
        cancelFlag.set(true)
        canceling = true
        setStatus(L("Canceling…"))
    }

    func start() {
        let snap = snapshot
        guard canTranslate(snap), !source.isEmpty, !target.isEmpty, source != target else { return }
        cancelFlag.set(false)
        canceling = false
        running = true
        progress = nil
        setStatus(L("Translating…"))
        Task { await run(snap, from: source, to: target, copies: asCopies) }
    }

    private func run(_ snap: Snapshot, from: String, to: String, copies: Bool) async {
        let plan = snap.plan
        var done: [String: String] = [:]          // original text -> translation
        var charged = 0.0
        var failure: String?
        var quotaRefusal: ServiceError?
        var finished = 0
        do {
            for batch in plan.batches {
                if cancelFlag.isSet { break }
                let texts = batch.map { plan.texts[$0] }
                let r = try await client.translate(source: from, target: to, texts: texts)
                charged += r.chargedCredits
                for (k, t) in texts.enumerated() { done[t] = r.items[k] }
                finished += 1
                progress = Double(finished) / Double(max(1, plan.batches.count))
            }
        } catch let e as ServiceError {
            if e.isQuota {
                quotaRefusal = e
                failure = L("Not enough compute quota for this.")
            } else if e.isTosRequired {
                failure = L("Accept the Terms of Service to translate text. Signing in again will ask you.")
            } else {
                failure = describeServiceError(e)
            }
        } catch {
            failure = describeServiceError(error)
        }
        if let quotaRefusal { quotaMessage = quotaRefusalText(quotaRefusal) }
        finish(snap, done: done, charged: charged, failure: failure, copies: copies)
    }

    /// At the end: applies whatever was translated (even when the run stopped early).
    private func finish(_ snap: Snapshot, done: [String: String], charged: Double, failure: String?, copies: Bool) {
        let canceled = cancelFlag.isSet
        var pairs: [(clip: EditingView.Clip, text: String)] = []
        for c in snap.clips {
            let key = (c.textContent ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            if let t = done[key] {
                let text = t.trimmingCharacters(in: .whitespacesAndNewlines)
                if !text.isEmpty { pairs.append((c, text)) }
            }
        }
        var message: String
        let error = failure != nil
        if pairs.isEmpty {
            message = failure ?? L("Canceled.")
        } else {
            if copies {
                let group = Self.groupPrefix + String(ClipGrouping.newId().dropFirst(2))
                var twins: [(original: EditingView.Clip, twin: EditingView.Clip)] = []
                for p in pairs {
                    let twin = p.clip.copy()
                    twin.textContent = p.text
                    twin.groupId = group
                    twins.append((p.clip, twin))
                }
                host.addTranslatedCopies(twins)
            } else {
                host.replaceTexts(pairs)
            }
            message = Lf("%lld text clips translated", pairs.count)
            if charged > 0 { message += " • " + Lf("%@ credits", creditsText(charged)) }
            if let failure { message += "\n" + failure + " " + L("The rest was not translated.") }
            else if canceled { message += "\n" + L("Canceled before the end: the rest was not translated.") }
            if snap.plan.tooLong > 0 { message += "\n" + Lf("%lld texts were too long to translate and were left as they are.", snap.plan.tooLong) }
        }
        running = false
        canceling = false
        progress = nil
        setStatus(message, error: error)
        Task { await loadMe() }
    }
}

struct TranslateSheet: View {
    @StateObject private var model: TranslateModel
    @Environment(\.dismiss) private var dismiss
    @Environment(\.openURL) private var openURL

    init(host: TextAiHost) {
        _model = StateObject(wrappedValue: TranslateModel(host: host))
    }

    @State private var showPlans = false

    var body: some View {
        let snap = model.snapshot
        let line = model.line(snap)
        NavigationStack {
            Form {
                Section(header: Text("Which text")) {
                    Picker("Which text", selection: $model.allScope) {
                        Text("Selected text and its group").tag(false)
                        Text("All text on the timeline").tag(true)
                    }
                    .pickerStyle(.segmented)
                    .labelsHidden()
                    if !snap.clips.isEmpty {
                        Text(Lf("%lld text clips, %lld different texts", snap.clips.count, snap.plan.texts.count))
                            .font(.footnote).foregroundStyle(.secondary)
                    }
                }
                Section {
                    Picker("From (the language of the text)", selection: $model.source) {
                        ForEach(model.languages) { l in Text(verbatim: l.name).tag(l.code) }
                    }
                    Picker("Translate to", selection: $model.target) {
                        ForEach(model.languages) { l in Text(verbatim: l.name).tag(l.code) }
                    }
                }
                Section(header: Text("Result")) {
                    Picker("Result", selection: $model.asCopies) {
                        Text("Replace the text").tag(false)
                        Text("Keep the original, add the translation on a new track").tag(true)
                    }
                    .pickerStyle(.inline)
                    .labelsHidden()
                }
                Section {
                    TextAiFooter(status: line.text, statusIsError: line.isError, running: model.running,
                                 progress: model.progress, creditsUsed: model.me?.creditsUsed ?? 0,
                                 creditsLimit: model.me?.creditsLimit ?? 0, signedIn: model.signedIn, cost: snap.estimate)
                } footer: {
                    Text("This text is sent to Van Vat Corp's own server to be translated. It isn't stored and never goes to another AI company.")
                }
                Section {
                    if model.running {
                        Button(role: .cancel) { model.requestCancel() } label: { Text("Cancel").frame(maxWidth: .infinity) }
                            .disabled(model.canceling)
                    }
                    Button { model.start() } label: { Text("Translate").frame(maxWidth: .infinity) }
                        .buttonStyle(.borderedProminent)
                        .disabled(!model.canTranslate(snap))
                }
            }
            .navigationTitle("Translate text")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Close") { dismiss() }.disabled(model.running)
                }
            }
        }
        .interactiveDismissDisabled(model.running)
        .onAppear { model.onAppear() }
        .alert("Compute quota", isPresented: Binding(get: { model.quotaMessage != nil }, set: { if !$0 { model.quotaMessage = nil } })) {
            SeePlansButton(isPresented: $showPlans)
            Button("OK", role: .cancel) {}
        } message: { Text(model.quotaMessage ?? "") }
        .plansSheet($showPlans)
        .openEditzTerms()
    }
}
