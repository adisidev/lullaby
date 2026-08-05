import AVFoundation
import Foundation
import MediaPlayer
import NaturalLanguage
import Observation
import os
import SwiftData

#if os(iOS)
import UIKit
#endif

/// The heart of the app: turns a `BookContent` into a stream of
/// `AVSpeechUtterance`s and republishes the synthesizer's word-boundary
/// callbacks as a single global UTF-16 offset that the reader highlight,
/// RSVP view, ETA and progress persistence all read from.
@MainActor
@Observable
final class SpeechEngine: NSObject, AVSpeechSynthesizerDelegate {

    // MARK: - Published state

    private(set) var isLoaded = false
    private(set) var isPlaying = false
    private(set) var didFinishBook = false

    /// Global UTF-16 range of the word currently being spoken.
    private(set) var currentWordRange: NSRange?
    private(set) var currentWordIndex = 0
    private(set) var currentParagraphIndex = 0
    private(set) var currentChapterIndex: Int?
    /// Global UTF-16 offset of the playback head.
    private(set) var currentOffset = 0

    private(set) var progress: Double = 0
    private(set) var secondsRemaining: TimeInterval = 0
    /// The *measured* speaking rate in words per minute, or nil while the
    /// estimator is still running on the nominal seed. Stored rather than
    /// computed off the estimator so `@Observable` sees it change.
    private(set) var measuredWPM: Double?

    private(set) var speedMultiplier: Double = 1.0
    private(set) var voiceIdentifier: String?

    private(set) var totalWords = 0
    private(set) var totalLength = 0

    // MARK: - Content

    private(set) var content: BookContent?
    private(set) var wordIndex = WordIndex()
    private var nsText: NSString = ""
    private var sentences: [NSRange] = []
    private var chunks: [NSRange] = []

    // MARK: - Synthesis plumbing

    private let synthesizer = AVSpeechSynthesizer()
    private let estimator = TimeRemainingEstimator()
    /// The deterministic ETA (v1.5 §F): a silent render of the book itself,
    /// which is what the user sees. `estimator` still runs beside it — it is
    /// what `skipSeconds` and the per-voice calibration table are built on —
    /// but it no longer drives the visible number, and that is the whole point:
    /// the displayed figure changes when the voice, the speed or the book
    /// changes, or when exact data arrives, and at no other time.
    let durations = BookDurationModel()
    private let calibration: VoiceCalibrationStore
    /// Where listening time and words heard go (v1.4 §3). Injected the same
    /// way `calibration` is, and entirely passive: it never calls back into the
    /// engine and never touches the synthesizer.
    private let stats: StatsRecorder
    private let logger = Logger(subsystem: "zip.adi.hearsay", category: "SpeechEngine")

    private struct QueuedUtterance {
        let id: ObjectIdentifier
        /// Held strongly so `ObjectIdentifier` can't be recycled while queued.
        let utterance: AVSpeechUtterance
        /// Global UTF-16 range of the text this utterance speaks. `location` is
        /// what boundary callbacks are rebased on; `length` is what the stall
        /// watchdog prices the utterance with.
        let range: NSRange
        let generation: Int

        var base: Int { range.location }
    }

    private var queue: [QueuedUtterance] = []
    /// Bumped on every stop/reseek; callbacks from older generations are ignored.
    private var generation = 0
    private var nextChunkIndex = 0
    private var pendingPartialStart: Int?
    private let lookahead = 2

    /// Stall detection: see `checkForStall()`.
    private var lastActivityAt = Date.distantPast
    private var watchdogTask: Task<Void, Never>?
    /// The floor under the adaptive stall threshold; see `stallThreshold(...)`.
    static let baseStallThreshold: TimeInterval = 8

    /// D15: walks the highlight through the words of a coalesced boundary
    /// callback. See `startWordStepper(_:)`.
    private var stepperTask: Task<Void, Never>?

    // MARK: - Sleep timer (v1.5 §G1)

    /// What the timer is armed with; `.off` when it isn't. The rules live in
    /// `SleepTimer`; the engine owns the ticker and the `pause()` call because
    /// it owns `pause()`.
    private(set) var sleepTimerMode: SleepTimer.Mode = .off
    /// Seconds left on a clock timer, republished once a second so the menu can
    /// count down. `nil` for "end of chapter" and when nothing is armed.
    private(set) var sleepSecondsRemaining: TimeInterval?
    private var sleepTask: Task<Void, Never>?
    /// When playback last stopped, or nil while it is playing — the one input
    /// `SleepTimer.decide` needs beyond the clock.
    private var pausedSince: Date?

    private var book: Book?
    private var modelContext: ModelContext?
    private var lastPersist = Date.distantPast
    private var lastNowPlayingUpdate = Date.distantPast
    private var audioSessionActive = false

    /// Decoded once per book rather than rebuilt on every now-playing refresh.
    private var artwork: MPMediaItemArtwork?

    /// The `removeTarget` tokens for every handler this engine installed on the
    /// shared `MPRemoteCommandCenter`. The centre is a process-wide singleton
    /// and its handlers accumulate, so opening a second book without taking
    /// these off would run play/pause twice per press.
    private var remoteCommandTokens: [(command: MPRemoteCommand, token: Any)] = []

    /// Interruption / route-change / lifecycle observers, removed together.
    private var sessionObservers: [NSObjectProtocol] = []
    /// Set when an interruption arrived while playing, so `.ended` with
    /// `.shouldResume` knows there is something to resume.
    private var wasPlayingBeforeInterruption = false

    /// Persist the reading position at most this often while playing.
    private let persistInterval: TimeInterval = 5

    override convenience init() {
        self.init(calibration: VoiceCalibrationStore())
    }

    init(calibration: VoiceCalibrationStore, stats: StatsRecorder = .shared) {
        self.calibration = calibration
        self.stats = stats
        super.init()
        synthesizer.delegate = self
        // `secondsRemaining` is a stored published property, so a new exact
        // chapter has to push it rather than be pulled from.
        durations.onChange = { [weak self] in self?.refreshRemaining() }
    }

    // MARK: - Loading

