import AVFoundation
import Foundation
import Observation
import os

// MARK: - Segmentation

/// One unit of exact rendering: a contiguous run of the book's **playback**
/// utterance chunks, never crossing a chapter boundary.
///
/// Two constraints shaped this. The chunks have to be the same ones playback
/// speaks, or the inter-utterance boundaries (and therefore the pauses) differ
/// and the measurement is of a book nobody will hear. And a segment has to be
/// small enough that a pass interrupted halfway leaves something behind — a
/// twelve-hour book with no chapter marks at all would otherwise render for
/// four minutes and persist nothing.
struct DurationSegment: Equatable {
    var index: Int
    /// Which chapter this segment belongs to, by the same rule the engine uses
    /// (`BookContent.chapterIndex(for:)`): the last chapter starting at or
    /// before the segment, clamped to 0 so front matter is priced into the
    /// first chapter rather than into nothing.
    var chapter: Int
    /// UTF-16 range into `BookContent.fullText`.
    var range: NSRange
    var words: Int
    /// The playback chunk indices this segment covers, in order.
    var chunks: Range<Int>
}

enum DurationSegmentation {
    /// About twenty minutes of audio at a normal pace — roughly seven seconds
    /// of background rendering, which is the granularity at which progress is
    /// worth persisting.
    static let maxSegmentWords = 4_000

    /// Groups playback chunks into chapter-aligned segments.
    ///
    /// Pure on purpose: the chunk list, the chapter starts and the word count
    /// all arrive as parameters, so the whole thing is testable without a
    /// synthesizer, a parser or a `SpeechEngine`.
    static func segments(chunks: [NSRange],
                         chapterStarts: [Int],
                         wordsIn: (NSRange) -> Int,
                         maxWords: Int = maxSegmentWords) -> [DurationSegment] {
        guard !chunks.isEmpty else { return [] }
        let cap = max(1, maxWords)
        var segments: [DurationSegment] = []

        var start = 0
        var chapter = chapterIndex(for: chunks[0].location, starts: chapterStarts)
        var words = 0

        func close(at end: Int) {
            guard end > start else { return }
            let location = chunks[start].location
            let upper = chunks[end - 1].upperBoundExclusive
            let range = NSRange(location: location, length: max(0, upper - location))
            // Counted over the whole segment rather than summed per chunk: a
            // word index counts the words *starting* in a range, so summing
            // chunk by chunk double-counts one word at every chunk boundary,
            // and `remaining` places the playback head by these prefix sums.
            segments.append(DurationSegment(index: segments.count,
                                            chapter: chapter,
                                            range: range,
                                            words: max(0, wordsIn(range)),
                                            chunks: start..<end))
        }

        for index in chunks.indices {
            let chunkChapter = chapterIndex(for: chunks[index].location, starts: chapterStarts)
            let chunkWords = max(0, wordsIn(chunks[index]))
            if index > start, chunkChapter != chapter || words + chunkWords > cap {
                close(at: index)
                start = index
                chapter = chunkChapter
                words = 0
            }
            words += chunkWords
        }
        close(at: chunks.count)
        return segments
    }

    /// The engine's own rule, spelled out once: the last chapter starting at or
    /// before `offset`, and 0 for anything before the first chapter.
    /// Binary search — a 300-chapter book has tens of thousands of chunks to
    /// place, and this is the inner loop that places them.
    static func chapterIndex(for offset: Int, starts: [Int]) -> Int {
        guard !starts.isEmpty, offset > starts[0] else { return 0 }
        var low = 0
        var high = starts.count - 1
        while low < high {
            let mid = (low + high + 1) / 2
            if starts[mid] <= offset { low = mid } else { high = mid - 1 }
        }
        return low
    }

    /// The order the exact pass walks the segments in: the chapter being read
    /// first (from the head forward, then the part of it already behind the
    /// head), then forward in reading order, then everything left over.
    static func renderOrder(segments: [DurationSegment], headSegment: Int) -> [Int] {
        guard !segments.isEmpty else { return [] }
        let head = min(max(0, headSegment), segments.count - 1)
        let chapter = segments[head].chapter
        var order: [Int] = []
        var seen = Set<Int>()
        func add(_ index: Int) {
            if seen.insert(index).inserted { order.append(index) }
        }
        for index in segments.indices where segments[index].chapter == chapter && index >= head { add(index) }
        for index in segments.indices where segments[index].chapter == chapter { add(index) }
        for index in head..<segments.count { add(index) }
        for index in segments.indices { add(index) }
        return order
    }

