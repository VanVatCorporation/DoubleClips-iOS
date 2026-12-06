import Foundation

/// Pure rules for sending the texts of text clips to the translation service: the same text is translated once, blank texts are never
/// sent, a text longer than one item may be is left as it is (and counted), and the rest is cut into requests that respect the service's
/// limits (items and characters per request). The Swift twin of Desktop/Android `TranslatePlan.java`.
struct TranslatePlan {
    /// The distinct texts to send, in order of first appearance.
    private(set) var texts: [String] = []
    /// The requests: each is a list of indexes into `texts`.
    private(set) var batches: [[Int]] = []
    /// How many distinct texts were too long for one item and are not translated.
    private(set) var tooLong = 0
    /// Characters that will be sent (what is priced).
    private(set) var chars = 0

    static func of(_ clipTexts: [String?], maxItems: Int, maxCharsPerItem: Int, maxCharsPerRequest: Int) -> TranslatePlan {
        var plan = TranslatePlan()
        var seen = Set<String>()
        for raw in clipTexts {
            let t = (raw ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            if t.isEmpty || seen.contains(t) { continue }
            seen.insert(t)
            if t.utf16.count > maxCharsPerItem {
                plan.tooLong += 1
                continue
            }
            plan.texts.append(t)
            plan.chars += t.utf16.count
        }
        var batch: [Int] = []
        var batchChars = 0
        for i in plan.texts.indices {
            let len = plan.texts[i].utf16.count
            if !batch.isEmpty && (batch.count >= max(1, maxItems) || batchChars + len > maxCharsPerRequest) {
                plan.batches.append(batch)
                batch = []
                batchChars = 0
            }
            batch.append(i)
            batchChars += len
        }
        if !batch.isEmpty { plan.batches.append(batch) }
        return plan
    }
}