    func load(content: BookContent,
              book: Book?,
              modelContext: ModelContext?,
              startOffset: Int,
              multiplier: Double,
              voiceIdentifier: String?) {
        stopSynthesizer()

        self.content = content
        self.book = book
        self.modelContext = modelContext
        self.nsText = content.fullText as NSString
        self.totalLength = nsText.length
        self.wordIndex = WordIndex(text: content.fullText)
        self.totalWords = wordIndex.count
        self.sentences = Tokenization.sentences(in: content.fullText)
        self.chunks = Tokenization.groupSentences(sentences)
        if chunks.isEmpty && totalLength > 0 {
            chunks = [NSRange(location: 0, length: totalLength)]
        }
        self.speedMultiplier = RateMapper.clampMultiplier(multiplier)
        // A voice that has been deleted (or that arrived with a synced
        // preference from another device) must not silently become "whatever
        // the system picks": the calibration would be filed under a voice
        // nobody can hear and the picker would show nothing selected.
        self.voiceIdentifier = resolvedVoiceIdentifier(voiceIdentifier)
        estimator.reset(multiplier: speedMultiplier)
        seedCalibration()
        // Everything the duration model needs is now settled: the text, the
        // chunking playback will actually speak, the voice, the rate, and the
        // per-voice seed that stands in until the first sample lands.
        durations.load(bookID: book?.id,
                       content: content,
                       wordIndex: wordIndex,
                       chunks: chunks,
                       voiceIdentifier: self.voiceIdentifier,
                       multiplier: speedMultiplier,
                       seedSecondsPerWord: estimator.secondsPerWord,
                       startOffset: startOffset)
        // A book whose saved position is the very last character was played to
        // its end. Reopening it must offer to start again rather than resume
        // on the final word (D10).
        didFinishBook = Self.isFinished(savedOffset: startOffset, totalLength: totalLength)

        // Decoded once: `updateNowPlaying` runs every couple of seconds for the
        // whole session and re-decoding a JPEG each time is pure waste.
        artwork = Self.makeArtwork(from: book?.coverData)

        stats.attach(context: modelContext)
        stats.beginBook(book, pageCount: content.pdfMap?.pages.count ?? 0)
        stats.setSpeed(wpm: RateMapper.wpm(for: speedMultiplier))

        configureAudioSession()
        configureRemoteCommands()
        observeSessionNotifications()

        isLoaded = true
        // A fresh book is not a paused one: the sleep timer's idle clock starts
        // from whatever happens next, not from the previous book's last pause.
        pausedSince = nil
        moveHead(to: startOffset)
        updateNowPlaying(force: true)
    }

    func unload() {
        pause()
        stats.flush()
        stats.endBook()
        stats.attach(context: nil)
        cancelWordStepper()
        // The timer dies with the reader (spec G1): nothing about it is
        // persisted, and an armed clock must not outlive the book it was set on.
        cancelSleepTimer()
        durations.unload()
        deactivateAudioSession()
        teardownRemoteCommands()
        stopObservingSessionNotifications()
        setIdleTimerDisabled(false)
        isLoaded = false
        content = nil
        book = nil
        modelContext = nil
        nsText = ""
        wordIndex = WordIndex()
        sentences = []
        chunks = []
        totalWords = 0
        totalLength = 0
        currentWordRange = nil
        artwork = nil
        didFinishBook = false
        MPNowPlayingInfoCenter.default().nowPlayingInfo = nil
        #if os(macOS)
        MPNowPlayingInfoCenter.default().playbackState = .stopped
        #endif
    }

    /// A saved offset sitting on the very last character means the book ran to
    /// its end last time (`finishBook` persists exactly that). Pure so the
    /// resolution can be tested without a synthesizer.
    static func isFinished(savedOffset: Int, totalLength: Int) -> Bool {
        totalLength > 0 && savedOffset >= totalLength - 1
    }

    // MARK: - Transport

    func togglePlayPause() {
        isPlaying ? pause() : play()
    }

    /// Starts (or restarts) playback.
    ///
    /// Two guards sit in front of the restart, and neither belongs to the
    /// internal callers:
    ///
    /// - **D13** — asking to play from inside the word already being spoken is
    ///   not a request to say it again. Double-tapping a word, or tapping the
    ///   one the head is on, used to stutter: `stopSynthesizer` + a fresh
    ///   utterance for the same word.
    /// - **D10** — a book that ran to its end resumes from the *start*. Its head
    ///   is parked on the last word, so "play" there would re-speak that word
    ///   and stop again.
    ///
    /// `setSpeed`, `setVoice` and the stall watchdog need the restart to happen
    /// unconditionally, so they call `restart(at:)` directly.
    func play(from offset: Int? = nil) {
        if isPlaying, let offset, let word = currentWordRange, word.length > 0,
           offset >= word.location, offset < word.upperBoundExclusive {
            return
        }
        if didFinishBook, offset == nil {
            restart(at: 0)
            return
        }
        restart(at: offset)
    }

    private func restart(at offset: Int?) {
        guard isLoaded, totalLength > 0, !chunks.isEmpty else { return }
        let requested = offset ?? currentOffset
        let start = wordIndex.wordStart(atOrBefore: clampOffset(requested))

        stopSynthesizer()
        didFinishBook = false
        moveHead(to: start, notifyEstimator: false)
        estimator.breakSampleChain()

        nextChunkIndex = chunkIndex(containing: start)
        pendingPartialStart = start
        isPlaying = true
        pausedSince = nil
        // "End of chapter" means the chapter you are listening to. Starting
        // somewhere else — a seek while playing, a jump, a restart — re-aims it
        // rather than firing it the moment the head lands.
        rearmEndOfChapter()
        activateAudioSession()

        fillQueue()
        if queue.isEmpty {
            isPlaying = false
            deactivateAudioSession()
        } else {
            startWatchdog()
        }
        setIdleTimerDisabled(isPlaying)
        updateNowPlaying(force: true)
    }

    func pause() {
        // Whatever the estimator learned during this stretch of playback is
        // worth keeping for this voice (v1.3 §5).
        saveCalibration()
        // Pausing ends the listening stretch and is one of the three moments
        // the recorder is allowed to write (v1.4 §3).
        stats.flush()
        // Pausing by hand does *not* disarm the sleep timer — not interacting
        // is exactly the state it exists for — but the clock starts on how long
        // it may sit idle before being thrown away (`SleepTimer.abandonedAfter`).
        if pausedSince == nil { pausedSince = Date() }
        guard isPlaying else {
            persist(force: true)
            setIdleTimerDisabled(false)
            return
        }
        isPlaying = false
        stopWatchdog()
        stopSynthesizer()
        persist(force: true)
        deactivateAudioSession()
        setIdleTimerDisabled(false)
        updateNowPlaying(force: true)
    }

    /// Moves the head one sentence forward/back. Restarts playback there if
    /// currently playing.
    ///
    /// All three `skip*` methods clamp silently at both ends of the book: no
    /// wrap-around, no crash, and no state change worth undoing when the user
    /// holds the key down at the last paragraph.
    func skipSentence(_ delta: Int) {
        guard isLoaded, !sentences.isEmpty else { return }
        let current = sentenceIndex(containing: currentOffset)
        let target = min(max(0, current + delta), sentences.count - 1)
        seek(toOffset: sentences[target].location)
    }

    /// Same shape as `skipSentence`, over `content.paragraphs`.
    func skipParagraph(_ delta: Int) {
        guard isLoaded, let content, !content.paragraphs.isEmpty else { return }
        let current = content.paragraphIndex(for: currentOffset)
        let target = min(max(0, current + delta), content.paragraphs.count - 1)
        seek(toOffset: content.paragraphs[target].location)
    }

    func skipChapter(_ delta: Int) {
        guard isLoaded, let content, !content.chapters.isEmpty else { return }
        let current = content.chapterIndex(for: currentOffset) ?? 0
        let target = min(max(0, current + delta), content.chapters.count - 1)
        seek(toOffset: content.chapters[target].location)
    }

