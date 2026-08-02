import AVFoundation
import Foundation

/// Maps a human-facing speed multiplier (0.5×–3.0×) to an
/// `AVSpeechUtterance.rate`.
///
/// Perceived speech speed is very non-linear in `rate`: the useful range is
/// roughly 0.5 (default) to 0.75, above which most voices become unusable.
/// The curve below is piecewise linear through three anchor points that were
/// picked by ear:
///
///     1.0× -> 0.50   (AVSpeechUtteranceDefaultSpeechRate)
///     2.0× -> 0.62
///     3.0× -> 0.75
///
/// Below 1× the curve is linear down to `slowestRate` at 0.5×.
enum RateMapper {
    static let minMultiplier: Double = 0.5
    static let maxMultiplier: Double = 3.0

    static let defaultRate = AVSpeechUtteranceDefaultSpeechRate   // 0.5
    static let rateAtDouble: Float = 0.62
    static let rateAtTriple: Float = 0.75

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
        let t = m - 2.0
        return rateAtDouble + t * (rateAtTriple - rateAtDouble)
    }

    /// Presets the speed button cycles through.
    static let presets: [Double] = [0.75, 1.0, 1.25, 1.5, 1.75, 2.0, 2.5, 3.0]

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
