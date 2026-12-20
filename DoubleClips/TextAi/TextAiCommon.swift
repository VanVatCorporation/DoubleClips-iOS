import SwiftUI

// What the Captions and Translate sheets share: the small pieces they are made of, and what they need from the editor.

enum TextAiKind: String, Identifiable {
    case captions, translate
    var id: String { rawValue }
}

/// The clips the captions sheet was told to use, by id: a deleted one is left out until an undo brings it back.
@MainActor
final class CaptionPicks {
    /// Whose sound is heard; none = the whole timeline.
    var audio: [UUID] = []
    /// The text clip the captions copy (look, place, keyframes, animations); none = the plain caption look.
    var look: [UUID] = []
    nonisolated init() {}
}

/// What the Captions and Translate sheets need from the editor. The closures that change the project are called on the main thread and
/// each one is ONE undo step.
struct TextAiHost {
    let timeline: EditingView.Timeline
    let projectPath: String
    let frameRate: Int
    let videoHeight: Int
    /// The selected clips, whatever their track (one clip when a single clip is selected).
    let selectedClips: () -> [EditingView.Clip]
    /// What the captions sheet was told to use, kept between two openings of it.
    let captionPicks: CaptionPicks
    /// Puts the captions on ONE new track (or, replacing the previous captions, on the track they were on).
    let placeCaptions: (_ clips: [EditingView.Clip], _ replaceOld: Bool) -> Void
    /// Sets the text of these clips.
    let replaceTexts: (_ pairs: [(clip: EditingView.Clip, text: String)]) -> Void
    /// Adds each translated twin (same time as its original) on a new track above everything.
    let addTranslatedCopies: (_ pairs: [(original: EditingView.Clip, twin: EditingView.Clip)]) -> Void
}

/// A "stop" flag a background thread may read.
final class TextAiCancelFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var value = false
    var isSet: Bool { lock.lock(); defer { lock.unlock() }; return value }
    func set(_ on: Bool) { lock.lock(); value = on; lock.unlock() }
}

func creditsText(_ n: Double) -> String {
    n >= 100 ? String(format: "%.0f", n) : String(format: "%.1f", n)
}

/// A user-readable line for a failed call.
func describeServiceError(_ error: Error) -> String {
    if let e = error as? ServiceError {
        return e.code == "no_session" ? L("Sign in from the Profile tab to use this.") : e.message
    }
    return error.localizedDescription
}

/// What a refusal for lack of quota says: how much it needs and what is left.
func quotaRefusalText(_ q: ServiceError) -> String {
    if !q.fitsOnAnotherDay {
        return Lf("This needs about %@ credits, more than the %@ your plan allows in one day. Choose less, or get more resources.",
                  creditsText(q.neededCredits), creditsText(q.dailyLimitCredits))
    }
    return Lf("This needs about %@ credits and you have %@ left today.", creditsText(q.neededCredits), creditsText(q.remainingCredits))
}

/// The bottom of both sheets: the status line, the progress bar, the compute quota with the price of this run, and the way to get more.
struct TextAiFooter: View {
    let status: String
    let statusIsError: Bool
    let running: Bool
    /// nil = indeterminate
    let progress: Double?
    let creditsUsed: Double
    let creditsLimit: Double
    let signedIn: Bool
    /// The estimate for this run; nil = nothing to estimate yet.
    let cost: Double?
    @Environment(\.openURL) private var openURL

    private var remaining: Double { max(0, creditsLimit - creditsUsed) }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            if !status.isEmpty {
                Text(status).font(.footnote).foregroundStyle(statusIsError ? Color.red : Color.secondary)
            }
            if running {
                if let progress { ProgressView(value: min(max(progress, 0.02), 1)) }
                else { ProgressView().progressViewStyle(.linear) }
            }
            if creditsLimit > 0 {
                ProgressView(value: min(max(creditsUsed, 0), creditsLimit), total: creditsLimit)
                    .tint(QuotaTone.of(used: creditsUsed, total: creditsLimit).color)
            }
            HStack {
                Text(creditsLimit > 0 ? Lf("%@ credits left", creditsText(remaining))
                     : (signedIn ? L("Checking quota…") : ""))
                    .font(.caption).foregroundStyle(.secondary)
                Spacer()
                if let cost {
                    Text(Lf("≈ %@ credits", creditsText((cost * 10).rounded(.up) / 10)))
                        .font(.caption)
                        .foregroundStyle(cost > remaining && creditsLimit > 0 ? Color.red : Color.secondary)
                }
            }
            Button("Get more resources") { openURL(Plans.url) }.font(.caption).buttonStyle(.borderless)
        }
    }
}
