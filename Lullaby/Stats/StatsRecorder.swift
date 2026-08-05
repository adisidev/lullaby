import Foundation
import Observation
import os
import SwiftData

/// Accumulates listening time and words heard, flushes them into
/// `ListeningDay` rows, and evaluates the achievement catalog (v1.4 §3).
///
/// Four rules shape the design:
///
/// 1. **The hot path is free.** `noteWordBoundary` is called on every single
///    word-boundary callback from `AVSpeechSynthesizer`; it does arithmetic on
///    stored scalars and nothing else — no allocation, no fetch, no `save()`.
/// 2. **Gaps don't count.** A pause, a seek, a phone call: any interval longer
///    than `maxGapSeconds` between two word boundaries adds neither seconds
///    nor words. Words are only credited for intervals that count, so seeking
///    across 40 000 words doesn't "hear" them.
/// 3. **Writes are throttled.** At most one flush every
///    `flushInterval` while playing, plus one on pause, unload and finish.
/// 4. **Time is filed under the day it was heard on.** Not the day the flush
///    happened to land on — listening from 23:55 to 23:59 belongs to that
///    day even if the pause that writes it falls after midnight.
///
/// The clock and the calendar are injected so the whole thing is testable
/// without waiting for real time to pass.
@MainActor
@Observable
final class StatsRecorder {

    /// The app-wide instance. `SpeechEngine` takes it as a defaulted
    /// constructor argument, exactly as it takes `VoiceCalibrationStore`.
    static let shared = StatsRecorder()

    // MARK: Tunables

    /// Longer than this between two word boundaries and the interval is a gap.
    static let maxGapSeconds: TimeInterval = 5
    static let flushInterval: TimeInterval = 30
    /// A run has to last this long before its rate counts as *sustained*.
    static let sustainedRunMinimumSeconds: Double = 60
    /// A fast run has to be this old before its *measured* rate, rather than
    /// the nominal slider setting, decides whether it keeps counting.
    static let measuredRateMinimumSeconds: Double = 5
    /// Resuming a book already this far in disqualifies it from "One Sitting":
    /// whatever the dates say, it was not read in one sitting today.
    static let oneSittingMaxResumeProgress: Double = 0.10
    static let bannerDuration: TimeInterval = 4

    // MARK: Injected

    @ObservationIgnored private let clock: () -> Date
    @ObservationIgnored private let calendar: Calendar
    @ObservationIgnored private let logger = Logger(subsystem: "zip.adi.lullaby", category: "Stats")

    @ObservationIgnored private var context: ModelContext?

    // MARK: Pending accumulators (written on the hot path)

    @ObservationIgnored private var pendingSeconds: Double = 0
    @ObservationIgnored private var pendingWords: Int = 0
    @ObservationIgnored private var pendingRSVPSeconds: Double = 0
    @ObservationIgnored private var pendingBooksFinished: Int = 0
    @ObservationIgnored private var pendingTopWPM: Double = 0
    @ObservationIgnored private var pendingFastRunSeconds: Double = 0
    @ObservationIgnored private var pendingFinishedPages: Int = 0
    @ObservationIgnored private var pendingFinishedWords: Int = 0
    @ObservationIgnored private var pendingOneDayFinish = false
    /// Bit `h` set for every local hour some pending second was heard in, so a
    /// flush never has to guess the hour from its own timestamp.
    @ObservationIgnored private var pendingHoursMask: Int = 0

    @ObservationIgnored private var lastEventAt = Date.distantPast
    @ObservationIgnored private var lastFlushAt = Date.distantPast
    /// The start of the most recent interval that actually earned time. This,
    /// not the flush moment, is the instant pending listening is filed under.
    @ObservationIgnored private var lastCreditedAt = Date.distantPast

    /// The current uninterrupted stretch of listening.
    @ObservationIgnored private var runSeconds: Double = 0
    @ObservationIgnored private var runWords: Int = 0
    /// …and of it, the tail spent at or above `AchievementCatalog.fastWPM`.
    @ObservationIgnored private var fastRunSeconds: Double = 0
    /// Words heard inside that tail, so the fast run can be judged on the rate
    /// actually delivered rather than the one the slider asked for.
    @ObservationIgnored private var fastRunWords: Int = 0

    /// A run put on hold by a discontinuity, waiting to see whether the next
    /// word boundary is close enough to be the same stretch of listening.
    private struct SuspendedRun {
        var seconds: Double
        var words: Int
        var fastSeconds: Double
        var fastWords: Int
        /// The last boundary heard before the interruption.
        var at: Date
    }