    /// Seconds → words through the live seconds-per-word estimate, then a seek
    /// by word index. There is no audio timeline to scrub, so "15 seconds" can
    /// only ever mean "however many words the current speaking rate covers in
    /// 15 seconds"; using the calibrated estimate makes it track the real rate
    /// rather than the nominal one. Clamps at both ends of the book.
    func skipSeconds(_ seconds: Double) {
        guard isLoaded, totalWords > 0, seconds.isFinite else { return }
        let secondsPerWord = max(0.0001, estimator.secondsPerWord)
        let words = Int((seconds / secondsPerWord).rounded())
        guard words != 0 else { return }
        let target = min(max(0, currentWordIndex + words), totalWords - 1)
        guard let range = wordIndex.range(at: target) else { return }
        seek(toOffset: range.location)
    }

    /// Moves the head `delta` words, straight off the word index the engine
    /// already keeps. Same silent clamping at both ends as the other skips.
    func skipWord(_ delta: Int) {
        guard isLoaded, totalWords > 0, delta != 0 else { return }
        let target = min(max(0, currentWordIndex + delta), totalWords - 1)
        guard let range = wordIndex.range(at: target) else { return }
        seek(toOffset: range.location)
    }

    /// `gg` — the very first word.
    func jumpToBookStart() {
        guard isLoaded else { return }
        seek(toOffset: 0)
    }

    /// `G` — the last word. Goes through `seek(fraction:)`, which clamps into
    /// the text and snaps back to a word start.
    func jumpToBookEnd() {
        guard isLoaded else { return }
        seek(fraction: 1)
    }

    /// `0` — the first word of the paragraph the head is in.
    func jumpToParagraphStart() {
        guard isLoaded, let content, !content.paragraphs.isEmpty else { return }
        let paragraph = content.paragraphs[content.paragraphIndex(for: currentOffset)]
        seek(toOffset: paragraph.location)
    }

    /// `$` — the *start of the last word* of the current paragraph, not the
    /// character after it: the head always sits on a word, and seeking to a
    /// paragraph's exclusive end would snap into the next one.
    func jumpToParagraphEnd() {
        guard isLoaded, let content, !content.paragraphs.isEmpty, totalLength > 0 else { return }
        let paragraph = content.paragraphs[content.paragraphIndex(for: currentOffset)]
        let last = min(max(paragraph.location, paragraph.range.upperBoundExclusive - 1), totalLength - 1)
        seek(toOffset: wordIndex.wordStart(atOrBefore: last))
    }

    /// The estimator's current calibration, exposed for `skipSeconds` callers
    /// and tests.
    var secondsPerWord: Double { estimator.secondsPerWord }

    /// Listening time for the entire document at the current voice and speed —
    /// the speed row's readout (v1.4 §2), now deterministic (v1.5 §F).
    ///
    /// The duration model owns this from the moment a book is loaded: even
    /// before its first sample lands it is pricing the book from the per-voice
    /// calibration seed, so there is no window in which the live estimator has
    /// to stand in.
    var wholeBookSeconds: TimeInterval {
        let modelled = durations.totalSeconds
        guard modelled > 0 else { return Double(totalWords) * estimator.secondsPerWord }
        return modelled
    }

    /// True once every segment of the book has been rendered: the figure above
    /// is then measured rather than estimated, and never moves again. The UI
    /// drops its "≈" on the strength of it.
    var isWholeBookDurationExact: Bool { durations.confidence == .exact }

    /// Foreground/background, straight through to the exact pass (spec F6).
    func setActive(_ active: Bool) {
        durations.setActive(active)
    }

    /// True once the estimate comes from measurement (live or restored for
    /// this voice) rather than from the nominal seed.
    var isRateCalibrated: Bool { estimator.isCalibrated }

    /// How many indexed words fall inside `range` — what the chapter browser
    /// needs to price a chapter in minutes, taken from the word index the
    /// engine already built rather than by re-tokenizing the text.
    func wordCount(in range: NSRange) -> Int {
        guard totalWords > 0, range.length > 0, totalLength > 0 else { return 0 }
        let start = wordIndex.index(forOffset: max(0, range.location))
        let lastOffset = min(max(0, range.upperBoundExclusive - 1), totalLength - 1)
        guard lastOffset >= range.location else { return 0 }
        let end = wordIndex.index(forOffset: lastOffset)
        return max(0, end - start + 1)
    }

    /// Estimated listening time for `range` at the current (calibrated) pace.
    func estimatedSeconds(for range: NSRange) -> TimeInterval {
        Double(wordCount(in: range)) * estimator.secondsPerWord
    }

    /// Listening time for one chapter from the duration model — exact once that
    /// chapter has been rendered. `nil` when there is nothing measured or
    /// estimated for it, and the caller prices it the old way.
    func chapterSeconds(_ index: Int) -> TimeInterval? {
        durations.chapter(index)?.seconds
    }

    func jumpToChapter(_ chapter: Chapter) {
        seek(toOffset: chapter.location)
    }

    func seek(fraction: Double) {
        guard totalLength > 0 else { return }
        let clamped = min(max(0, fraction), 1)
        seek(toOffset: Int(clamped * Double(totalLength)))
    }

    func seek(toOffset offset: Int) {
        guard isLoaded else { return }
        let snapped = wordIndex.wordStart(atOrBefore: clampOffset(offset))
        if isPlaying {
            play(from: snapped)
        } else {
            stopSynthesizer()
            estimator.breakSampleChain()
            moveHead(to: snapped, notifyEstimator: false)
            // Moving the head off the end of a finished book is a decision
            // about where to resume, and it has to beat the restart-from-zero
            // rule in `play(from:)` (D10). Landing on the *last word* — which
            // is where `finishBook` parks — leaves the flag alone: the book is
            // still finished and the button still says so.
            if didFinishBook, currentWordIndex < max(0, totalWords - 1) {
                didFinishBook = false
            }
            rearmEndOfChapter()
            persist(force: true)
            updateNowPlaying(force: true)
        }
    }

    /// Speed changes cannot take effect mid-utterance, so playback restarts
    /// from the current word at the new rate.
    ///
    /// The restart is the expensive part — the whole queue is torn down and
    /// respoken — so two things short-circuit it (D14). An unchanged multiplier
    /// does nothing at all, and a multiplier that maps to the *same*
    /// `AVSpeechUtterance.rate` (the curve is quantised in `Float`) updates the
    /// estimator and the labels but leaves the audio alone: it would have
    /// restarted at exactly the rate already playing. Mid-utterance rate
    /// mutation is not attempted; AVSpeech cannot do it.
    func setSpeed(_ multiplier: Double) {
        let clamped = RateMapper.clampMultiplier(multiplier)
        guard abs(clamped - speedMultiplier) > 0.0001 else { return }
        let rateUnchanged = RateMapper.rate(for: clamped) == RateMapper.rate(for: speedMultiplier)
        estimator.setMultiplier(clamped)
        speedMultiplier = clamped
        stats.setSpeed(wpm: RateMapper.wpm(for: clamped))
        // Another rate bucket is another set of measurements: the model looks
        // for a cached one, and re-prices this voice's existing numbers by a
        // measured ratio if there isn't one. It never scales one voice's
        // seconds onto another's.
        durations.setMultiplier(clamped, seedSecondsPerWord: estimator.secondsPerWord)
        refreshRemaining()
        if isPlaying && !rateUnchanged {
            restart(at: currentWordRange?.location ?? currentOffset)
        } else {
            updateNowPlaying(force: true)
        }
    }