    /// Which segment an offset falls in. Clamps at both ends.
    static func segmentIndex(forOffset offset: Int, segments: [DurationSegment]) -> Int {
        guard !segments.isEmpty else { return 0 }
        var result = 0
        for (index, segment) in segments.enumerated() where segment.range.location <= offset { result = index }
        return result
    }
}

// MARK: - The arithmetic

/// Everything the ETA computes, with no state and no dependencies, so the one
/// thing the user actually cares about — that the number is an overestimate and
/// that it does not wander — is testable without rendering a syllable.
enum BookDurationMath {
    /// The margin on anything that was estimated rather than rendered.
    ///
    /// Measured (5×50-word scattered samples against a fully rendered 3000-word
    /// ground truth): +0.6% on prose, **−8.8% on verse**, +33% on tables. The
    /// only failure that matters is the underestimate, so the cushion covers
    /// the worst of them with a little room: 1/(1 − 0.088) ≈ 1.096, rounded up
    /// to 1.12.
    static let samplingCushion: Double = 1.12

    /// Below this many rendered words the exact data is not yet a better
    /// predictor of the rest of the book than the scattered sample is.
    static let minimumWordsToRepriceFrom = 1_500

    /// The per-word price used for every segment that has not been rendered.
    ///
    /// `max` is doing the work. If the exact pass finds the book slower than
    /// the sample thought, the estimate for the rest of the book rises to meet
    /// it; if it finds the book faster, the sample's more cautious figure is
    /// kept. Both directions are conservative, which is what stops the total
    /// wandering up and down as chapters land: it is an overestimate that
    /// converges downwards onto the truth.
    static func unrenderedSecondsPerWord(sampled: Double,
                                         renderedSeconds: Double,
                                         renderedWords: Int,
                                         minimumWords: Int = minimumWordsToRepriceFrom) -> Double {
        let base = sampled.isFinite && sampled > 0 ? sampled : 0
        guard renderedWords >= max(1, minimumWords), renderedSeconds.isFinite, renderedSeconds > 0 else {
            return base
        }
        return max(base, renderedSeconds / Double(renderedWords))
    }

    /// What one segment costs: exactly what it measured, or the cushioned
    /// estimate when it hasn't been measured.
    static func price(words: Int,
                      exact: Double?,
                      estimateSecondsPerWord: Double,
                      cushion: Double = samplingCushion) -> TimeInterval {
        if let exact, exact.isFinite, exact >= 0 { return exact }
        guard words > 0, estimateSecondsPerWord.isFinite, estimateSecondsPerWord > 0 else { return 0 }
        return Double(words) * estimateSecondsPerWord * max(1, cushion)
    }

    /// Σ exact + cushioned estimate over the rest.
    static func total(segmentWords: [Int],
                      segmentSeconds: [Double?],
                      estimateSecondsPerWord: Double,
                      cushion: Double = samplingCushion) -> TimeInterval {
        var total: TimeInterval = 0
        for index in segmentWords.indices {
            let exact = segmentSeconds.indices.contains(index) ? segmentSeconds[index] : nil
            total += price(words: segmentWords[index],
                           exact: exact,
                           estimateSecondsPerWord: estimateSecondsPerWord,
                           cushion: cushion)
        }
        return total
    }

    /// Time left from `currentWordIndex`: the unheard fraction of the segment
    /// the head is in, plus every segment after it in full. Exact seconds where
    /// there are exact seconds, cushioned estimate where there aren't.
    static func remaining(segmentWords: [Int],
                          segmentSeconds: [Double?],
                          currentWordIndex: Int,
                          estimateSecondsPerWord: Double,
                          cushion: Double = samplingCushion) -> TimeInterval {
        var consumed = 0
        var remaining: TimeInterval = 0
        for index in segmentWords.indices {
            let words = max(0, segmentWords[index])
            let exact = segmentSeconds.indices.contains(index) ? segmentSeconds[index] : nil
            let seconds = price(words: words,
                                exact: exact,
                                estimateSecondsPerWord: estimateSecondsPerWord,
                                cushion: cushion)
            let end = consumed + words
            if currentWordIndex <= consumed {
                remaining += seconds
            } else if currentWordIndex < end, words > 0 {
                let heard = Double(currentWordIndex - consumed) / Double(words)
                remaining += seconds * (1 - heard)
            }
            consumed = end
        }
        return remaining
    }