    @ObservationIgnored private var suspendedRun: SuspendedRun?

    // MARK: Session context

    @ObservationIgnored private var currentWPM: Double = RateMapper.baseWPM
    @ObservationIgnored private var rsvpEnabled = false
    @ObservationIgnored private var currentBook: Book?
    @ObservationIgnored private var currentBookPages = 0
    /// How far into the book the user already was when it was opened.
    @ObservationIgnored private var currentBookStartProgress: Double = 0
    /// Cached so a flush doesn't fetch the unlock rows once everything is won.
    @ObservationIgnored private var unlockedIDs: Set<String>?

    // MARK: Banner state (the only observed properties)

    /// The achievement the banner is showing, if any.
    private(set) var banner: Achievement?
    @ObservationIgnored private var bannerQueue: [Achievement] = []
    @ObservationIgnored private var bannerTask: Task<Void, Never>?

    /// `autoupdatingCurrent` and not `current`: the recorder outlives a
    /// timezone change, and its day keys have to keep agreeing with the ones
    /// `StatsView` computes from a freshly read calendar. Tests inject fixed
    /// calendars and are unaffected.
    init(clock: @escaping () -> Date = { Date() }, calendar: Calendar = .autoupdatingCurrent) {
        self.clock = clock
        self.calendar = calendar
    }

    // MARK: - Wiring

    /// Handed the reader's model context when a book is opened; `nil` (tests,
    /// previews, a container that refused to open) simply means nothing is
    /// written and nothing crashes.
    func attach(context: ModelContext?) {
        self.context = context
        unlockedIDs = nil
    }

    /// Called by `SpeechEngine.load`. `pageCount` is 0 for formats that have
    /// no pages.
    func beginBook(_ book: Book?, pageCount: Int) {
        currentBook = book
        currentBookPages = max(0, pageCount)
        currentBookStartProgress = book?.progress ?? 0
        backfillFirstListened(book)
        // Opening a book is a hard break, not a pause: nothing that follows can
        // be a continuation of the previous book's run.
        closeRun()
        lastEventAt = .distantPast
    }

    func endBook() {
        currentBook = nil
        currentBookPages = 0
        currentBookStartProgress = 0
        closeRun()
        lastEventAt = .distantPast
    }

    /// Books imported before v1.4 carry no `firstListenedAt`, which both
    /// undercounts "books started" and — because a nil start date reads as
    /// "started just now" — lets "One Sitting" fire on a book begun months ago.
    /// Anything already part-read has demonstrably been listened to, so stamp
    /// it with the best date on hand. The companion half of the fix is
    /// `currentBookStartProgress`, which vetoes the one-day finish outright.
    private func backfillFirstListened(_ book: Book?) {
        guard let book, book.firstListenedAt == nil, book.currentOffset > 0 else { return }
        book.firstListenedAt = book.lastReadAt ?? clock()
    }

    /// The nominal speed the user has chosen, in words per minute.
    func setSpeed(wpm: Double) {
        guard wpm.isFinite else { return }
        if (currentWPM >= AchievementCatalog.fastWPM) != (wpm >= AchievementCatalog.fastWPM) {
            // Crossing the threshold ends whichever fast run was in progress —
            // including one that a discontinuity has parked. (The engine calls
            // this *before* it restarts the synthesizer, so the suspension that
            // follows must not carry the stale fast tail back in.)
            fastRunSeconds = 0
            fastRunWords = 0
            suspendedRun?.fastSeconds = 0
            suspendedRun?.fastWords = 0
        }
        currentWPM = wpm
    }

    /// Mirrors `AppState.rsvpEnabled`.
    func setRSVPEnabled(_ enabled: Bool) {
        rsvpEnabled = enabled
    }

    // MARK: - The hot path