    /// Swapping voices swaps calibrations too: what the estimator has learned
    /// belongs to the *outgoing* voice, and the incoming one gets whatever was
    /// measured for it last time (v1.3 §5).
    func setVoice(_ identifier: String?) {
        let resolved = resolvedVoiceIdentifier(identifier)
        guard resolved != voiceIdentifier else { return }
        saveCalibration()
        voiceIdentifier = resolved
        estimator.reset(multiplier: speedMultiplier)
        seedCalibration()
        durations.setVoice(resolved, seedSecondsPerWord: estimator.secondsPerWord)
        refreshRemaining()
        if isPlaying {
            restart(at: currentWordRange?.location ?? currentOffset)
        }
    }

    /// Called on the main actor when the requested voice turns out not to be
    /// installed, so the owner of the preference (`AppState`) can drop it too.
    /// Without this the engine falls back to the system voice while the picker
    /// still shows the missing one and the calibration is filed under its key —
    /// three components disagreeing about which voice is speaking (D12).
    var onVoiceUnavailable: ((String) -> Void)?

    /// `nil` (meaning "the system voice") for anything that isn't installed.
    private func resolvedVoiceIdentifier(_ identifier: String?) -> String? {
        guard let identifier, !identifier.isEmpty else { return nil }
        if AVSpeechSynthesisVoice(identifier: identifier) != nil { return identifier }
        logger.notice("Voice \(identifier, privacy: .public) is not installed; falling back to the system voice.")
        onVoiceUnavailable?(identifier)
        return nil
    }

    // MARK: - Per-voice calibration

    /// Starts the estimator from this voice's remembered pace, so the ETA and
    /// the "actual" label are honest before a single word is spoken.
    private func seedCalibration() {
        guard let stored = calibration.secondsPerWord(voice: voiceIdentifier,
                                                      multiplier: speedMultiplier) else { return }
        estimator.adopt(secondsPerWord: stored)
    }

    private func saveCalibration() {
        guard estimator.isCalibrated else { return }
        calibration.record(secondsPerWord: estimator.secondsPerWord,
                           multiplier: speedMultiplier,
                           voice: voiceIdentifier)
    }

    // MARK: - Sleep timer (v1.5 §G1)

    var isSleepTimerArmed: Bool { sleepTimerMode.isArmed }

    /// Arms (or re-arms) the timer. Nothing here is persisted: the timer dies
    /// with the reader.
    func armSleepTimer(_ option: SleepTimer.Option) {
        switch option {
        case .minutes(let minutes):
            sleepTimerMode = .clock(fireAt: Date().addingTimeInterval(Double(minutes) * 60))
        case .endOfChapter:
            sleepTimerMode = .endOfChapter(chapter: currentChapterIndex)
        }
        // Arming restarts the idle clock: a timer set now has not been
        // abandoned, however long the book had been sitting paused before.
        pausedSince = isPlaying ? nil : Date()
        sleepSecondsRemaining = SleepTimer.remaining(mode: sleepTimerMode, now: Date())
        startSleepTicker()
    }

    func cancelSleepTimer() {
        sleepTimerMode = .off
        sleepSecondsRemaining = nil
        sleepTask?.cancel()
        sleepTask = nil
    }