    /// Sum of the segments belonging to one chapter, and whether every one of
    /// them was measured. `nil` when the chapter has no segments.
    static func chapterSeconds(chapter: Int,
                               segments: [DurationSegment],
                               segmentSeconds: [Double?],
                               estimateSecondsPerWord: Double,
                               cushion: Double = samplingCushion) -> (seconds: TimeInterval, isExact: Bool)? {
        var total: TimeInterval = 0
        var isExact = true
        var found = false
        for segment in segments where segment.chapter == chapter {
            found = true
            let exact = segmentSeconds.indices.contains(segment.index) ? segmentSeconds[segment.index] : nil
            if exact == nil { isExact = false }
            total += price(words: segment.words,
                           exact: exact,
                           estimateSecondsPerWord: estimateSecondsPerWord,
                           cushion: cushion)
        }
        return found ? (total, isExact) : nil
    }

    /// Every figure the user sees is rounded **up** to the next whole minute.
    /// "I'd rather overestimate than underestimate", and a number that only
    /// ever lands on a minute boundary is also a number that stops twitching.
    static func roundedUpToMinute(_ seconds: TimeInterval) -> TimeInterval {
        guard seconds.isFinite, seconds > 0 else { return 0 }
        return (seconds / 60).rounded(.up) * 60
    }

    /// Words per minute rounded to 5 — the speed slider's own step, so every
    /// position on it is its own cache key and no two are confused.
    static func rateBucket(forMultiplier multiplier: Double) -> Int {
        let wpm = RateMapper.wpm(for: multiplier)
        return Int((wpm / 5).rounded()) * 5
    }

    /// Word-index ranges for the scattered sample: `samples` runs of `size`
    /// words, evenly spaced across the book. Fewer, shorter runs when the book
    /// is too small to hold them.
    static func sampleRanges(totalWords: Int, samples: Int = 5, size: Int = 50) -> [Range<Int>] {
        guard totalWords > 0, samples > 0, size > 0 else { return [] }
        guard totalWords > size else { return [0..<totalWords] }
        let count = min(samples, max(1, totalWords / size))
        guard count > 1 else { return [0..<size] }
        let span = totalWords - size
        return (0..<count).map { index in
            let start = span * index / (count - 1)
            return start..<(start + size)
        }
    }
}

// MARK: - The model

/// The book's duration, computed once and then *measured*, instead of guessed
/// again on every word boundary.
///
/// The complaint this replaces: the old estimate came from an EWMA over live
/// word-boundary callbacks, so the "time left" moved — down, then up, then down
/// — for the whole session. This model answers the question the user actually
/// asked ("can't you just work it out when I pick the document and the voice?")
/// in four stages, and the displayed number only ever changes when one of them
/// lands or when the voice, the speed or the book changes:
///
/// 1. `.seeded` — the per-voice calibration table (or the nominal 190 wpm),
///    cushioned. Available instantly, so nothing is ever blank.
/// 2. `.sampled` — 5×50 words of *this book*, rendered silently at the chosen
///    voice and rate, cushioned. A second or two of background work.
/// 3. `.partial` — chapters that have been rendered in full contribute exact
///    seconds; the rest are still priced from stage 2 (repriced upwards if the
///    exact data says the sample was optimistic).
/// 4. `.exact` — every segment rendered. The number is the truth and never
///    moves again.
///
/// Nothing in the app ever waits on any of this.
@MainActor
@Observable
final class BookDurationModel {

    enum Confidence: Equatable {
        /// Nothing loaded.
        case none
        /// From the per-voice calibration table, or the nominal seed.
        case seeded
        /// From a scattered sample of this book at this voice and rate.
        case sampled
        /// Some chapters rendered exactly, the rest still estimated.
        case partial
        /// Every word of the book rendered. Exact.
        case exact

        /// Whether the figure should still be shown with a "≈".
        var isApproximate: Bool { self != .exact }
    }

    // MARK: Published

    /// Listening time for the whole book at the current voice and speed,
    /// rounded up to the minute. Zero when nothing is loaded.
    private(set) var totalSeconds: TimeInterval = 0
    private(set) var confidence: Confidence = .none
    /// 0…1 — how much of the book has been rendered exactly. Not shown anywhere
    /// yet; it is what makes the pass observable in tests and in the log.
    private(set) var renderedFraction: Double = 0