    /// One word-boundary callback. `wordsAdvanced` is how many words the head
    /// moved; `now` is when the callback arrived.
    func noteWordBoundary(wordsAdvanced: Int, at now: Date) {
        // Pending seconds belong to the day they were heard on. Once the clock
        // has crossed midnight, write them out before anything from the new day
        // joins them.
        if pendingSeconds > 0, lastCreditedAt > .distantPast,
           !calendar.isDate(lastCreditedAt, inSameDayAs: now) {
            flush(at: now)
        }

        // A discontinuity only *parks* a run; a boundary that lands inside the
        // gap window picks it up again.
        let resumed = resumeSuspendedRun(at: now)

        let previous = lastEventAt
        let delta = now.timeIntervalSince(previous)
        lastEventAt = now

        // `>= 0` and not `> 0`: at high rates two boundaries can carry the
        // same timestamp, and that is a continuation worth no time rather than
        // a gap. A negative delta is a clock that moved backwards — a gap.
        if delta >= 0, delta <= Self.maxGapSeconds {
            pendingSeconds += delta
            pendingWords += max(0, wordsAdvanced)
            pendingHoursMask |= 1 << calendar.component(.hour, from: previous)
            lastCreditedAt = previous
            runSeconds += delta
            runWords += max(0, wordsAdvanced)
            if rsvpEnabled { pendingRSVPSeconds += delta }
            accrueFastRun(delta: delta, words: max(0, wordsAdvanced))
        } else if !resumed {
            // A gap: the previous run is over and this boundary starts a new
            // one, contributing no time of its own.
            closeRun()
        }

        if now.timeIntervalSince(lastFlushAt) >= Self.flushInterval {
            flush(at: now)
        }
    }

    /// A seek, a stop, a rate change — anything that means the next word
    /// boundary is not a continuation of the last one.
    ///
    /// It **suspends** the run rather than ending it. `SpeechEngine` stops the
    /// synthesizer for a speed change and for a watchdog restart as well as for
    /// a genuine pause, and closing the run on every stop meant nobody could
    /// ever hold a sustained run through a single speed tweak. If the next
    /// boundary arrives within `maxGapSeconds` the parked run resumes exactly
    /// where it left off (the gap itself earns nothing); later than that and it
    /// closes as it always did — which is the same 5 s rule that defines
    /// "sustained" everywhere else here.
    func noteDiscontinuity() {
        suspendRun()
        lastEventAt = .distantPast
    }

    /// The book just reached its end under its own steam (`finishBook`).
    /// Progress that hits 1.0 because the user seeked there deliberately does
    /// *not* come through here — that is not "finished listening".
    func noteBookFinished(at now: Date) {
        noteBookFinished(pages: currentBookPages,
                         words: currentBook?.totalWords ?? 0,
                         startedOn: currentBook?.firstListenedAt,
                         at: now,
                         resumedFromProgress: currentBookStartProgress)
    }

    /// The pure form, for tests and for callers that have no `Book`.
    ///
    /// `startedOn` nil means "started in this very session" — a book finished
    /// before the first flush had a chance to stamp it. `resumedFromProgress`
    /// is how far in the book already was when it was opened: a legacy book
    /// with no start date that was already half read was plainly not started
    /// today, whatever the missing date implies.
    func noteBookFinished(pages: Int,
                          words: Int,
                          startedOn: Date?,
                          at now: Date,
                          resumedFromProgress: Double = 0) {
        pendingBooksFinished += 1
        pendingFinishedPages = max(pendingFinishedPages, max(0, pages))
        pendingFinishedWords = max(pendingFinishedWords, max(0, words))
        let startDay = calendar.startOfDay(for: startedOn ?? now)
        if startDay == calendar.startOfDay(for: now),
           resumedFromProgress <= Self.oneSittingMaxResumeProgress {
            pendingOneDayFinish = true
        }
        flush(at: now)
    }

    // MARK: - Flushing

    /// Writes whatever has accumulated into today's row and re-evaluates the
    /// catalog. Cheap and safe to call when there is nothing pending.
    func flush() { flush(at: clock()) }

    func flush(at now: Date) {
        harvestRun()
        lastFlushAt = now

        let seconds = pendingSeconds
        let words = pendingWords
        let rsvp = pendingRSVPSeconds
        let finished = pendingBooksFinished
        let topWPM = pendingTopWPM
        let fastRun = pendingFastRunSeconds
        let finishedPages = pendingFinishedPages
        let finishedWords = pendingFinishedWords
        let oneDay = pendingOneDayFinish
        let hours = pendingHoursMask
        resetPending()

        let hasSomething = seconds > 0 || words > 0 || finished > 0 || rsvp > 0
            || topWPM > 0 || fastRun > 0 || oneDay
        guard hasSomething else { return }

        guard let context else {
            logger.debug("Stats flush dropped: no model context attached.")
            return
        }

        // Listening is filed under the day it was *heard* on. They differ only
        // when the flush falls on the far side of midnight from the seconds it
        // is writing — but that is exactly the case that costs a streak day.
        let attribution = (seconds > 0 && lastCreditedAt > .distantPast) ? lastCreditedAt : now

        if seconds > 0, let book = currentBook, book.firstListenedAt == nil {
            book.firstListenedAt = now
        }

        let day = listeningDay(for: attribution, in: context)
        day.seconds += seconds
        day.words += words
        day.rsvpSeconds += rsvp
        day.booksFinished += finished
        day.topWPM = max(day.topWPM, topWPM)
        day.fastRunSeconds = max(day.fastRunSeconds, fastRun)
        day.maxFinishedBookPages = max(day.maxFinishedBookPages, finishedPages)
        day.maxFinishedBookWords = max(day.maxFinishedBookWords, finishedWords)
        day.finishedBookInOneDay = day.finishedBookInOneDay || oneDay
        day.hoursMask |= hours

        do {
            try context.save()
        } catch {
            // Losing a minute of statistics is never worth interrupting
            // playback, but it mustn't vanish without trace either.
            logger.error("Couldn't save listening stats: \(error.localizedDescription, privacy: .public)")
        }

        evaluateAchievements(at: now, in: context)
    }

