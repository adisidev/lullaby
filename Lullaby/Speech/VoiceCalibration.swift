import Foundation

/// Per-voice speaking-rate calibration (v1.3 §5).
///
/// `TimeRemainingEstimator` learns how long a word actually takes by watching
/// the word-boundary callbacks, but it starts from a nominal 190 wpm and needs
/// a minute of playback to converge — and every voice speaks at its own pace
/// (a Premium voice at 3× is nowhere near a compact one at 3×). The measured
/// value is therefore stored per voice, **normalised to 1×** so it can be
/// scaled to whatever speed the book is next opened at.
///
/// The table is a plain value type with no dependency on `UserDefaults`, so
/// the arithmetic and the JSON round trip are testable on their own;
/// `VoiceCalibrationStore` is the thin persistence shell around it.
struct VoiceCalibrationTable: Equatable {
    /// voice identifier (or `systemVoiceKey`) -> seconds per word at 1×.
    private(set) var entries: [String: Double]

    /// "No voice chosen" is a real, stable choice (the system default), so it
    /// gets its own slot rather than being dropped.
    static let systemVoiceKey = "system.default"

    /// Sanity bounds on a 1× seconds-per-word value: 3 wpm to 1200 wpm.
    /// Anything outside is a measurement artefact (a stall, a clock jump) and
    /// is not worth persisting.
    static let minSecondsPerWord: Double = 0.05
    static let maxSecondsPerWord: Double = 20.0

    /// Keeps the stored dictionary from growing without bound if the user
    /// browses the whole voice catalogue.
    static let maxEntries = 64

    init(entries: [String: Double] = [:]) {
        self.entries = entries.filter { Self.isPlausible($0.value) }
    }

    static func key(for voiceIdentifier: String?) -> String {
        guard let voiceIdentifier, !voiceIdentifier.isBlank else { return systemVoiceKey }
        return voiceIdentifier
    }

    static func isPlausible(_ secondsPerWord: Double) -> Bool {
        secondsPerWord.isFinite
            && secondsPerWord >= minSecondsPerWord
            && secondsPerWord <= maxSecondsPerWord
    }

    /// Records a live measurement. `secondsPerWord` is what the estimator
    /// currently believes *at `multiplier`*; it is normalised to 1× on the way
    /// in so the next session can scale it to any speed.
    mutating func record(secondsPerWord: Double, multiplier: Double, voice voiceIdentifier: String?) {
        guard secondsPerWord.isFinite, secondsPerWord > 0,
              multiplier.isFinite, multiplier > 0 else { return }
        let normalized = secondsPerWord * multiplier
        guard Self.isPlausible(normalized) else { return }
        let key = Self.key(for: voiceIdentifier)
        if entries[key] == nil, entries.count >= Self.maxEntries {
            // Evict the fastest entry: it is the one a stale measurement is
            // most likely to have produced, and it is the cheapest to relearn.
            if let victim = entries.min(by: { $0.value < $1.value })?.key {
                entries.removeValue(forKey: victim)
            }
        }
        entries[key] = normalized
    }

    /// The stored measurement for `voiceIdentifier`, scaled back up to
    /// `multiplier`. Nil when that voice has never been measured.
    func secondsPerWord(voice voiceIdentifier: String?, multiplier: Double) -> Double? {
        guard let base = entries[Self.key(for: voiceIdentifier)] else { return nil }
        let m = max(0.01, multiplier)
        let scaled = base / m
        return scaled.isFinite && scaled > 0 ? scaled : nil
    }

    // MARK: - JSON

    /// Decodes the `[String: Double]` payload; anything unreadable yields an
    /// empty table rather than an error — a lost calibration relearns itself
    /// within a minute of playback.
    init(json: String) {
        guard let data = json.data(using: .utf8),
              let decoded = try? JSONDecoder().decode([String: Double].self, from: data) else {
            self.init()
            return
        }
        self.init(entries: decoded)
    }

    var json: String {
        guard let data = try? JSONEncoder().encode(entries),
              let string = String(data: data, encoding: .utf8) else { return "{}" }
        return string
    }
}

/// `UserDefaults`-backed home for the table above. Not synced: how fast a
/// voice speaks is a property of *this* machine's installed voices.
final class VoiceCalibrationStore {
    static let defaultsKey = "voiceCalibration"

    private let defaults: UserDefaults
    private(set) var table: VoiceCalibrationTable

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        self.table = VoiceCalibrationTable(json: defaults.string(forKey: Self.defaultsKey) ?? "{}")
    }

    func secondsPerWord(voice voiceIdentifier: String?, multiplier: Double) -> Double? {
        table.secondsPerWord(voice: voiceIdentifier, multiplier: multiplier)
    }

    func record(secondsPerWord: Double, multiplier: Double, voice voiceIdentifier: String?) {
        var updated = table
        updated.record(secondsPerWord: secondsPerWord, multiplier: multiplier, voice: voiceIdentifier)
        guard updated != table else { return }
        table = updated
        defaults.set(updated.json, forKey: Self.defaultsKey)
    }
}