    /// Called whenever a published value changes, so `SpeechEngine` can refresh
    /// the stored `secondsRemaining` it publishes to the controls bar.
    @ObservationIgnored var onChange: (() -> Void)?

    // MARK: Content

    @ObservationIgnored private var bookID: UUID?
    @ObservationIgnored private var nsText: NSString = ""
    @ObservationIgnored private var chunks: [NSRange] = []
    @ObservationIgnored private var wordIndex = WordIndex()
    @ObservationIgnored private var segments: [DurationSegment] = []
    @ObservationIgnored private var segmentWords: [Int] = []
    @ObservationIgnored private var totalWords = 0
    @ObservationIgnored private var contentLength = 0

    // MARK: Measurements

    @ObservationIgnored private var table: BookDurationTable?
    @ObservationIgnored private var entry: BookDurationEntry?
    /// The stage-1 fallback: the per-voice calibration, or the nominal seed.
    @ObservationIgnored private var seedSecondsPerWord = TimeRemainingEstimator.seedSecondsPerWord(multiplier: 1)
    @ObservationIgnored private var voiceIdentifier: String?
    @ObservationIgnored private var multiplier: Double = 1

    // MARK: Work

    @ObservationIgnored private var renderer: SilentRenderer?
    @ObservationIgnored private var renderTask: Task<Void, Never>?
    @ObservationIgnored private var isActive = true
    /// Where the playback head is, so the exact pass starts with the chapter
    /// being listened to. Deliberately not observed: it moves every word.
    @ObservationIgnored private var headOffset = 0

    @ObservationIgnored private let logger = Logger(subsystem: "zip.adi.hearsay", category: "BookDuration")

    // MARK: - Lifecycle

    func load(bookID: UUID?,
              content: BookContent,
              wordIndex: WordIndex,
              chunks: [NSRange],
              voiceIdentifier: String?,
              multiplier: Double,
              seedSecondsPerWord: Double,
              startOffset: Int) {
        stopWork()

        self.bookID = bookID
        self.nsText = content.fullText as NSString
        self.contentLength = nsText.length
        self.chunks = chunks
        self.wordIndex = wordIndex
        self.totalWords = wordIndex.count
        self.voiceIdentifier = voiceIdentifier
        self.multiplier = RateMapper.clampMultiplier(multiplier)
        self.seedSecondsPerWord = Self.plausibleSeed(seedSecondsPerWord, multiplier: self.multiplier)
        self.headOffset = startOffset

        let index = wordIndex
        segments = DurationSegmentation.segments(chunks: chunks,
                                                 chapterStarts: content.chapters.map(\.location),
                                                 wordsIn: { Self.words(in: $0, index: index) })
        segmentWords = segments.map(\.words)

        loadTable()
        adoptEntryForCurrentKey()
        publish()
        startWork()
    }

    func unload() {
        stopWork()
        persist()
        bookID = nil
        nsText = ""
        chunks = []
        wordIndex = WordIndex()
        segments = []
        segmentWords = []
        totalWords = 0
        contentLength = 0
        table = nil
        entry = nil
        renderer = nil
        totalSeconds = 0
        renderedFraction = 0
        confidence = .none
        onChange?()
    }

    /// Voice and speed changes both land here: the entry for the new key is
    /// adopted if it exists, and a fresh pass starts if it doesn't. Absolute
    /// seconds are never carried across a key (spec F4) — only ratios are.
    func setVoice(_ identifier: String?, seedSecondsPerWord: Double) {
        guard identifier != voiceIdentifier else { return }
        stopWork()
        persist()
        voiceIdentifier = identifier
        self.seedSecondsPerWord = Self.plausibleSeed(seedSecondsPerWord, multiplier: multiplier)
        adoptEntryForCurrentKey()
        publish()
        startWork()
    }

    func setMultiplier(_ newMultiplier: Double, seedSecondsPerWord: Double) {
        let clamped = RateMapper.clampMultiplier(newMultiplier)
        let bucket = BookDurationMath.rateBucket(forMultiplier: clamped)
        let unchanged = bucket == BookDurationMath.rateBucket(forMultiplier: multiplier)
        multiplier = clamped
        self.seedSecondsPerWord = Self.plausibleSeed(seedSecondsPerWord, multiplier: clamped)
        guard !unchanged else { return }
        stopWork()
        persist()
        adoptEntryForCurrentKey()
        publish()
        startWork()
    }