    private func resetPending() {
        pendingSeconds = 0
        pendingWords = 0
        pendingRSVPSeconds = 0
        pendingBooksFinished = 0
        pendingTopWPM = 0
        pendingFastRunSeconds = 0
        pendingFinishedPages = 0
        pendingFinishedWords = 0
        pendingOneDayFinish = false
        pendingHoursMask = 0
    }

    // MARK: - Runs

    /// Folds the run in progress into the pending maxima *without* ending it,
    /// so a run that spans several flushes is still measured as one run.
    private func harvestRun() {
        guard runSeconds >= Self.sustainedRunMinimumSeconds, runWords > 0 else { return }
        let wpm = Double(runWords) / runSeconds * 60
        if wpm > pendingTopWPM { pendingTopWPM = wpm }
    }

    /// Parks the live run, keeping everything it has earned. A second
    /// suspension with nothing live (two stops in a row) leaves the first
    /// parked run — and its timestamp — alone.
    private func suspendRun() {
        harvestRun()
        guard runSeconds > 0 || runWords > 0 || fastRunSeconds > 0 else { return }
        suspendedRun = SuspendedRun(seconds: runSeconds,
                                    words: runWords,
                                    fastSeconds: fastRunSeconds,
                                    fastWords: fastRunWords,
                                    at: lastEventAt)
        clearRun()
    }

    /// Takes the parked run back if `now` is inside the gap window. Consumes
    /// the parked run either way — one chance, then it is over.
    @discardableResult
    private func resumeSuspendedRun(at now: Date) -> Bool {
        guard let parked = suspendedRun else { return false }
        suspendedRun = nil
        let gap = now.timeIntervalSince(parked.at)
        guard gap >= 0, gap <= Self.maxGapSeconds else { return false }
        runSeconds = parked.seconds
        runWords = parked.words
        fastRunSeconds = parked.fastSeconds
        fastRunWords = parked.fastWords
        return true
    }

    private func closeRun() {
        harvestRun()
        suspendedRun = nil
        clearRun()
    }

    private func clearRun() {
        runSeconds = 0
        runWords = 0
        fastRunSeconds = 0
        fastRunWords = 0
    }

    /// The fast run is what "Speed Reader" is scored on, so it is judged on the
    /// rate the synthesizer actually delivered, not the one the slider asked
    /// for — the same words-over-seconds measurement `harvestRun` uses for
    /// `topWPM`. The nominal setting is only the entry condition, holding the
    /// window open for the few seconds it takes before there is anything to
    /// measure.
    private func accrueFastRun(delta: Double, words: Int) {
        guard currentWPM >= AchievementCatalog.fastWPM else {
            fastRunSeconds = 0
            fastRunWords = 0
            return
        }
        fastRunSeconds += delta
        fastRunWords += words
        // Nothing is banked until there is enough of a window to measure: a
        // fast run shorter than that is worth nothing against a ten-minute
        // target anyway, and banking it would leave a few stray seconds behind
        // every time the measurement contradicts the slider.
        guard fastRunSeconds >= Self.measuredRateMinimumSeconds else { return }
        let measured = Double(fastRunWords) / fastRunSeconds * 60
        guard measured >= AchievementCatalog.fastWPM else {
            fastRunSeconds = 0
            fastRunWords = 0
            return
        }
        if fastRunSeconds > pendingFastRunSeconds { pendingFastRunSeconds = fastRunSeconds }
    }

