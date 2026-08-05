import AVFoundation
import Foundation
import Observation

/// One sentence, spoken in a voice you are thinking about choosing (v1.5 §G2).
///
/// A **third** synthesizer instance, and that is the whole design. The playback
/// synthesizer is mid-book with a queue, a generation counter and a stall
/// watchdog watching it; the duration model's `SilentRenderer` is measuring the
/// book offline and any interference re-prices it. Neither may be touched to
/// say eight words out loud, so the previewer owns its own and stops it when
/// the picker closes or another preview starts.
@MainActor
@Observable
final class VoicePreviewer: NSObject, AVSpeechSynthesizerDelegate {

    /// Deliberately fixed, deliberately unremarkable: the point is to compare
    /// voices, so the sentence has to be the same one every time.
    static let sentence = "This is how a chapter of your book will sound in this voice."

    /// The voice currently speaking, so the row that started it can show it.
    private(set) var speakingVoice: String?

    @ObservationIgnored private let synthesizer = AVSpeechSynthesizer()

    override init() {
        super.init()
        synthesizer.delegate = self
    }

    /// Speaks the sample in `identifier` (nil = the system voice) at the rate
    /// the reader is set to, after stopping whatever was previewing before.
    func play(voiceIdentifier identifier: String?, multiplier: Double) {
        stop()
        let utterance = AVSpeechUtterance(string: Self.sentence)
        utterance.rate = RateMapper.rate(for: RateMapper.clampMultiplier(multiplier))
        if let identifier, let voice = AVSpeechSynthesisVoice(identifier: identifier) {
            utterance.voice = voice
        }
        speakingVoice = identifier ?? Self.systemVoiceKey
        synthesizer.speak(utterance)
    }

    func stop() {
        speakingVoice = nil
        if synthesizer.isSpeaking || synthesizer.isPaused {
            synthesizer.stopSpeaking(at: .immediate)
        }
    }

    /// The `speakingVoice` value that stands for "System default", which has no
    /// identifier of its own.
    static let systemVoiceKey = "__system__"

    func isSpeaking(voiceIdentifier identifier: String?) -> Bool {
        speakingVoice == (identifier ?? Self.systemVoiceKey)
    }

    // MARK: - Delegate

    nonisolated func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer,
                                       didFinish utterance: AVSpeechUtterance) {
        clearOnMain()
    }

    nonisolated func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer,
                                       didCancel utterance: AVSpeechUtterance) {
        clearOnMain()
    }

    private nonisolated func clearOnMain() {
        if Thread.isMainThread {
            MainActor.assumeIsolated { self.speakingVoice = nil }
        } else {
            DispatchQueue.main.async {
                MainActor.assumeIsolated { self.speakingVoice = nil }
            }
        }
    }
}