    /// The pass runs only while the app is in front of the user (spec F6). On
    /// iOS the background is where the audio has to keep playing and the CPU
    /// budget is somebody else's; on macOS it is simply politeness.
    func setActive(_ active: Bool) {
        guard active != isActive else { return }
        isActive = active
        if active {
            startWork()
        } else {
            stopWork()
            persist()
        }
    }

    /// Kept up to date by the engine so the pass renders the chapter being
    /// listened to first.
    func noteHead(offset: Int) {
        headOffset = offset
    }

    // MARK: - Reading the answer

    /// Time left from `currentWordIndex`, rounded up to the minute, or `nil`
    /// when there is nothing loaded to price.
    func remaining(currentWordIndex: Int) -> TimeInterval? {
        guard !segmentWords.isEmpty, totalWords > 0 else { return nil }
        let value = BookDurationMath.remaining(segmentWords: segmentWords,
                                               segmentSeconds: segmentSeconds,
                                               currentWordIndex: currentWordIndex,
                                               estimateSecondsPerWord: estimateSecondsPerWord)
        return BookDurationMath.roundedUpToMinute(value)
    }

    /// Listening time for one chapter, and whether it is exact. `nil` when the
    /// chapter is unknown or nothing is loaded.
    func chapter(_ index: Int) -> (seconds: TimeInterval, isExact: Bool)? {
        guard !segments.isEmpty else { return nil }
        guard let result = BookDurationMath.chapterSeconds(chapter: index,
                                                           segments: segments,
                                                           segmentSeconds: segmentSeconds,
                                                           estimateSecondsPerWord: estimateSecondsPerWord) else {
            return nil
        }
        return (BookDurationMath.roundedUpToMinute(result.seconds), result.isExact)
    }

    var isLoaded: Bool { !segments.isEmpty && totalWords > 0 }

    // MARK: - State derived from the entry

    private var segmentSeconds: [Double?] {
        entry?.segmentSeconds ?? Array(repeating: nil, count: segments.count)
    }

    /// The price of an unrendered word: the sample if there is one, the seed if
    /// there isn't, repriced upwards by whatever the exact pass has found.
    private var estimateSecondsPerWord: Double {
        let sampled = entry?.sampledSecondsPerWord ?? seedSecondsPerWord
        var renderedSeconds: Double = 0
        var renderedWords = 0
        let seconds = segmentSeconds
        for index in segments.indices {
            guard let exact = seconds[index] else { continue }
            renderedSeconds += exact
            renderedWords += segments[index].words
        }
        return BookDurationMath.unrenderedSecondsPerWord(sampled: sampled,
                                                         renderedSeconds: renderedSeconds,
                                                         renderedWords: renderedWords)
    }

    private func publish() {
        guard isLoaded else {
            totalSeconds = 0
            renderedFraction = 0
            confidence = .none
            onChange?()
            return
        }
        let seconds = segmentSeconds
        let renderedWords = segments.indices.reduce(0) { $0 + (seconds[$1] == nil ? 0 : segments[$1].words) }
        let segmentedWords = segmentWords.reduce(0, +)
        let raw = BookDurationMath.total(segmentWords: segmentWords,
                                         segmentSeconds: seconds,
                                         estimateSecondsPerWord: estimateSecondsPerWord)
        totalSeconds = BookDurationMath.roundedUpToMinute(raw)
        renderedFraction = segmentedWords > 0 ? min(1, Double(renderedWords) / Double(segmentedWords)) : 0
        if entry?.isComplete == true {
            confidence = .exact
        } else if renderedWords > 0 {
            confidence = .partial
        } else if entry?.sampledSecondsPerWord != nil {
            confidence = .sampled
        } else {
            confidence = .seeded
        }
        onChange?()
    }

    // MARK: - Cache

    private var voiceKey: String { VoiceCalibrationTable.key(for: voiceIdentifier) }
    private var rateBucket: Int { BookDurationMath.rateBucket(forMultiplier: multiplier) }

    private func loadTable() {
        guard let bookID else {
            table = nil
            return
        }
        let loaded = DurationCache.load(id: bookID)
        if let loaded, loaded.isValid(contentVersion: ContentCache.version,
                                      contentLength: contentLength,
                                      segmentCount: segments.count) {
            table = loaded
        } else {
            if loaded != nil {
                logger.info("Discarding stale durations for \(bookID.uuidString, privacy: .public): the parse changed.")
            }
            table = BookDurationTable(contentVersion: ContentCache.version,
                                      contentLength: contentLength,
                                      segmentCount: segments.count)
        }
    }