    private func listeningDay(for now: Date, in context: ModelContext) -> ListeningDay {
        let key = calendar.startOfDay(for: now)
        var descriptor = FetchDescriptor<ListeningDay>(predicate: #Predicate { $0.day == key })
        descriptor.fetchLimit = 1
        if let existing = (try? context.fetch(descriptor))?.first { return existing }
        let created = ListeningDay(day: key)
        context.insert(created)
        return created
    }

    // MARK: - Achievements

    private func evaluateAchievements(at now: Date, in context: ModelContext) {
        var unlocked = unlockedIDs ?? fetchUnlockedIDs(in: context)
        guard unlocked.count < AchievementCatalog.all.count else {
            unlockedIDs = unlocked
            return
        }

        let snapshot = buildSnapshot(at: now, in: context)
        let newly = AchievementCatalog.newlyUnlocked(in: snapshot, given: unlocked)
        guard !newly.isEmpty else {
            unlockedIDs = unlocked
            return
        }

        // The cache was taken before this session's CloudKit merges landed, so
        // "newly" can contain something another device already unlocked. Ask
        // the store again before writing a second row and re-firing a banner
        // for it.
        let stored = fetchUnlockedIDs(in: context)
        unlocked.formUnion(stored)
        let confirmed = newly.filter { !stored.contains($0.id) }
        guard !confirmed.isEmpty else {
            unlockedIDs = unlocked
            return
        }

        for achievement in confirmed {
            context.insert(AchievementState(achievementID: achievement.id, unlockedAt: now))
            unlocked.insert(achievement.id)
        }
        unlockedIDs = unlocked
        do {
            try context.save()
        } catch {
            logger.error("Couldn't save unlocked achievements: \(error.localizedDescription, privacy: .public)")
        }
        show(confirmed)
    }

    private func fetchUnlockedIDs(in context: ModelContext) -> Set<String> {
        let rows = (try? context.fetch(FetchDescriptor<AchievementState>())) ?? []
        return Set(rows.map(\.achievementID))
    }

    /// The snapshot the criteria see. Public so `StatsView` and the tests build
    /// theirs the same way.
    ///
    /// The book side is a `fetchCount` and not a fetch: this runs on every
    /// flush, and materializing the whole library — cover JPEGs included — every
    /// thirty seconds to compute one integer is not a trade worth making.
    func buildSnapshot(at now: Date, in context: ModelContext) -> StatsSnapshot {
        let days = ((try? context.fetch(FetchDescriptor<ListeningDay>())) ?? []).map(\.stat)
        let startedDescriptor = FetchDescriptor<Book>(
            predicate: #Predicate { $0.firstListenedAt != nil })
        let booksStarted = (try? context.fetchCount(startedDescriptor)) ?? 0
        return StatsSnapshot(days: days,
                             booksStarted: booksStarted,
                             today: now,
                             calendar: calendar)
    }

    // MARK: - Banner queue

    /// Several achievements can fall at the same flush (the first ever flush of
    /// a restored library, say). They queue and are shown one at a time, each
    /// for `bannerDuration`, rather than stacking or overwriting each other.
    private func show(_ achievements: [Achievement]) {
        bannerQueue.append(contentsOf: achievements)
        showNextBannerIfIdle()
    }

    private func showNextBannerIfIdle() {
        guard banner == nil, !bannerQueue.isEmpty else { return }
        let next = bannerQueue.removeFirst()
        banner = next
        bannerTask?.cancel()
        bannerTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(Self.bannerDuration * 1_000_000_000))
            guard !Task.isCancelled else { return }
            self?.dismissBanner()
        }
    }

    /// Tapping the banner, or its timer expiring. Immediately shows whatever is
    /// next in the queue.
    func dismissBanner() {
        bannerTask?.cancel()
        bannerTask = nil
        guard banner != nil else { return }
        banner = nil
        showNextBannerIfIdle()
    }

    // MARK: - Test seams

    /// What has been accumulated but not yet written. Tests assert on this;
    /// nothing in the app reads it.
    var pendingForTesting: (seconds: Double, words: Int, rsvpSeconds: Double, topWPM: Double, fastRunSeconds: Double) {
        (pendingSeconds, pendingWords, pendingRSVPSeconds, pendingTopWPM, pendingFastRunSeconds)
    }

    /// The live run, and the hours the pending seconds were heard in. Tests
    /// assert on suspension and resumption through these; nothing in the app
    /// reads them.
    var runForTesting: (seconds: Double, words: Int, fastSeconds: Double, isSuspended: Bool) {
        (runSeconds, runWords, fastRunSeconds, suspendedRun != nil)
    }

    var pendingHoursMaskForTesting: Int { pendingHoursMask }
}
