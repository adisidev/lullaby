import AVFoundation
import Foundation
import os

/// Measures how long a piece of text takes to *say*, without saying it.
///
/// `AVSpeechSynthesizer.write(_:toBufferCallback:)` renders an utterance to PCM
/// buffers instead of the speakers, at roughly 180–190× realtime for the compact
/// voices (measured; Enhanced and Premium voices are slower, and nothing in the
/// app waits on this finishing). Summing `frameLength / sampleRate` over the
/// buffers gives the exact audio duration — the ground truth the whole ETA
/// system is built on.
///
/// Four things about `write` are not obvious and all four were learned the hard
/// way in the sampling experiment:
///
/// 1. **The instance must be its own.** Putting a synthesizer into offline mode
///    is a property of the *instance*; sharing one with playback would stop the
///    book. `SpeechEngine`'s synthesizer is never handed here.
/// 2. **A zero-frame buffer is an end marker**, not audio. Dividing by the
///    sample rate is fine, but counting the buffer is not.
/// 3. **Completion comes from the delegate**, not from the buffer callback:
///    there is no "last buffer" flag worth trusting.
/// 4. **Sequential `write` calls on one instance are fine** — which is what
///    makes a whole-book pass a simple `for` loop rather than an instance churn.
final class SilentRenderer: NSObject, AVSpeechSynthesizerDelegate {
    private static let logger = Logger(subsystem: "zip.adi.hearsay", category: "SilentRenderer")

    /// Never the playback synthesizer. See point 1 above.
    ///
    /// `nonisolated(unsafe)` because `AVSpeechSynthesizer` is not `Sendable` and
    /// this class is reached from the delegate's threads: every access to it
    /// here is either issued on the main thread (`onMain`) or is a call the
    /// framework is documented to accept from anywhere.
    private nonisolated(unsafe) let synthesizer = AVSpeechSynthesizer()

    /// Guards the three fields below, which the buffer callback and the
    /// delegate both touch from whatever thread the synthesizer feels like.
    private let lock = NSLock()
    private var continuation: CheckedContinuation<TimeInterval?, Never>?
    private var seconds: TimeInterval = 0
    /// The utterance being measured — held so it can't be deallocated
    /// mid-render, and used as the identity a late buffer or a late `didCancel`
    /// from an abandoned render is checked against. Without it, the tail of a
    /// cancelled render lands in the next one's total.
    private var inFlight: AVSpeechUtterance?

    override init() {
        super.init()
        synthesizer.delegate = self
    }

    /// Seconds of audio `text` produces with this voice at this rate, or `nil`
    /// when the render was cancelled, timed out, or the synthesizer refused it.
    ///
    /// One render at a time: the model drives this from a single task, and a
    /// second concurrent call would have nowhere to put its buffers.
    func seconds(for text: String,
                 voiceIdentifier: String?,
                 rate: Float,
                 timeout: TimeInterval) async -> TimeInterval? {
        guard !text.isBlank else { return 0 }

        let utterance = AVSpeechUtterance(string: text)
        utterance.rate = rate
        if let voiceIdentifier, let voice = AVSpeechSynthesisVoice(identifier: voiceIdentifier) {
            utterance.voice = voice
        }

        // A render that never reports back would strand the pass forever. At
        // ~190× realtime even a very long chunk is seconds of work, so a
        // generous cap costs nothing and removes the failure mode entirely.
        let watchdog = Task { [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(max(1, timeout) * 1_000_000_000))
            guard !Task.isCancelled else { return }
            Self.logger.notice("A silent render timed out; abandoning it.")
            self?.cancel()
        }
        defer { watchdog.cancel() }

        return await withCheckedContinuation { (cont: CheckedContinuation<TimeInterval?, Never>) in
            lock.lock()
            guard continuation == nil else {
                lock.unlock()
                Self.logger.error("A second silent render was requested while one was in flight.")
                cont.resume(returning: nil)
                return
            }
            continuation = cont
            seconds = 0
            inFlight = utterance
            lock.unlock()

            // Issued from the main thread, exactly like `SpeechEngine.speak`:
            // this is a different instance but the same framework, and the
            // caller may be on any executor.
            onMain { [weak self] in
                guard let self, self.isCurrent(utterance) else { return }
                self.synthesizer.write(utterance) { [weak self] buffer in
                    guard let self, let pcm = buffer as? AVAudioPCMBuffer else { return }
                    // Point 2: the trailing zero-frame buffer is punctuation,
                    // not sound.
                    guard pcm.frameLength > 0, pcm.format.sampleRate > 0 else { return }
                    let duration = Double(pcm.frameLength) / pcm.format.sampleRate
                    self.lock.lock()
                    if self.inFlight === utterance { self.seconds += duration }
                    self.lock.unlock()
                }
            }
        }
    }

    /// Stops whatever is in flight and resolves it as a failure. Safe to call
    /// when nothing is running, and safe to call twice.
    func cancel() {
        abandon()
    }

    private func abandon() {
        // Detached from the current render's identity on purpose: `complete`
        // clears `inFlight` first, so the `didCancel` this provokes is already
        // stale by the time it arrives and cannot resolve a *later* render.
        onMain { [weak self] in self?.synthesizer.stopSpeaking(at: .immediate) }
        complete(for: nil, measured: false)
    }

    private func isCurrent(_ utterance: AVSpeechUtterance) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return inFlight === utterance
    }

    /// Resolves the render. `utterance` nil means "whatever is in flight";
    /// otherwise the callback is ignored unless it belongs to the render that
    /// is actually being awaited.
    private func complete(for utterance: AVSpeechUtterance?, measured: Bool) {
        lock.lock()
        if let utterance, inFlight !== utterance {
            lock.unlock()
            return
        }
        let cont = continuation
        let total = seconds
        continuation = nil
        inFlight = nil
        lock.unlock()
        cont?.resume(returning: measured ? total : nil)
    }

    private func onMain(_ body: @escaping () -> Void) {
        if Thread.isMainThread { body() } else { DispatchQueue.main.async(execute: body) }
    }

    // MARK: - AVSpeechSynthesizerDelegate

    // Point 3: `didFinish` is the only reliable "that's all of it".
    func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didFinish utterance: AVSpeechUtterance) {
        complete(for: utterance, measured: true)
    }

    func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didCancel utterance: AVSpeechUtterance) {
        complete(for: utterance, measured: false)
    }
}