    private func adoptEntryForCurrentKey() {
        entry = table?.entry(voice: voiceKey, rateBucket: rateBucket)
            ?? BookDurationEntry(voice: voiceKey, rateBucket: rateBucket, segmentCount: segments.count)
    }

    private func persist() {
        guard let bookID, let entry, var table else { return }
        table.upsert(entry)
        self.table = table
        DurationCache.save(table, id: bookID)
    }

    // MARK: - Work

    private func startWork() {
        stopWork()
        guard isActive, isLoaded, entry?.isComplete != true else { return }
        let renderer = self.renderer ?? SilentRenderer()
        self.renderer = renderer
        renderTask = Task(priority: .background) { @MainActor [weak self] in
            await self?.run(renderer: renderer)
        }
    }

    private func stopWork() {
        renderTask?.cancel()
        renderTask = nil
        renderer?.cancel()
    }

    private func run(renderer: SilentRenderer) async {
        let rate = RateMapper.rate(for: multiplier)
        let voice = voiceIdentifier

        if entry?.sampledSecondsPerWord == nil {
            if let sampled = await sample(renderer: renderer, voice: voice, rate: rate) {
                guard !Task.isCancelled else { return }
                entry?.sampledSecondsPerWord = sampled
                publish()
                persist()
            } else if Task.isCancelled {
                return
            }
        }

        await renderEverything(renderer: renderer, voice: voice, rate: rate)
    }

    /// Stage 2, and the "instant" answer to a rate change.
    ///
    /// When this voice has already been measured at *another* speed, the whole
    /// scattered sample is skipped: one 50-word run rendered at both rates gives
    /// a ratio, and a ratio is far more stable than either absolute. That is
    /// also the only thing ever carried across a key — the seconds themselves
    /// never are.
    private func sample(renderer: SilentRenderer, voice: String?, rate: Float) async -> Double? {
        if let scaled = await sampleByRatio(renderer: renderer, voice: voice, rate: rate) { return scaled }

        let ranges = BookDurationMath.sampleRanges(totalWords: totalWords)
        guard !ranges.isEmpty else { return nil }
        var seconds: Double = 0
        var words = 0
        for range in ranges {
            guard !Task.isCancelled else { return nil }
            guard let text = text(forWords: range) else { continue }
            guard let measured = await renderer.seconds(for: text,
                                                        voiceIdentifier: voice,
                                                        rate: rate,
                                                        timeout: Self.timeout(words: range.count)) else {
                return nil
            }
            seconds += measured
            words += range.count
        }
        guard words > 0, seconds > 0 else { return nil }
        return seconds / Double(words)
    }

    /// Re-prices this voice's existing measurements at the new rate (spec F4).
    private func sampleByRatio(renderer: SilentRenderer, voice: String?, rate: Float) async -> Double? {
        guard let reference = table?.nearestEntry(voice: voiceKey, excludingRateBucket: rateBucket) else { return nil }
        guard let referenceSPW = secondsPerWord(of: reference) else { return nil }
        let referenceRate = RateMapper.rate(for: RateMapper.multiplier(forWPM: Double(reference.rateBucket)))
        guard referenceRate != rate else { return referenceSPW }

        // One run, rendered twice. Its absolute duration is irrelevant; only
        // the ratio between the two rates is used.
        guard let text = text(forWords: BookDurationMath.sampleRanges(totalWords: totalWords, samples: 1).first) else {
            return nil
        }
        let timeout = Self.timeout(words: 50)
        guard let atReference = await renderer.seconds(for: text,
                                                       voiceIdentifier: voice,
                                                       rate: referenceRate,
                                                       timeout: timeout),
              atReference > 0,
              !Task.isCancelled,
              let atTarget = await renderer.seconds(for: text,
                                                    voiceIdentifier: voice,
                                                    rate: rate,
                                                    timeout: timeout),
              atTarget > 0 else { return nil }
        let scaled = referenceSPW * (atTarget / atReference)
        guard scaled.isFinite, scaled > 0 else { return nil }
        logger.info("Re-priced from the \(reference.rateBucket) wpm entry by a measured rate ratio.")
        return scaled
    }

