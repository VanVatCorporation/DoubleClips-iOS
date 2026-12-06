import Foundation

/// What a speech-to-text job costs, in credits, for the preview next to the Generate button. Same rule as the service (it measures the
/// audio itself and prices it; this is only the estimate shown before sending): at least `minBilledSeconds`, per audio minute, a
/// surcharge for auto-detecting the language, a multiplier for word timestamps, and an estimate for translating.
enum SttPricing {
    static func estimate(seconds: Double, creditsPerAudioMinute: Double, minBilledSeconds: Double, autoDetectSurcharge: Double,
                         wordTimestampsMultiplier: Double, autoDetect: Bool, words: Bool,
                         translateCreditsPerAudioMinute: Double, translate: Bool) -> Double {
        let billed = max(minBilledSeconds, max(0, seconds).rounded(.up))
        var speech = billed / 60.0 * creditsPerAudioMinute * (words ? max(1, wordTimestampsMultiplier) : 1)
        if autoDetect { speech += autoDetectSurcharge }
        let translation = translate ? max(0, seconds) / 60.0 * translateCreditsPerAudioMinute : 0
        return speech + translation
    }
}
