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
    }

    /// One caption clip to create: timeline seconds (whole frames) and the text it shows.
    struct Spec {
        var start: Float
        var duration: Float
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
            out.append(Spec(start: start, duration: end - start, text: text))
        }
        return out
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