    /// One second is plenty: the menu counts down in seconds and the timer's
    /// precision is measured in minutes.
    private func startSleepTicker() {
        sleepTask?.cancel()
        sleepTask = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 1_000_000_000)
                guard !Task.isCancelled, let self, self.sleepTimerMode.isArmed else { return }
                self.tickSleepTimer()
            }
        }
    }

    private func tickSleepTimer() {
        switch SleepTimer.decide(mode: sleepTimerMode,
                                 now: Date(),
                                 isPlaying: isPlaying,
                                 pausedSince: pausedSince) {
        case .wait:
            sleepSecondsRemaining = SleepTimer.remaining(mode: sleepTimerMode, now: Date())
        case .fire:
            fireSleepTimer()
        case .cancel:
            cancelSleepTimer()
        }
    }

    /// Pauses, exactly as the play button would. Deliberately not `unload()`:
    /// the reader is still open and the book is still where it was.
    private func fireSleepTimer() {
        cancelSleepTimer()
        if isPlaying { pause() }
    }

    /// Called from real word boundaries only — an interpolated step is not
    /// evidence that anything was spoken, and a seek is the user choosing a
    /// chapter rather than leaving one.
    private func checkSleepChapterBoundary() {
        guard SleepTimer.crossedChapter(mode: sleepTimerMode, currentChapter: currentChapterIndex) else { return }
        cancelSleepTimer()
        // Never stop the synthesizer from inside its own delegate stack — the
        // same rule the queue refill follows. One runloop hop later the word
        // that crossed the boundary is still the one being spoken.
        DispatchQueue.main.async { [weak self] in
            guard let self, self.isPlaying else { return }
            self.pause()
        }
    }

    /// Points an armed "end of chapter" timer at whatever chapter the head is
    /// in now. A no-op for every other mode.
    private func rearmEndOfChapter() {
        guard case .endOfChapter = sleepTimerMode else { return }
        sleepTimerMode = .endOfChapter(chapter: currentChapterIndex)
    }

    // MARK: - Lookups used by the UI

    func word(at index: Int) -> String {
        wordIndex.text(nsText, at: index)
    }

    var currentWordText: String {
        if let range = currentWordRange,
           range.location >= 0,
           range.upperBoundExclusive <= nsText.length {
            return nsText.substring(with: range)
        }
        return word(at: currentWordIndex)
    }

    /// Highlight range expressed relative to the paragraph that contains it,
    /// so only that one paragraph has to build an `AttributedString`.
    func highlightRange(inParagraph paragraph: Paragraph) -> NSRange? {
        guard let range = currentWordRange else { return nil }
        guard range.location >= paragraph.location,
              range.upperBoundExclusive <= paragraph.range.upperBoundExclusive else { return nil }
        return NSRange(location: range.location - paragraph.location, length: range.length)
    }

    var currentChapterTitle: String? {
        guard let content, let index = content.chapterIndex(for: currentOffset),
              content.chapters.indices.contains(index) else { return nil }
        return content.chapters[index].title
    }

    // MARK: - Head movement

    private func clampOffset(_ offset: Int) -> Int {
        min(max(0, offset), max(0, totalLength - 1))
    }

    private func moveHead(to offset: Int, notifyEstimator: Bool = false) {
        let clamped = clampOffset(offset)
        currentOffset = clamped
        currentWordIndex = wordIndex.index(forOffset: clamped)
        currentWordRange = wordIndex.range(at: currentWordIndex)
        currentParagraphIndex = content?.paragraphIndex(for: clamped) ?? 0
        currentChapterIndex = content?.chapterIndex(for: clamped)
        progress = totalLength > 0 ? Double(clamped) / Double(totalLength) : 0
        if notifyEstimator { estimator.noteWordBoundary() }
        refreshRemaining()
    }

    /// The visible "time left".
    ///
    /// It comes from the duration model, not from the live estimator — that
    /// swap is the entire point of v1.5 §F. The estimator's EWMA re-answered
    /// the question every couple of seconds and the number wandered for the
    /// whole session; the model answers it once per voice/speed/book and then
    /// only improves it with exact measurements, always rounded up to the
    /// minute. The estimator is only fallen back on when there is no model
    /// (an empty book, or a unit test that loaded no content).
    private func refreshRemaining() {
        durations.noteHead(offset: currentOffset)
        if let modelled = durations.remaining(currentWordIndex: currentWordIndex) {
            secondsRemaining = modelled
        } else {
            secondsRemaining = estimator.remaining(totalWords: totalWords, currentWordIndex: currentWordIndex)
        }
        measuredWPM = estimator.isCalibrated ? 60.0 / max(0.0001, estimator.secondsPerWord) : nil
    }

    private func chunkIndex(containing offset: Int) -> Int {
        guard !chunks.isEmpty else { return 0 }
        if offset <= chunks[0].location { return 0 }
        var low = 0
        var high = chunks.count - 1
        while low < high {
            let mid = (low + high + 1) / 2
            if chunks[mid].location <= offset { low = mid } else { high = mid - 1 }
        }
        return low
    }

    private func sentenceIndex(containing offset: Int) -> Int {
        guard !sentences.isEmpty else { return 0 }
        if offset <= sentences[0].location { return 0 }
        var low = 0
        var high = sentences.count - 1
        while low < high {
            let mid = (low + high + 1) / 2
            if sentences[mid].location <= offset { low = mid } else { high = mid - 1 }
        }
        return low
    }

    // MARK: - Queueing

    private func stopSynthesizer() {
        // A stop is always a seek, a pause or a reload: whatever comes next is
        // not a continuation of the stretch just interrupted.
        stats.noteDiscontinuity()
        cancelWordStepper()
        generation &+= 1
        queue.removeAll()
        pendingPartialStart = nil
        if synthesizer.isSpeaking || synthesizer.isPaused {
            synthesizer.stopSpeaking(at: .immediate)
        }
    }

    /// Keeps at most `lookahead` utterances in flight so a stop/reseek is
    /// cheap and rate changes take effect within a sentence or two.
    private func fillQueue() {
        while queue.count < lookahead {
            if !enqueueNextChunk() { break }
        }
    }

    @discardableResult
    private func enqueueNextChunk() -> Bool {
        while nextChunkIndex < chunks.count {
            var range = chunks[nextChunkIndex]
            nextChunkIndex += 1

            if let start = pendingPartialStart {
                pendingPartialStart = nil
                let end = range.upperBoundExclusive
                if start > range.location && start < end {
                    range = NSRange(location: start, length: end - start)
                }
            }
            guard range.location >= 0, range.upperBoundExclusive <= nsText.length, range.length > 0 else { continue }

            let text = nsText.substring(with: range)
            guard !text.isBlank else { continue }

            let utterance = AVSpeechUtterance(string: text)
            utterance.rate = RateMapper.rate(for: speedMultiplier)
            if let voiceIdentifier, let voice = AVSpeechSynthesisVoice(identifier: voiceIdentifier) {
                utterance.voice = voice
            }
            queue.append(QueuedUtterance(id: ObjectIdentifier(utterance),
                                         utterance: utterance,
                                         range: range,
                                         generation: generation))
            synthesizer.speak(utterance)
            return true
        }
        return false
    }

    // MARK: - Delegate callbacks (arrive off the main actor on some OS versions)

    /// Every one of these captures the *utterance object* rather than an
    /// `ObjectIdentifier` computed here, and derives the identifier on the main
    /// actor (D11). An identifier is a bare heap address: if the synthesizer
    /// released the utterance between the callback and the hop, the allocator
    /// could hand that address to a new utterance and the queue lookup would
    /// match the wrong entry. Capturing the object keeps it alive across the
    /// hop, so the address it is compared against is still its own.
    nonisolated func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer,
                                       willSpeakRangeOfSpeechString characterRange: NSRange,
                                       utterance: AVSpeechUtterance) {
        hopToMain { engine in
            engine.handleWordBoundary(id: ObjectIdentifier(utterance), range: characterRange)
        }
    }

    nonisolated func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer,
                                       didStart utterance: AVSpeechUtterance) {
        // Proof of life in its own right: a long sentence at a slow rate can
        // start speaking and not report a boundary for longer than the base
        // stall threshold (D9).
        hopToMain { engine in
            engine.handleUtteranceStarted(id: ObjectIdentifier(utterance))
        }
    }

    nonisolated func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer,
                                       didFinish utterance: AVSpeechUtterance) {
        hopToMain { engine in
            engine.handleUtteranceFinished(id: ObjectIdentifier(utterance))
        }
    }

    nonisolated func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer,
                                       didCancel utterance: AVSpeechUtterance) {
        // Cancellation is always self-inflicted (stop/reseek); the generation
        // counter has already invalidated the queue.
    }

    private nonisolated func hopToMain(_ body: @escaping @MainActor (SpeechEngine) -> Void) {
        if Thread.isMainThread {
            MainActor.assumeIsolated { body(self) }
        } else {
            DispatchQueue.main.async {
                MainActor.assumeIsolated { body(self) }
            }
        }
    }

    private func handleWordBoundary(id: ObjectIdentifier, range: NSRange) {
        guard let entry = queue.first(where: { $0.id == id }), entry.generation == generation else { return }
        let global = NSRange(location: entry.base + range.location, length: range.length)
        guard global.location >= 0, global.location < nsText.length else { return }

        // A real callback always wins over whatever the stepper was still
        // walking through.
        cancelWordStepper()

        let previousWord = currentWordIndex
        currentOffset = global.location
        currentWordIndex = wordIndex.index(forOffset: global.location)

        // The synthesizer's reported range is not always one word: at high
        // rates it coalesces callbacks into phrase- or sentence-sized ranges,
        // and some voices report coarse ranges outright. The highlight (and
        // RSVP) must never balloon to a whole sentence, so clamp the published
        // range to the word at the callback's start — our own word index is
        // the authority on where that word ends.
        var display = NSRange(location: global.location,
                              length: min(global.length, nsText.length - global.location))
        if let word = wordIndex.range(at: currentWordIndex),
           display.location < word.upperBoundExclusive,
           display.upperBoundExclusive > word.upperBoundExclusive {
            display.length = word.upperBoundExclusive - display.location
        }
        currentWordRange = display
        currentParagraphIndex = content?.paragraphIndex(for: global.location) ?? 0
        currentChapterIndex = content?.chapterIndex(for: global.location)
        progress = totalLength > 0 ? Double(global.location) / Double(totalLength) : 0

        let advanced = max(1, currentWordIndex - previousWord)
        estimator.noteWordBoundary(wordsAdvanced: advanced)
        stats.noteWordBoundary(wordsAdvanced: advanced, at: Date())
        refreshRemaining()
        noteProgressActivity()
        // The only place an "end of chapter" timer can fire: a word that was
        // actually spoken, in a chapter that isn't the one it was armed in.
        checkSleepChapterBoundary()

        // The published range above is the *first* word of the callback. If the
        // callback covered more than one, walk the rest of them out over the
        // interval before the next callback is due (D15) — otherwise RSVP shows
        // one word per phrase at exactly the speeds RSVP exists for.
        if isPlaying, let plan = stepperPlan(for: global) {
            startWordStepper(plan)
        }

        persist(force: false)
        updateNowPlaying(force: false)
    }

    // MARK: - Coalesced boundary callbacks (D15)

    /// The words a coalesced callback covered beyond its first, and how fast to
    /// step through them.
    private func stepperPlan(for global: NSRange) -> CoalescedWordStepper.Plan? {
        guard global.length > 0, totalWords > 0, nsText.length > 0 else { return nil }
        let lastOffset = min(global.upperBoundExclusive - 1, nsText.length - 1)
        guard lastOffset > global.location else { return nil }
        return CoalescedWordStepper.plan(firstWordIndex: currentWordIndex,
                                         lastWordIndex: wordIndex.index(forOffset: lastOffset),
                                         secondsPerWord: estimator.secondsPerWord)
    }

    private func startWordStepper(_ plan: CoalescedWordStepper.Plan) {
        cancelWordStepper()
        let expected = generation
        let delay = UInt64(plan.interval * 1_000_000_000)
        stepperTask = Task { @MainActor [weak self] in
            for index in plan.wordIndices {
                try? await Task.sleep(nanoseconds: delay)
                guard !Task.isCancelled, let self,
                      self.isPlaying, self.generation == expected else { return }
                self.publishSteppedWord(index)
            }
        }
    }

    private func cancelWordStepper() {
        stepperTask?.cancel()
        stepperTask = nil
    }

    /// Publishes one interpolated word. Deliberately silent towards the
    /// estimator, the recorder and the watchdog: the real callback already
    /// credited every word of its range, and an interpolation is not evidence
    /// that the synthesizer is alive.
    private func publishSteppedWord(_ index: Int) {
        guard let range = wordIndex.range(at: index),
              range.location >= 0, range.upperBoundExclusive <= nsText.length else { return }
        currentWordIndex = index
        currentWordRange = range
        currentOffset = range.location
        currentParagraphIndex = content?.paragraphIndex(for: range.location) ?? 0
        currentChapterIndex = content?.chapterIndex(for: range.location)
        progress = totalLength > 0 ? Double(range.location) / Double(totalLength) : 0
        refreshRemaining()
    }

    // MARK: - Stall watchdog

    /// Last instant the synthesizer proved it was alive (a word boundary or a
    /// finished utterance).
    private func noteProgressActivity() {
        lastActivityAt = Date()
    }

    private func startWatchdog() {
        stopWatchdog()
        lastActivityAt = Date()
        watchdogTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 2_000_000_000)
                guard let self, !Task.isCancelled else { return }
                self.checkForStall()
            }
        }
    }

    private func stopWatchdog() {
        watchdogTask?.cancel()
        watchdogTask = nil
    }

    /// How long silence has to last before it counts as a stall.
    ///
    /// A fixed eight seconds was wrong in both directions. Some voices report
    /// one boundary per *sentence*, and at the bottom of the speed slider
    /// (95 wpm) a long sentence takes far longer than eight seconds to say — so
    /// the watchdog restarted healthy playback, which produced another long
    /// sentence, which stalled again: a livelock that repeated the same
    /// sentence forever. Pricing the utterance in front of us at the measured
    /// rate and doubling it makes the threshold track the thing it is watching.
    static func stallThreshold(chunkWords: Int, secondsPerWord: Double) -> TimeInterval {
        guard secondsPerWord.isFinite, secondsPerWord > 0, chunkWords > 0 else {
            return baseStallThreshold
        }
        return max(baseStallThreshold, 2 * Double(chunkWords) * secondsPerWord)
    }

    /// The threshold for whatever is at the head of the queue right now.
    private var currentStallThreshold: TimeInterval {
        guard let entry = queue.first else { return Self.baseStallThreshold }
        return Self.stallThreshold(chunkWords: wordCount(in: entry.range),
                                   secondsPerWord: estimator.secondsPerWord)
    }

    /// Belt and braces behind the async-refill fix: if the synthesizer still
    /// manages to go quiet while we believe it is playing (no word boundary and
    /// no finished utterance for `currentStallThreshold`), restart from the
    /// current word rather than sitting frozen until the user pauses and plays.
    ///
    /// The first question is the one the old version never asked: *is the
    /// synthesizer still speaking?* If it is, there is no stall, however sparse
    /// the callbacks are — and restarting would cut off audio that is playing
    /// perfectly well.
    private func checkForStall() {
        guard isPlaying, !queue.isEmpty else { return }
        guard !synthesizer.isSpeaking else {
            noteProgressActivity()
            return
        }
        let threshold = currentStallThreshold
        guard Date().timeIntervalSince(lastActivityAt) > threshold else { return }
        logger.warning("Playback stalled (no synthesizer activity for \(Int(threshold)) s); restarting from the current word.")
        restart(at: currentWordRange?.location ?? currentOffset)
    }

    private func handleUtteranceStarted(id: ObjectIdentifier) {
        guard let entry = queue.first(where: { $0.id == id }), entry.generation == generation else { return }
        noteProgressActivity()
    }

    private func handleUtteranceFinished(id: ObjectIdentifier) {
        guard let index = queue.firstIndex(where: { $0.id == id }) else { return }
        let entry = queue.remove(at: index)
        guard entry.generation == generation else { return }
        persist(force: true)
        noteProgressActivity()
        guard isPlaying else { return }
        // Never call `speak()` synchronously from inside the delegate's
        // `didFinish` stack: on macOS the callbacks arrive on the main thread,
        // and the synthesizer intermittently *drops* an utterance queued from
        // within its own callback — playback then stalls at a sentence end
        // until the user pauses and plays. Refill strictly after the delegate
        // returns.
        let expected = generation
        DispatchQueue.main.async { [weak self] in
            guard let self, self.isPlaying, self.generation == expected else { return }
            self.fillQueue()
            if self.queue.isEmpty {
                self.finishBook()
            }
        }
    }

    /// Reaching the end under the synthesizer's own steam. Deliberately the
    /// *only* thing that counts as finishing a book for the statistics: driving
    /// `progress` to 1.0 with `G` or the scrubber isn't listening to it.
    private func finishBook() {
        isPlaying = false
        pausedSince = Date()
        stopWatchdog()
        cancelWordStepper()
        stats.noteBookFinished(at: Date())
        didFinishBook = true
        moveHead(to: max(0, totalLength - 1))
        progress = 1
        secondsRemaining = 0
        persist(force: true)
        deactivateAudioSession()
        setIdleTimerDisabled(false)
        updateNowPlaying(force: true)
    }

    // MARK: - Persistence

    private func persist(force: Bool) {
        guard let book else { return }
        let now = Date()
        guard force || now.timeIntervalSince(lastPersist) >= persistInterval else { return }
        lastPersist = now
        book.currentOffset = currentOffset
        book.lastReadAt = now
        if book.totalLength != totalLength { book.totalLength = totalLength }
        if book.totalWords != totalWords { book.totalWords = totalWords }
        guard force, let modelContext else { return }
        do {
            try modelContext.save()
        } catch {
            // Losing a reading position is not worth interrupting playback
            // for, but it must not vanish silently either.
            logger.error("Couldn't persist reading position: \(error.localizedDescription, privacy: .public)")
        }
    }

    // MARK: - Audio session, interruptions and route changes (iOS)

    private func configureAudioSession() {
        #if os(iOS)
        let session = AVAudioSession.sharedInstance()
        do {
            try session.setCategory(.playback, mode: .spokenAudio, options: [])
        } catch {
            logger.error("Couldn't configure the audio session: \(error.localizedDescription, privacy: .public)")
        }
        #endif
    }

    private func activateAudioSession() {
        #if os(iOS)
        guard !audioSessionActive else { return }
        do {
            try AVAudioSession.sharedInstance().setActive(true)
        } catch {
            // Playback usually still works; background audio may not.
            logger.error("Couldn't activate the audio session: \(error.localizedDescription, privacy: .public)")
        }
        audioSessionActive = true
        #endif
    }

    private func deactivateAudioSession() {
        #if os(iOS)
        guard audioSessionActive else { return }
        do {
            try AVAudioSession.sharedInstance().setActive(false, options: [.notifyOthersOnDeactivation])
        } catch {
            logger.error("Couldn't deactivate the audio session: \(error.localizedDescription, privacy: .public)")
        }
        audioSessionActive = false
        #endif
    }

    /// Interruptions (D1), route changes (D2) and the app going to the
    /// background (D3). Registered per loaded book and torn down in `unload`.
    private func observeSessionNotifications() {
        stopObservingSessionNotifications()
        #if os(iOS)
        let center = NotificationCenter.default
        sessionObservers.append(
            center.addObserver(forName: AVAudioSession.interruptionNotification,
                               object: AVAudioSession.sharedInstance(),
                               queue: .main) { [weak self] note in
                MainActor.assumeIsolated { self?.handleInterruption(note) }
            })
        sessionObservers.append(
            center.addObserver(forName: AVAudioSession.routeChangeNotification,
                               object: AVAudioSession.sharedInstance(),
                               queue: .main) { [weak self] note in
                MainActor.assumeIsolated { self?.handleRouteChange(note) }
            })
        // The idle timer is only meaningful in the foreground, and UIKit
        // resets it across a background round trip; re-assert it on the way
        // back in rather than leaving the screen free to lock mid-sentence.
        sessionObservers.append(
            center.addObserver(forName: UIApplication.didEnterBackgroundNotification,
                               object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.setIdleTimerDisabled(false) }
            })
        sessionObservers.append(
            center.addObserver(forName: UIApplication.willEnterForegroundNotification,
                               object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.setIdleTimerDisabled(self?.isPlaying == true) }
            })
        #endif
    }

    private func stopObservingSessionNotifications() {
        for observer in sessionObservers {
            NotificationCenter.default.removeObserver(observer)
        }
        sessionObservers.removeAll()
    }

    #if os(iOS)
    /// A phone call, Siri, an alarm. The system has already silenced us; the
    /// engine has to agree, or the stall watchdog spends the call trying to
    /// restart speech that the audio session will not play (D1).
    private func handleInterruption(_ note: Notification) {
        guard let raw = note.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt,
              let type = AVAudioSession.InterruptionType(rawValue: raw) else { return }
        switch type {
        case .began:
            wasPlayingBeforeInterruption = isPlaying
            // `pause()` stops the watchdog and deactivates the session, which
            // is exactly what an interruption calls for.
            if isPlaying { pause() }
        case .ended:
            guard wasPlayingBeforeInterruption else { return }
            wasPlayingBeforeInterruption = false
            let options = (note.userInfo?[AVAudioSessionInterruptionOptionKey] as? UInt)
                .map(AVAudioSession.InterruptionOptions.init(rawValue:)) ?? []
            // Only resume when the system says the interruption was transient.
            // A call the user answered and is still on must not start reading
            // into their ear.
            guard options.contains(.shouldResume) else { return }
            restart(at: currentWordRange?.location ?? currentOffset)
        @unknown default:
            break
        }
    }

    /// Headphones pulled out, or a Bluetooth device walking out of range. The
    /// book must not carry on out loud on the speaker (D2) — the same contract
    /// every other audio app on the system honours.
    private func handleRouteChange(_ note: Notification) {
        guard let raw = note.userInfo?[AVAudioSessionRouteChangeReasonKey] as? UInt,
              let reason = AVAudioSession.RouteChangeReason(rawValue: raw) else { return }
        guard reason == .oldDeviceUnavailable else { return }
        if isPlaying { pause() }
    }
    #endif

    /// D3. Reading aloud is the one thing the app does where the user is
    /// deliberately *not* touching the screen, so the default twenty-second
    /// auto-lock cuts the session short. iOS only — macOS has no equivalent
    /// worth taking (a `NSProcessInfo` activity assertion would fight the
    /// user's own energy settings for a foreground app).
    private func setIdleTimerDisabled(_ disabled: Bool) {
        #if os(iOS)
        guard UIApplication.shared.isIdleTimerDisabled != disabled else { return }
        UIApplication.shared.isIdleTimerDisabled = disabled
        #endif
    }

    // MARK: - Remote commands and Now Playing (both platforms)

    /// `MPRemoteCommandCenter` and `MPNowPlayingInfoCenter` are *not* iOS-only:
    /// on macOS they are what puts the book in Control Centre and makes the
    /// keyboard's play/pause key and an AirPod squeeze work (D5). Only the
    /// `AVAudioSession` half above is genuinely iOS.
    ///
    /// Handlers are installed per engine instance and their tokens kept, so
    /// `teardownRemoteCommands` can take them off again. The centre is a
    /// process-wide singleton: without the removal, opening a second book left
    /// the first engine's handlers in place and every press ran twice (D6).
    private func configureRemoteCommands() {
        guard remoteCommandTokens.isEmpty else { return }
        let center = MPRemoteCommandCenter.shared()

        install(center.playCommand) { engine, _ in engine.play() }
        install(center.pauseCommand) { engine, _ in engine.pause() }
        install(center.togglePlayPauseCommand) { engine, _ in engine.togglePlayPause() }
        install(center.nextTrackCommand) { engine, _ in engine.skipSentence(1) }
        install(center.previousTrackCommand) { engine, _ in engine.skipSentence(-1) }

        // These two advertise fifteen seconds on the lock screen and in Control
        // Centre, and used to skip a *sentence* — which at 300 wpm is about
        // three seconds. Say what you do (D7).
        center.skipForwardCommand.preferredIntervals = [NSNumber(value: Self.skipInterval)]
        center.skipBackwardCommand.preferredIntervals = [NSNumber(value: Self.skipInterval)]
        install(center.skipForwardCommand) { engine, event in
            engine.skipSeconds(Self.interval(from: event))
        }
        install(center.skipBackwardCommand) { engine, event in
            engine.skipSeconds(-Self.interval(from: event))
        }
    }

    /// What the lock-screen skip buttons claim, in seconds.
    static let skipInterval: Double = 15

    /// The system usually echoes the interval it drew on the button; fall back
    /// to ours when it doesn't.
    private static func interval(from event: MPRemoteCommandEvent) -> Double {
        guard let skip = event as? MPSkipIntervalCommandEvent, skip.interval > 0 else {
            return skipInterval
        }
        return skip.interval
    }

    private func install(_ command: MPRemoteCommand,
                         action: @escaping @MainActor (SpeechEngine, MPRemoteCommandEvent) -> Void) {
        command.isEnabled = true
        let token = command.addTarget { [weak self] event in
            guard let self else { return .commandFailed }
            self.hopToMain { action($0, event) }
            return .success
        }
        remoteCommandTokens.append((command, token))
    }

    private func teardownRemoteCommands() {
        for entry in remoteCommandTokens {
            entry.command.removeTarget(entry.token)
        }
        remoteCommandTokens.removeAll()
    }

    /// Builds the artwork once, from the cover the library already decoded.
    private static func makeArtwork(from data: Data?) -> MPMediaItemArtwork? {
        guard let data, let image = CoverImage.image(from: data) else { return nil }
        return MPMediaItemArtwork(boundsSize: image.size) { _ in image }
    }

    private func updateNowPlaying(force: Bool) {
        let now = Date()
        guard force || now.timeIntervalSince(lastNowPlayingUpdate) >= 2 else { return }
        lastNowPlayingUpdate = now

        guard isLoaded else {
            MPNowPlayingInfoCenter.default().nowPlayingInfo = nil
            return
        }

        var info: [String: Any] = [:]
        info[MPMediaItemPropertyTitle] = book?.displayTitle ?? currentChapterTitle ?? "hearsay"
        info[MPMediaItemPropertyArtist] = book?.author.isBlank == false ? book?.author : "hearsay"
        if let chapter = currentChapterTitle {
            info[MPMediaItemPropertyAlbumTitle] = chapter
        }
        // Duration and elapsed come from the same figures the controls bar
        // shows, so the lock screen's scrubber and the reader agree — and, like
        // the reader, stop sliding about mid-listen.
        let duration = wholeBookSeconds
        info[MPMediaItemPropertyPlaybackDuration] = duration
        info[MPNowPlayingInfoPropertyElapsedPlaybackTime] = max(0, duration - secondsRemaining)
        info[MPNowPlayingInfoPropertyPlaybackRate] = isPlaying ? 1.0 : 0.0
        info[MPNowPlayingInfoPropertyDefaultPlaybackRate] = 1.0
        if let artwork { info[MPMediaItemPropertyArtwork] = artwork }
        MPNowPlayingInfoCenter.default().nowPlayingInfo = info
        #if os(macOS)
        // On macOS this is what actually makes us the "now playing" app, and
        // therefore what routes the keyboard's media keys here.
        MPNowPlayingInfoCenter.default().playbackState = isPlaying ? .playing : .paused
        #endif
    }
}

