import Foundation

/// Live "time left" estimate.
///
/// Seeded from a nominal 190 words-per-minute at 1×, then calibrated by an
/// EWMA over the interval between consecutive word-boundary callbacks.
/// Gaps longer than `maxSampleInterval` are discarded (pauses, chapter
/// breaks, the user reseeking). Changing speed rescales the calibrated value
/// instead of throwing the calibration away.
final class TimeRemainingEstimator {
    static let baseWordsPerMinute: Double = 190
    static let alpha: Double = 0.05
    static let maxSampleInterval: TimeInterval = 2.0

    private(set) var secondsPerWord: Double
    private(set) var isCalibrated = false
    private(set) var multiplier: Double
    private var lastSampleTime: Date?

    init(multiplier: Double = 1.0) {
        self.multiplier = multiplier
        self.secondsPerWord = Self.seedSecondsPerWord(multiplier: multiplier)
    }

    static func seedSecondsPerWord(multiplier: Double) -> Double {
        let m = max(0.01, multiplier)
        return 60.0 / (baseWordsPerMinute * m)
    }

    /// Adopts a seconds-per-word value measured earlier — the per-voice
    /// calibration restored from `VoiceCalibrationStore` (v1.3 §5). It counts
    /// as calibrated, so the ETA and the "actual" label are honest from the
    /// first word rather than after a minute of convergence, and live samples
    /// keep refining it from there.
    func adopt(secondsPerWord: Double) {
        guard secondsPerWord.isFinite, secondsPerWord > 0 else { return }
        self.secondsPerWord = secondsPerWord
        isCalibrated = true
        lastSampleTime = nil
    }

    /// Drops calibration and re-seeds at `multiplier`.
    func reset(multiplier: Double? = nil) {
        if let multiplier { self.multiplier = multiplier }
        secondsPerWord = Self.seedSecondsPerWord(multiplier: self.multiplier)
        isCalibrated = false
        lastSampleTime = nil
    }

    /// Called on every word-boundary callback.
    /// `wordsAdvanced` lets the sample account for callbacks that skip words.
    func noteWordBoundary(at time: Date = Date(), wordsAdvanced: Int = 1) {
        defer { lastSampleTime = time }
        guard let last = lastSampleTime else { return }
        let elapsed = time.timeIntervalSince(last)
        guard elapsed > 0, elapsed <= Self.maxSampleInterval else { return }
        let words = max(1, wordsAdvanced)
        let sample = elapsed / Double(words)
        secondsPerWord = Self.alpha * sample + (1 - Self.alpha) * secondsPerWord
        isCalibrated = true
    }

    /// Playback stopped or jumped; the next interval isn't a valid sample.
    func breakSampleChain() {
        lastSampleTime = nil
    }

    /// Rescales the current estimate rather than restarting calibration.
    func setMultiplier(_ newMultiplier: Double) {
        let old = max(0.01, multiplier)
        let new = max(0.01, newMultiplier)
        guard new != old else { return }
        multiplier = newMultiplier
        if isCalibrated {
            secondsPerWord *= old / new
        } else {
            secondsPerWord = Self.seedSecondsPerWord(multiplier: newMultiplier)
        }
        breakSampleChain()
    }

    func remaining(totalWords: Int, currentWordIndex: Int) -> TimeInterval {
        let left = max(0, totalWords - currentWordIndex)
        return Double(left) * secondsPerWord
    }

    func elapsed(currentWordIndex: Int) -> TimeInterval {
        Double(max(0, currentWordIndex)) * secondsPerWord
    }

    func total(totalWords: Int) -> TimeInterval {
        Double(max(0, totalWords)) * secondsPerWord
    }
}
