import AVFoundation
import Foundation

/// Maps a human-facing speed multiplier (0.5×–4.2×) to an
/// `AVSpeechUtterance.rate`.
///
/// Perceived speech speed is very non-linear in `rate`: the useful range is
/// roughly 0.5 (default) to 0.9, above which even the best voices fall apart.
/// The curve below is piecewise linear through four anchor points that were
/// picked by ear:
///
///     1.0× -> 0.50   (AVSpeechUtteranceDefaultSpeechRate)
///     2.0× -> 0.62
///     3.0× -> 0.75
///     4.2× -> 0.88
///
/// Below 1× the curve is linear down to `slowestRate` at 0.5×. The top of the
/// range is deliberately still under the 1.0 hard maximum, and it is *not*
/// usable with every voice: compact voices garble well before it. That is a
/// documented Settings footnote, not a block (v1.3 §5).
enum RateMapper {
    static let minMultiplier: Double = 0.5
    static let maxMultiplier: Double = 4.2

    static let defaultRate = AVSpeechUtteranceDefaultSpeechRate   // 0.5
    static let rateAtDouble: Float = 0.62
    static let rateAtTriple: Float = 0.75
    static let rateAtMaximum: Float = 0.88

    /// `AVSpeechUtteranceMinimumSpeechRate` is 0.0, which is silence rather
    /// than "slow", so the 0.5× end of the slider is floored at a rate that
    /// still produces intelligible speech.
    static let slowestRate: Float = max(AVSpeechUtteranceMinimumSpeechRate, 0.30)

    static func clampMultiplier(_ multiplier: Double) -> Double {
        min(max(multiplier, minMultiplier), maxMultiplier)
    }

    static func rate(for multiplier: Double) -> Float {
        let m = Float(clampMultiplier(multiplier))
        if m <= 1.0 {
            // 0.5 -> slowestRate, 1.0 -> defaultRate
            let t = (m - Float(minMultiplier)) / Float(1.0 - minMultiplier)
            return slowestRate + t * (defaultRate - slowestRate)
        }
        if m <= 2.0 {
            let t = m - 1.0
            return defaultRate + t * (rateAtDouble - defaultRate)
        }
        if m <= 3.0 {
            let t = m - 2.0
            return rateAtDouble + t * (rateAtTriple - rateAtDouble)
        }
        let t = (m - 3.0) / Float(maxMultiplier - 3.0)
        return rateAtTriple + t * (rateAtMaximum - rateAtTriple)
    }

    // MARK: - Words per minute

    /// The nominal speaking rate at 1.0×. The UI speaks in words per minute;
    /// everything below the UI edge keeps using the multiplier, so persisted
    /// speeds from before v1.1 keep working unchanged.
    static let baseWPM: Double = 190

    static var minWPM: Double { baseWPM * minMultiplier }   // 95
    static var maxWPM: Double { baseWPM * maxMultiplier }   // 798

    static func wpm(for multiplier: Double) -> Double {
        clampMultiplier(multiplier) * baseWPM
    }

    static func multiplier(forWPM wpm: Double) -> Double {
        guard wpm.isFinite else { return 1.0 }
        return clampMultiplier(wpm / baseWPM)
    }

    static func clampWPM(_ wpm: Double) -> Double {
        guard wpm.isFinite else { return baseWPM }
        return min(max(wpm, minWPM), maxWPM)
    }

    static func formatWPM(_ wpm: Double) -> String {
        "\(Int(clampWPM(wpm).rounded())) wpm"
    }

    /// The same rate spelled out: "wpm" is read aloud as three letters (v1.5
    /// §G5), and the speed slider's value is the one number a VoiceOver user
    /// adjusts by ear.
    static func spokenWPM(_ wpm: Double) -> String {
        "\(Int(clampWPM(wpm).rounded())) words a minute"
    }

    /// The measured rate. No longer shown in the controls bar — v1.4 §2
    /// replaced that line with the whole-document estimate — but the
    /// measurement itself still drives the ETA and the per-voice calibration,
    /// and this is how it is spelled wherever it surfaces (logs, tests, and
    /// whatever reads it next).
    static func formatMeasuredWPM(_ wpm: Double) -> String {
        guard wpm.isFinite, wpm > 0 else { return "" }
        return "≈ \(Int(wpm.rounded())) actual"
    }

    /// Presets the speed button cycles through.
    static let presets: [Double] = [0.75, 1.0, 1.25, 1.5, 1.75, 2.0, 2.5, 3.0, 3.5, 4.2]

    static func nextPreset(after multiplier: Double) -> Double {
        let current = clampMultiplier(multiplier)
        for preset in presets where preset > current + 0.001 { return preset }
        return presets[0]
    }

    static func format(_ multiplier: Double) -> String {
        let rounded = (multiplier * 100).rounded() / 100
        if rounded == rounded.rounded() {
            return String(format: "%.0f×", rounded)
        }
        return String(format: "%.2g×", rounded)
    }
}