/// Splits one coalesced word-boundary callback into the per-word steps the
/// highlight and RSVP need (D15).
///
/// `AVSpeechSynthesizer` does not promise one callback per word. At high rates
/// it batches them, and several voices report phrase- or sentence-sized ranges
/// outright — so RSVP, whose whole purpose is high rates, showed the first word
/// of each phrase and skipped the rest. The engine publishes the first word
/// immediately (it is the one being spoken *now*) and hands the remainder here
/// to be walked out at the measured pace, cancelled the moment a real callback,
/// a seek or a pause arrives.
enum CoalescedWordStepper {
    /// Never interpolate more than this many words from one callback. A voice
    /// that reports its whole utterance in a single range would otherwise pin
    /// the highlight to a schedule minutes long.
    static let maxSteps = 96
    /// Interpolating faster than this is invisible; slower than this and the
    /// next real callback has long since overtaken us.
    static let minimumInterval: TimeInterval = 0.02
    static let maximumInterval: TimeInterval = 1.0

    struct Plan: Equatable {
        /// The word indices still to publish, in order — the callback's first
        /// word is not among them; the engine has already shown it.
        var wordIndices: [Int]
        /// The delay before each one.
        var interval: TimeInterval
    }

    static func plan(firstWordIndex: Int,
                     lastWordIndex: Int,
                     secondsPerWord: Double,
                     maxSteps: Int = maxSteps) -> Plan? {
        guard maxSteps > 0, lastWordIndex > firstWordIndex else { return nil }
        guard secondsPerWord.isFinite, secondsPerWord > 0 else { return nil }
        let last = min(lastWordIndex, firstWordIndex + maxSteps)
        let indices = Array((firstWordIndex + 1)...last)
        let interval = min(maximumInterval, max(minimumInterval, secondsPerWord))
        return Plan(wordIndices: indices, interval: interval)
    }
}

