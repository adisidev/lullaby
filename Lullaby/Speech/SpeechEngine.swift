import AVFoundation
import Foundation
import NaturalLanguage
import Observation
import SwiftData

#if os(iOS)
import MediaPlayer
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

    private struct QueuedUtterance {
        let id: ObjectIdentifier
        /// Held strongly so `ObjectIdentifier` can't be recycled while queued.
        let utterance: AVSpeechUtterance
        let base: Int
        let generation: Int
    }

    private var queue: [QueuedUtterance] = []
    /// Bumped on every stop/reseek; callbacks from older generations are ignored.
    private var generation = 0
    private var nextChunkIndex = 0
    private var pendingPartialStart: Int?
    private let lookahead = 2

    private var book: Book?
    private var modelContext: ModelContext?
    private var lastPersist = Date.distantPast
    private var lastNowPlayingUpdate = Date.distantPast
    private var remoteCommandsConfigured = false
    private var audioSessionActive = false

    /// Persist the reading position at most this often while playing.
    private let persistInterval: TimeInterval = 5

    override init() {
        super.init()
        synthesizer.delegate = self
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
        self.voiceIdentifier = voiceIdentifier
        estimator.reset(multiplier: speedMultiplier)
        didFinishBook = false

        configureAudioSession()
        configureRemoteCommands()

        isLoaded = true
        moveHead(to: startOffset)
        updateNowPlaying(force: true)
    }

    func unload() {
        pause()
        deactivateAudioSession()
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
        #if os(iOS)
        MPNowPlayingInfoCenter.default().nowPlayingInfo = nil
        #endif
    }

    // MARK: - Transport

    func togglePlayPause() {
        isPlaying ? pause() : play()
    }

    func play(from offset: Int? = nil) {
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
        activateAudioSession()

        fillQueue()
        if queue.isEmpty {
            isPlaying = false
            deactivateAudioSession()
        }
        updateNowPlaying(force: true)
    }

    func pause() {
        guard isPlaying else {
            persist(force: true)
            return
        }
        isPlaying = false
        stopSynthesizer()
        persist(force: true)
        deactivateAudioSession()
        updateNowPlaying(force: true)
    }

    /// Moves the head one sentence forward/back. Restarts playback there if
    /// currently playing.
    func skipSentence(_ delta: Int) {
        guard isLoaded, !sentences.isEmpty else { return }
        let current = sentenceIndex(containing: currentOffset)
        let target = min(max(0, current + delta), sentences.count - 1)
        seek(toOffset: sentences[target].location)
    }

    func skipChapter(_ delta: Int) {
        guard let content, !content.chapters.isEmpty else { return }
        let current = content.chapterIndex(for: currentOffset) ?? 0
        let target = min(max(0, current + delta), content.chapters.count - 1)
        seek(toOffset: content.chapters[target].location)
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
            persist(force: true)
            updateNowPlaying(force: true)
        }
    }

    /// Speed changes cannot take effect mid-utterance, so playback restarts
    /// from the current word at the new rate.
    func setSpeed(_ multiplier: Double) {
        let clamped = RateMapper.clampMultiplier(multiplier)
        guard abs(clamped - speedMultiplier) > 0.0001 else { return }
        estimator.setMultiplier(clamped)
        speedMultiplier = clamped
        refreshRemaining()
        if isPlaying {
            play(from: currentWordRange?.location ?? currentOffset)
        } else {
            updateNowPlaying(force: true)
        }
    }

    func setVoice(_ identifier: String?) {
        guard identifier != voiceIdentifier else { return }
        voiceIdentifier = identifier
        if isPlaying {
            play(from: currentWordRange?.location ?? currentOffset)
        }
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

    private func refreshRemaining() {
        secondsRemaining = estimator.remaining(totalWords: totalWords, currentWordIndex: currentWordIndex)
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
                                         base: range.location,
                                         generation: generation))
            synthesizer.speak(utterance)
            return true
        }
        return false
    }

    // MARK: - Delegate callbacks (arrive off the main actor on some OS versions)

    nonisolated func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer,
                                       willSpeakRangeOfSpeechString characterRange: NSRange,
                                       utterance: AVSpeechUtterance) {
        let id = ObjectIdentifier(utterance)
        hopToMain { engine in
            engine.handleWordBoundary(id: id, range: characterRange)
        }
    }

    nonisolated func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer,
                                       didFinish utterance: AVSpeechUtterance) {
        let id = ObjectIdentifier(utterance)
        hopToMain { engine in
            engine.handleUtteranceFinished(id: id)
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

        let previousWord = currentWordIndex
        currentWordRange = NSRange(location: global.location,
                                   length: min(global.length, nsText.length - global.location))
        currentOffset = global.location
        currentWordIndex = wordIndex.index(forOffset: global.location)
        currentParagraphIndex = content?.paragraphIndex(for: global.location) ?? 0
        currentChapterIndex = content?.chapterIndex(for: global.location)
        progress = totalLength > 0 ? Double(global.location) / Double(totalLength) : 0

        estimator.noteWordBoundary(wordsAdvanced: max(1, currentWordIndex - previousWord))
        refreshRemaining()

        persist(force: false)
        updateNowPlaying(force: false)
    }

    private func handleUtteranceFinished(id: ObjectIdentifier) {
        guard let index = queue.firstIndex(where: { $0.id == id }) else { return }
        let entry = queue.remove(at: index)
        guard entry.generation == generation else { return }
        persist(force: true)
        guard isPlaying else { return }
        fillQueue()
        if queue.isEmpty {
            finishBook()
        }
    }

    private func finishBook() {
        isPlaying = false
        didFinishBook = true
        moveHead(to: max(0, totalLength - 1))
        progress = 1
        secondsRemaining = 0
        persist(force: true)
        deactivateAudioSession()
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
        if force { try? modelContext?.save() }
    }

    // MARK: - Audio session / remote commands (iOS)

    private func configureAudioSession() {
        #if os(iOS)
        let session = AVAudioSession.sharedInstance()
        try? session.setCategory(.playback, mode: .spokenAudio, options: [])
        #endif
    }

    private func activateAudioSession() {
        #if os(iOS)
        guard !audioSessionActive else { return }
        try? AVAudioSession.sharedInstance().setActive(true)
        audioSessionActive = true
        #endif
    }

    private func deactivateAudioSession() {
        #if os(iOS)
        guard audioSessionActive else { return }
        try? AVAudioSession.sharedInstance().setActive(false, options: [.notifyOthersOnDeactivation])
        audioSessionActive = false
        #endif
    }

    private func configureRemoteCommands() {
        #if os(iOS)
        guard !remoteCommandsConfigured else { return }
        remoteCommandsConfigured = true

        let center = MPRemoteCommandCenter.shared()

        center.playCommand.isEnabled = true
        center.playCommand.addTarget { [weak self] _ in
            guard let self else { return .commandFailed }
            self.hopToMain { $0.play() }
            return .success
        }

        center.pauseCommand.isEnabled = true
        center.pauseCommand.addTarget { [weak self] _ in
            guard let self else { return .commandFailed }
            self.hopToMain { $0.pause() }
            return .success
        }

        center.togglePlayPauseCommand.isEnabled = true
        center.togglePlayPauseCommand.addTarget { [weak self] _ in
            guard let self else { return .commandFailed }
            self.hopToMain { $0.togglePlayPause() }
            return .success
        }

        center.nextTrackCommand.isEnabled = true
        center.nextTrackCommand.addTarget { [weak self] _ in
            guard let self else { return .commandFailed }
            self.hopToMain { $0.skipSentence(1) }
            return .success
        }

        center.previousTrackCommand.isEnabled = true
        center.previousTrackCommand.addTarget { [weak self] _ in
            guard let self else { return .commandFailed }
            self.hopToMain { $0.skipSentence(-1) }
            return .success
        }

        center.skipForwardCommand.isEnabled = true
        center.skipForwardCommand.preferredIntervals = [15]
        center.skipForwardCommand.addTarget { [weak self] _ in
            guard let self else { return .commandFailed }
            self.hopToMain { $0.skipSentence(1) }
            return .success
        }

        center.skipBackwardCommand.isEnabled = true
        center.skipBackwardCommand.preferredIntervals = [15]
        center.skipBackwardCommand.addTarget { [weak self] _ in
            guard let self else { return .commandFailed }
            self.hopToMain { $0.skipSentence(-1) }
            return .success
        }
        #endif
    }

    private func updateNowPlaying(force: Bool) {
        #if os(iOS)
        let now = Date()
        guard force || now.timeIntervalSince(lastNowPlayingUpdate) >= 2 else { return }
        lastNowPlayingUpdate = now

        var info: [String: Any] = [:]
        info[MPMediaItemPropertyTitle] = book?.displayTitle ?? currentChapterTitle ?? "Lullaby"
        info[MPMediaItemPropertyArtist] = book?.author.isBlank == false ? book?.author : "Lullaby"
        if let chapter = currentChapterTitle {
            info[MPMediaItemPropertyAlbumTitle] = chapter
        }
        info[MPMediaItemPropertyPlaybackDuration] = estimator.total(totalWords: totalWords)
        info[MPNowPlayingInfoPropertyElapsedPlaybackTime] = estimator.elapsed(currentWordIndex: currentWordIndex)
        info[MPNowPlayingInfoPropertyPlaybackRate] = isPlaying ? 1.0 : 0.0
        info[MPNowPlayingInfoPropertyDefaultPlaybackRate] = 1.0
        if let data = book?.coverData, let image = CoverImage.image(from: data) {
            info[MPMediaItemPropertyArtwork] = MPMediaItemArtwork(boundsSize: image.size) { _ in image }
        }
        MPNowPlayingInfoCenter.default().nowPlayingInfo = info
        #endif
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
