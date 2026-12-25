import Foundation

/// Pure rules that turn what the speech-to-text service heard (segments in the time of the SENT audio) into caption clips on ONE timeline
/// track: shifted by where that audio started, put on whole frames, never overlapping, never shorter than the shortest clip the editor
/// allows, never past the end of the range. The Swift twin of Desktop/Android `CaptionPlanner.java`; no UI here so it can be tested alone.
enum CaptionPlanner {
    /// One thing heard: seconds in the sent audio, and its text.
    struct Seg {
        let start: Double
        let end: Double
        let text: String
        /// A line to show above the text (the original of a translation), or nil.
        var above: String?
    }

    /// One caption clip to create: timeline seconds (whole frames) and the text it shows.
    struct Spec {
        var start: Float
        var duration: Float
        /// One line, or two when there is a line above.
        let text: String
        var end: Float { start + duration }
    }

    /// - offset: the timeline second the sent audio started at (the range start)
    /// - limit: the timeline second the captions must end by (the range end); `<= 0` = no limit
    /// - fps: the project's frame rate: every start and end is put on a whole frame
    /// - minDuration: the shortest clip the editor allows (seconds)
    static func plan(_ segs: [Seg], offset: Double, limit: Double, fps: Int, minDuration: Float) -> [Spec] {
        let rate = max(1, fps)
        let frame = 1 / Float(rate)
        let shortest = max(minDuration, frame)
        // Stable: segments that start together keep the order they were heard in.
        let sorted = segs.enumerated().sorted { a, b in
            a.element.start != b.element.start ? a.element.start < b.element.start : a.offset < b.offset
        }.map { $0.element }

        var out: [Spec] = []
        for s in sorted {
            let text = clean(s.text)
            if text.isEmpty { continue }
            var start = snap(offset + s.start, rate)
            var end = snap(offset + s.end, rate)
            if limit > 0 {
                let cap = snap(limit, rate)
                if start >= cap { continue }
                end = min(end, cap)
            }
            // The previous caption gives way: a caption starts exactly where the next one begins, never on top of it.
            if let prev = out.last, start < prev.end {
                let room = start - prev.start
                if room >= shortest { out[out.count - 1].duration = room }      // cut the previous one short
                else { start = prev.end }                                        // too short to cut: this one waits for it
            }
            if end - start < shortest { end = start + shortest }
            if limit > 0 && end > snap(limit, rate) + 1e-4 { end = snap(limit, rate) }
            if end - start < shortest - 1e-4 { continue }                        // nowhere left to put it
            let above = clean(s.above)
            out.append(Spec(start: start, duration: end - start, text: above.isEmpty || above == text ? text : above + "\n" + text))
        }
        return out
    }

    // MARK: Words per caption

    /// A pause between two words shorter than this doesn't take the caption off the screen.
    private static let bridge = 0.5
    private typealias Letters = [Unicode.Scalar]

    /// One thing heard, cut into pieces of at most `perClip` words (`<= 0`: left as it is). In Chinese and Japanese, which have no
    /// spaces, a character counts as a word.
    /// - words: when each word was said, in order (nil: not known, the time is then shared out by how long the pieces are). Only for a
    ///   text in the language that was spoken.
    static func split(_ s: Seg, words: [Seg]?, perClip: Int) -> [Seg] {
        let text = Letters(clean(s.text).unicodeScalars)
        var units = units(text)
        guard perClip > 0, !units.isEmpty else { return [s] }
        var times: [(start: Double, end: Double)]?
        if let said = said(text, words) { units = said.map { $0.at }; times = said.map { ($0.start, $0.end) } }
        let n = units.count, count = (n + perClip - 1) / perClip
        let above = share(Letters(clean(s.above).unicodeScalars), count)
        return (0..<count).map { g in
            let first = g * perClip, next = first + perClip
            let from = g == 0 ? 0 : units[first].lowerBound, to = next < n ? units[next].lowerBound : text.count
            var start = s.start + (s.end - s.start) * Double(from) / Double(text.count)
            var end = s.start + (s.end - s.start) * Double(to) / Double(text.count)
            if let times {
                start = times[first].start
                end = times[min(n, next) - 1].end
                if next < n, times[next].start - end < bridge { end = times[next].start }
            }
            return Seg(start: start, end: max(start, end), text: string(text[from..<to]), above: above[g])
        }
    }

    /// The text in `count` pieces of about as many words each; with fewer words than that, some are empty.
    private static func share(_ text: Letters, _ count: Int) -> [String] {
        let units = units(text), n = units.count
        return (0..<count).map { g in
            let first = g * n / count, next = (g + 1) * n / count
            if first == next { return "" }
            return string(text[(first == 0 ? 0 : units[first].lowerBound)..<(next < n ? units[next].lowerBound : text.count)])
        }
    }

    /// Where the words that were timed are in the text, with their times; nil when they don't match it.
    private static func said(_ text: Letters, _ words: [Seg]?) -> [(at: Range<Int>, start: Double, end: Double)]? {
        guard let words else { return nil }
        var out: [(at: Range<Int>, start: Double, end: Double)] = []
        var from = 0
        for w in words {
            let word = Letters(clean(w.text).unicodeScalars)
            if units(word).isEmpty { continue }                       // a comma of its own
            guard from + word.count <= text.count,
                  let i = (from...(text.count - word.count)).first(where: { text[$0..<($0 + word.count)].elementsEqual(word) }) else { return nil }
            from = i + word.count
            if let last = out.last, !text[i - 1].properties.isWhitespace, !unspaced(text[i]) {      // "don" + "'t"
                out[out.count - 1] = (last.at.lowerBound..<from, last.start, w.end)
            } else {
                out.append((i..<from, w.start, w.end))
            }
        }
        return out.isEmpty ? nil : out
    }

    /// The words of a text; signs standing alone are not words.
    private static func units(_ text: Letters) -> [Range<Int>] {
        var out: [Range<Int>] = []
        var from: Int?, letters = false, lastUnspaced = false
        for (i, c) in text.enumerated() {
            let space = c.properties.isWhitespace, own = unspaced(c), letter = own || CharacterSet.letters.contains(c) || CharacterSet.decimalDigits.contains(c)
            if let start = from, letters, space || own || (lastUnspaced && letter && c.value != 0x30FC) {
                out.append(start..<i)
                from = nil
                letters = false
            }
            if space { from = nil } else if from == nil { from = i; letters = false }
            if letter { letters = true; lastUnspaced = own || (c.value == 0x30FC && lastUnspaced) }
        }
        if let from, letters { out.append(from..<text.count) }
        return out
    }

    /// Han, Hiragana and Katakana: written without spaces between words.
    private static func unspaced(_ c: Unicode.Scalar) -> Bool {
        switch c.value {
        case 0x3041...0x30FA, 0x3400...0x4DBF, 0x4E00...0x9FFF, 0xF900...0xFAFF, 0x20000...0x3FFFF: return true
        default: return false
        }
    }

    private static func string(_ letters: ArraySlice<Unicode.Scalar>) -> String {
        var view = String.UnicodeScalarView()
        view.append(contentsOf: letters)
        return String(view).trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// Whisper puts a space before most segments, and may break lines: one tidy line of text.
    static func clean(_ text: String?) -> String {
        guard let text else { return "" }
        return text.split(whereSeparator: { $0.isWhitespace }).joined(separator: " ")
    }

    private static func snap(_ seconds: Double, _ rate: Int) -> Float {
        Float((seconds * Double(rate) + 0.5).rounded(.down)) / Float(rate)
    }
}