// MARK: - Voice catalogue

struct VoiceOption: Identifiable, Hashable {
    var id: String
    var name: String
    var language: String
    var quality: String

    init(voice: AVSpeechSynthesisVoice) {
        self.id = voice.identifier
        self.name = voice.name
        self.language = voice.language
        switch voice.quality {
        case .enhanced: self.quality = "Enhanced"
        case .premium: self.quality = "Premium"
        default: self.quality = "Default"
        }
    }

    var languageDisplayName: String {
        Locale.current.localizedString(forIdentifier: language) ?? language
    }
}

enum VoiceCatalog {
    /// All installed voices, grouped by language and sorted for display.
    static func grouped() -> [(language: String, voices: [VoiceOption])] {
        let options = AVSpeechSynthesisVoice.speechVoices().map(VoiceOption.init)
        let groups = Dictionary(grouping: options, by: { $0.languageDisplayName })
        return groups
            .map { (language: $0.key, voices: $0.value.sorted { $0.name < $1.name }) }
            .sorted { lhs, rhs in
                // Put the user's own language first, then alphabetical.
                let preferred = Locale.current.localizedString(forIdentifier: AVSpeechSynthesisVoice.currentLanguageCode()) ?? ""
                if lhs.language == preferred { return true }
                if rhs.language == preferred { return false }
                return lhs.language < rhs.language
            }
    }

    static func option(for identifier: String?) -> VoiceOption? {
        guard let identifier, let voice = AVSpeechSynthesisVoice(identifier: identifier) else { return nil }
        return VoiceOption(voice: voice)
    }

    static var defaultIdentifier: String? {
        AVSpeechSynthesisVoice(language: AVSpeechSynthesisVoice.currentLanguageCode())?.identifier
    }
}