    /// The per-word price an existing entry implies: from its exact data when
    /// it has some, from its own sample otherwise.
    private func secondsPerWord(of entry: BookDurationEntry) -> Double? {
        var seconds: Double = 0
        var words = 0
        for segment in segments {
            guard entry.segmentSeconds.indices.contains(segment.index),
                  let exact = entry.segmentSeconds[segment.index] else { continue }
            seconds += exact
            words += segment.words
        }
        if words >= BookDurationMath.minimumWordsToRepriceFrom, seconds > 0 {
            return seconds / Double(words)
        }
        return entry.sampledSecondsPerWord
    }

    /// Stage 3 → 4. Cancellable at every segment; nothing waits for it.
    private func renderEverything(renderer: SilentRenderer, voice: String?, rate: Float) async {
        let head = DurationSegmentation.segmentIndex(forOffset: headOffset, segments: segments)
        let order = DurationSegmentation.renderOrder(segments: segments, headSegment: head)
        let started = Date()
        var rendered = 0

        for index in order {
            guard !Task.isCancelled, isActive else { return }
            guard entry?.segmentSeconds.indices.contains(index) == true,
                  entry?.segmentSeconds[index] == nil else { continue }
            guard let seconds = await renderSegment(segments[index], renderer: renderer, voice: voice, rate: rate) else {
                // The renderer refused or was cancelled. Either way there is
                // nothing to be gained by grinding through the rest of the
                // book; the estimate stays where it is.
                if !Task.isCancelled {
                    logger.notice("Stopping the exact pass: a segment failed to render.")
                }
                return
            }
            guard !Task.isCancelled else { return }
            entry?.segmentSeconds[index] = seconds
            rendered += 1
            publish()
            persist()
        }

        if rendered > 0 {
            let elapsed = Date().timeIntervalSince(started)
            logger.info("""
                Rendered \(rendered) segment(s) exactly in \(String(format: "%.1f", elapsed)) s \
                (\(String(format: "%.0f", self.totalSeconds / max(elapsed, 0.001)))× realtime).
                """)
        }
    }

    /// One segment, spoken to nowhere in exactly the utterances playback would
    /// use — which is what makes the sum the real thing and not a model of it.
    private func renderSegment(_ segment: DurationSegment,
                               renderer: SilentRenderer,
                               voice: String?,
                               rate: Float) async -> Double? {
        var total: Double = 0
        for chunk in segment.chunks {
            guard !Task.isCancelled else { return nil }
            guard chunks.indices.contains(chunk) else { continue }
            let text = substring(chunks[chunk])
            guard !text.isBlank else { continue }
            guard let seconds = await renderer.seconds(for: text,
                                                       voiceIdentifier: voice,
                                                       rate: rate,
                                                       timeout: Self.timeout(words: segment.words)) else {
                return nil
            }
            total += seconds
        }
        return total
    }

    // MARK: - Text

    private func substring(_ range: NSRange) -> String {
        guard range.location >= 0, range.length > 0,
              range.upperBoundExclusive <= nsText.length else { return "" }
        return nsText.substring(with: range)
    }

    /// The book's own text for a run of word indices — real prose with its real
    /// punctuation, not a bag of words, because punctuation is a large part of
    /// what a sample is measuring.
    private func text(forWords words: Range<Int>?) -> String? {
        guard let words, !words.isEmpty,
              let first = wordIndex.range(at: words.lowerBound),
              let last = wordIndex.range(at: min(words.upperBound - 1, wordIndex.count - 1)) else { return nil }
        let range = NSRange(location: first.location,
                            length: max(0, last.upperBoundExclusive - first.location))
        let text = substring(range)
        return text.isBlank ? nil : text
    }

    private static func words(in range: NSRange, index: WordIndex) -> Int {
        guard range.length > 0, index.count > 0 else { return 0 }
        let start = index.index(forOffset: range.location)
        let end = index.index(forOffset: max(range.location, range.upperBoundExclusive - 1))
        return max(0, end - start + 1)
    }

    /// Generous: at ~190× realtime a 4000-word segment is about seven seconds
    /// of work, so this only ever fires when something is genuinely wedged.
    private static func timeout(words: Int) -> TimeInterval {
        max(30, Double(max(0, words)) * 0.25)
    }

    private static func plausibleSeed(_ value: Double, multiplier: Double) -> Double {
        guard value.isFinite, value > 0 else {
            return TimeRemainingEstimator.seedSecondsPerWord(multiplier: multiplier)
        }
        return value
    }
}
