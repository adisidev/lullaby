import SwiftData
import XCTest
@testable import Hearsay

/// v1.4 §3: accumulation on the hot path, throttled flushes, the five-second
/// gap rule, and achievements evaluated at flush — all against an injected
/// clock and an in-memory container, so nothing here waits on real time.
@MainActor
final class StatsRecorderTests: XCTestCase {

    /// Mutable "now", handed to the recorder as its clock.
    private final class TestClock {
        var now: Date
        init(_ now: Date) { self.now = now }
    }

    private var utc: Calendar = {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "UTC")!
        return calendar
    }()

    private var container: ModelContainer!
    private var context: ModelContext!
    private var clock: TestClock!
    private var recorder: StatsRecorder!
    /// 2025-06-15, 14:00 UTC.
    private var start: Date { utc.date(from: DateComponents(year: 2025, month: 6, day: 15, hour: 14))! }

    override func setUpWithError() throws {
        try super.setUpWithError()
        container = try ModelContainer(for: Persistence.schema,
                                       configurations: ModelConfiguration(schema: Persistence.schema,
                                                                          isStoredInMemoryOnly: true))
        context = ModelContext(container)
        clock = TestClock(start)
        recorder = StatsRecorder(clock: { [unowned self] in self.clock.now }, calendar: utc)
        recorder.attach(context: context)
    }

    override func tearDown() {
        recorder = nil
        context = nil
        container = nil
        super.tearDown()
    }

    // MARK: - Helpers

    private func days() throws -> [ListeningDay] {
        try context.fetch(FetchDescriptor<ListeningDay>())
    }

    private func today() throws -> ListeningDay? {
        try days().first { $0.day == utc.startOfDay(for: clock.now) }
    }

    private func unlockedIDs() throws -> Set<String> {
        Set(try context.fetch(FetchDescriptor<AchievementState>()).map(\.achievementID))
    }

    /// Speaks `count` boundaries `step` seconds apart, `words` words each.
    @discardableResult
    private func speak(_ count: Int, step: TimeInterval = 1, words: Int = 3) -> Date {
        for _ in 0..<count {
            clock.now = clock.now.addingTimeInterval(step)
            recorder.noteWordBoundary(wordsAdvanced: words, at: clock.now)
        }
        return clock.now
    }

    // MARK: - Accumulation

    func testTheFirstBoundaryAfterSilenceContributesNothing() {
        recorder.noteWordBoundary(wordsAdvanced: 5, at: start)
        XCTAssertEqual(recorder.pendingForTesting.seconds, 0, accuracy: 1e-9)
        XCTAssertEqual(recorder.pendingForTesting.words, 0,
                       "there is no interval to attribute the first word to")
    }

    func testIntervalsBetweenBoundariesAccumulate() {
        speak(5, step: 2, words: 4)
        // Five boundaries: the first opens the run, four intervals of 2 s.
        XCTAssertEqual(recorder.pendingForTesting.seconds, 8, accuracy: 1e-9)
        XCTAssertEqual(recorder.pendingForTesting.words, 16)
    }

    /// The 5 s rule: a pause, a seek or a phone call adds no listening time —
    /// and, crucially, no words either, or a seek across a chapter would
    /// "hear" thousands of them.
    func testGapsOverFiveSecondsAreDiscarded() throws {
        speak(3, step: 2, words: 10)          // 4 s, 20 words

        // 45 s of silence, and the head has moved twelve thousand words: a
        // seek, not listening. Neither the time nor the words count.
        clock.now = clock.now.addingTimeInterval(45)
        recorder.noteWordBoundary(wordsAdvanced: 12_000, at: clock.now)

        speak(2, step: 3, words: 10)          // the run resumes: 6 s, 20 words
        recorder.flush()

        let day = try XCTUnwrap(try today())
        XCTAssertEqual(day.seconds, 10, accuracy: 1e-9)
        XCTAssertEqual(day.words, 40)
    }

    func testExactlyFiveSecondsStillCounts() {
        recorder.noteWordBoundary(wordsAdvanced: 1, at: start)
        recorder.noteWordBoundary(wordsAdvanced: 1, at: start.addingTimeInterval(5))
        XCTAssertEqual(recorder.pendingForTesting.seconds, 5, accuracy: 1e-9)
        recorder.noteWordBoundary(wordsAdvanced: 1, at: start.addingTimeInterval(10.001))
        XCTAssertEqual(recorder.pendingForTesting.seconds, 5, accuracy: 1e-9)
    }

    /// At high rates the synthesizer coalesces callbacks and two can carry the
    /// same instant. That is a continuation worth no time — not a gap.
    func testSimultaneousBoundariesAreAContinuation() {
        recorder.noteWordBoundary(wordsAdvanced: 1, at: start)
        recorder.noteWordBoundary(wordsAdvanced: 2, at: start.addingTimeInterval(2))
        recorder.noteWordBoundary(wordsAdvanced: 3, at: start.addingTimeInterval(2))
        XCTAssertEqual(recorder.pendingForTesting.seconds, 2, accuracy: 1e-9)
        XCTAssertEqual(recorder.pendingForTesting.words, 5)
    }

    func testAnExplicitDiscontinuityKeepsTheTimeAlreadyEarned() {
        speak(4, step: 2, words: 5)           // 6 s, 15 words
        recorder.noteDiscontinuity()
        XCTAssertEqual(recorder.pendingForTesting.seconds, 6, accuracy: 1e-9)
        // The next boundary is a fresh start, so its interval doesn't count.
        clock.now = clock.now.addingTimeInterval(1)
        recorder.noteWordBoundary(wordsAdvanced: 5, at: clock.now)
        XCTAssertEqual(recorder.pendingForTesting.seconds, 6, accuracy: 1e-9)
    }

    // MARK: - Flushing

    func testNothingIsWrittenBeforeTheFlushInterval() throws {
        speak(20, step: 1)                    // 19 s of listening
        XCTAssertTrue(try days().isEmpty, "writes are throttled to one every 30 s")
        XCTAssertEqual(recorder.pendingForTesting.seconds, 19, accuracy: 1e-9)
    }

    func testFlushWritesTheDayRowAfterThirtySeconds() throws {
        speak(40, step: 1, words: 2)
        // One flush, at the 30 s mark; the remaining 9 s are still pending.
        let day = try XCTUnwrap(try today())
        XCTAssertEqual(day.seconds, 30, accuracy: 1e-9)
        XCTAssertEqual(day.words, 60)
        XCTAssertEqual(recorder.pendingForTesting.seconds, 9, accuracy: 1e-9)
    }

    func testPauseFlushesImmediately() throws {
        speak(10, step: 1, words: 3)
        XCTAssertTrue(try days().isEmpty)
        recorder.flush()
        let day = try XCTUnwrap(try today())
        XCTAssertEqual(day.seconds, 9, accuracy: 1e-9)
        XCTAssertEqual(day.words, 27)
        XCTAssertEqual(recorder.pendingForTesting.seconds, 0, accuracy: 1e-9)
    }

    func testFlushingNothingWritesNothing() throws {
        recorder.flush()
        recorder.flush()
        XCTAssertTrue(try days().isEmpty)
    }

    func testAllTheDaysListeningLandsInOneRow() throws {
        speak(10, step: 1)
        recorder.flush()
        recorder.noteDiscontinuity()
        speak(10, step: 1)
        recorder.flush()
        XCTAssertEqual(try days().count, 1)
        XCTAssertEqual(try XCTUnwrap(try today()).seconds, 18, accuracy: 1e-9)
    }

    func testANewDayGetsItsOwnRow() throws {
        speak(10, step: 1)
        recorder.flush()
        clock.now = clock.now.addingTimeInterval(24 * 3600)
        recorder.noteDiscontinuity()
        speak(10, step: 1)
        recorder.flush()
        XCTAssertEqual(try days().count, 2)
    }

    func testTheHourOfListeningIsRecorded() throws {
        speak(10, step: 1)
        recorder.flush()
        // Started at 14:00 UTC and the calendar is UTC.
        XCTAssertEqual(try XCTUnwrap(try today()).hoursMask, 1 << 14)
    }

    /// 23:55 to 23:59 is Monday's listening even if the pause that writes it
    /// falls after midnight — a streak day has been lost to this before.
    func testListeningBeforeMidnightIsCreditedToTheDayItWasHeard() throws {
        let lateNight = utc.date(from: DateComponents(year: 2025, month: 6, day: 15,
                                                      hour: 23, minute: 55))!
        clock.now = lateNight
        speak(60, step: 1)

        // The user pauses twenty minutes into the next day.
        clock.now = utc.date(from: DateComponents(year: 2025, month: 6, day: 16,
                                                  hour: 0, minute: 20))!
        recorder.flush()

        let rows = try days()
        XCTAssertEqual(rows.count, 1)
        XCTAssertEqual(rows[0].day, utc.startOfDay(for: lateNight))
        XCTAssertEqual(rows[0].seconds, 59, accuracy: 1e-9)
        XCTAssertEqual(rows[0].hoursMask, 1 << 23, "the hour it was heard in, not the hour it was written in")
        XCTAssertFalse(try unlockedIDs().contains("night.owl"),
                       "nobody listened after midnight; the flush merely happened to")
    }

    /// The same thing on the hot path: the boundary that arrives on the far
    /// side of midnight flushes the previous day before it joins in.
    func testCrossingMidnightSplitsTheDaysAsItHappens() throws {
        clock.now = utc.date(from: DateComponents(year: 2025, month: 6, day: 15,
                                                  hour: 23, minute: 59, second: 50))!
        speak(5, step: 1)                    // 4 s, all on the 15th

        clock.now = utc.date(from: DateComponents(year: 2025, month: 6, day: 16,
                                                  hour: 0, minute: 0, second: 2))!
        recorder.noteWordBoundary(wordsAdvanced: 3, at: clock.now)
        speak(5, step: 1)                    // 5 s, all on the 16th
        recorder.flush()

        let rows = try days().sorted { $0.day < $1.day }
        XCTAssertEqual(rows.count, 2)
        XCTAssertEqual(rows[0].seconds, 4, accuracy: 1e-9)
        XCTAssertEqual(rows[0].hoursMask, 1 << 23)
        XCTAssertEqual(rows[1].seconds, 5, accuracy: 1e-9)
        XCTAssertEqual(rows[1].hoursMask, 1 << 0)
    }

    /// Listening spread over several hours records all of them, not just the
    /// one the flush landed in.
    func testEveryHourListenedInIsRecorded() throws {
        speak(10, step: 1)                                        // 14:00
        clock.now = clock.now.addingTimeInterval(3600)            // 15:00
        recorder.noteDiscontinuity()
        speak(10, step: 1)
        recorder.flush()
        XCTAssertEqual(try XCTUnwrap(try today()).hoursMask, (1 << 14) | (1 << 15))
    }

    func testNoModelContextIsSurvivable() {
        let orphan = StatsRecorder(clock: { [unowned self] in self.clock.now }, calendar: utc)
        orphan.noteWordBoundary(wordsAdvanced: 3, at: start)
        orphan.noteWordBoundary(wordsAdvanced: 3, at: start.addingTimeInterval(2))
        orphan.flush()   // must not trap
        XCTAssertEqual(orphan.pendingForTesting.seconds, 0, accuracy: 1e-9)
    }

    // MARK: - Rates

    func testSustainedRateNeedsAWholeMinute() throws {
        // 50 s of listening is not a *sustained* measurement.
        speak(50, step: 1, words: 5)
        recorder.flush()
        XCTAssertEqual(try XCTUnwrap(try today()).topWPM, 0, accuracy: 1e-9)

        recorder.noteDiscontinuity()
        speak(120, step: 1, words: 5)   // 119 s, 595 words -> 300 wpm
        recorder.flush()
        XCTAssertEqual(try XCTUnwrap(try today()).topWPM, 300, accuracy: 1.0)
    }

    /// A run that straddles a flush is still one run.
    func testSustainedRateSpansFlushes() throws {
        speak(200, step: 1, words: 5)   // several 30 s flushes, one run
        recorder.flush()
        XCTAssertEqual(try XCTUnwrap(try today()).topWPM, 300, accuracy: 1.0)
    }

    /// Ten words a second is exactly 600 wpm, so the words the boundaries carry
    /// have to back the slider up — see
    /// `testTheFastRunIsGatedOnTheMeasuredRateNotTheSlider`.
    func testFastRunOnlyGrowsWhileTheSpeedIsHighEnough() throws {
        recorder.setSpeed(wpm: 300)
        speak(60, step: 1, words: 10)
        recorder.flush()
        XCTAssertEqual(try XCTUnwrap(try today()).fastRunSeconds, 0, accuracy: 1e-9)

        recorder.setSpeed(wpm: 620)
        speak(100, step: 1, words: 10)
        recorder.flush()
        XCTAssertEqual(try XCTUnwrap(try today()).fastRunSeconds, 100, accuracy: 1e-9)

        // Dropping back below the threshold ends the run; it doesn't extend it.
        recorder.setSpeed(wpm: 400)
        speak(100, step: 1, words: 10)
        recorder.flush()
        XCTAssertEqual(try XCTUnwrap(try today()).fastRunSeconds, 100, accuracy: 1e-9)
    }

    /// The slider is only the entry condition. `topWPM` is measured from the
    /// words actually heard, and so is the run "Speed Reader" is scored on —
    /// otherwise a voice that ignores the rate request hands out the badge.
    func testTheFastRunIsGatedOnTheMeasuredRateNotTheSlider() throws {
        recorder.setSpeed(wpm: 620)
        speak(700, step: 1, words: 3)   // the synthesizer is delivering 180 wpm
        recorder.flush()

        XCTAssertEqual(try XCTUnwrap(try today()).fastRunSeconds, 0, accuracy: 1e-9)
        XCTAssertFalse(try unlockedIDs().contains("speed.600"))
    }

    // MARK: - Suspending and resuming a run

    /// The bug this fixes: `SpeechEngine` restarts the synthesizer to apply a
    /// speed change, and every stop is a discontinuity — so closing the run on
    /// one meant "ten minutes at 600 wpm" quietly meant "ten minutes without
    /// touching anything".
    func testASpeedTweakDoesNotZeroTheFastRun() throws {
        recorder.setSpeed(wpm: 620)
        speak(400, step: 1, words: 10)          // 399 s at a measured 600 wpm
        XCTAssertEqual(recorder.runForTesting.fastSeconds, 399, accuracy: 1e-9)

        // Exactly what the engine does: tell the recorder the new speed, then
        // restart the synthesizer — which stops it first.
        recorder.setSpeed(wpm: 640)
        recorder.noteDiscontinuity()
        XCTAssertTrue(recorder.runForTesting.isSuspended)
        XCTAssertEqual(recorder.runForTesting.fastSeconds, 0, accuracy: 1e-9,
                       "the live run is parked, not still running")

        clock.now = clock.now.addingTimeInterval(2)   // the restart takes a moment
        speak(250, step: 1, words: 10)
        recorder.flush()

        XCTAssertEqual(try XCTUnwrap(try today()).fastRunSeconds, 648, accuracy: 1e-9,
                       "399 s before the tweak plus 249 s after it, as one run")
        XCTAssertTrue(try unlockedIDs().contains("speed.600"))
    }

    func testAPauseLongerThanTheGapStillClosesTheFastRun() throws {
        recorder.setSpeed(wpm: 620)
        speak(400, step: 1, words: 10)
        recorder.noteDiscontinuity()
        clock.now = clock.now.addingTimeInterval(30)   // a real pause
        speak(250, step: 1, words: 10)
        recorder.flush()

        XCTAssertEqual(try XCTUnwrap(try today()).fastRunSeconds, 399, accuracy: 1e-9,
                       "two separate runs, and the longer one is the one recorded")
        XCTAssertFalse(try unlockedIDs().contains("speed.600"))
    }

    /// Two 39 s halves either side of a seek are one 78 s run, which is the
    /// only way a *sustained* rate is ever measured off them.
    func testASuspendedRunResumesAsOneSustainedStretch() throws {
        speak(40, step: 1, words: 5)
        recorder.noteDiscontinuity()
        clock.now = clock.now.addingTimeInterval(3)
        speak(40, step: 1, words: 5)
        recorder.flush()
        XCTAssertEqual(try XCTUnwrap(try today()).topWPM, 300, accuracy: 1.0)
    }

    func testAnInterruptionLongerThanTheGapIsTwoRuns() throws {
        speak(40, step: 1, words: 5)
        recorder.noteDiscontinuity()
        clock.now = clock.now.addingTimeInterval(20)
        speak(40, step: 1, words: 5)
        recorder.flush()
        XCTAssertEqual(try XCTUnwrap(try today()).topWPM, 0, accuracy: 1e-9,
                       "neither half is a whole minute on its own")
    }

    /// The gap the run waited out earns nothing — it is a gap.
    func testResumingCreditsNoTimeForTheGapItself() {
        speak(10, step: 1)
        let before = recorder.pendingForTesting.seconds
        recorder.noteDiscontinuity()
        clock.now = clock.now.addingTimeInterval(4)
        recorder.noteWordBoundary(wordsAdvanced: 3, at: clock.now)
        XCTAssertEqual(recorder.pendingForTesting.seconds, before, accuracy: 1e-9)
        XCTAssertFalse(recorder.runForTesting.isSuspended, "the parked run was taken back")
        XCTAssertEqual(recorder.runForTesting.seconds, 9, accuracy: 1e-9)
    }

    /// Crossing the 600 wpm line is still a real reset, even for a parked run:
    /// the engine sets the speed *before* it restarts the synthesizer.
    func testDroppingBelowTheThresholdResetsAParkedFastRun() throws {
        recorder.setSpeed(wpm: 620)
        speak(400, step: 1, words: 10)
        recorder.noteDiscontinuity()
        recorder.setSpeed(wpm: 300)
        clock.now = clock.now.addingTimeInterval(2)
        recorder.setSpeed(wpm: 620)
        speak(250, step: 1, words: 10)
        recorder.flush()

        XCTAssertEqual(try XCTUnwrap(try today()).fastRunSeconds, 399, accuracy: 1e-9,
                       "the 249 s after the drop start a new fast run")
    }

    func testRSVPTimeIsOnlyCountedWhileRSVPIsOn() throws {
        speak(10, step: 1)
        recorder.setRSVPEnabled(true)
        speak(10, step: 1)
        recorder.setRSVPEnabled(false)
        speak(10, step: 1)
        recorder.flush()
        let day = try XCTUnwrap(try today())
        XCTAssertEqual(day.seconds, 29, accuracy: 1e-9)
        XCTAssertEqual(day.rsvpSeconds, 10, accuracy: 1e-9)
    }

    // MARK: - Books

    func testFinishingABookIncrementsAndFlushes() throws {
        speak(10, step: 1)
        recorder.noteBookFinished(pages: 640, words: 210_000, startedOn: nil, at: clock.now)
        let day = try XCTUnwrap(try today())
        XCTAssertEqual(day.booksFinished, 1)
        XCTAssertEqual(day.maxFinishedBookPages, 640)
        XCTAssertEqual(day.maxFinishedBookWords, 210_000)
        XCTAssertTrue(day.finishedBookInOneDay, "no start date means it started in this session")
    }

    func testABookStartedYesterdayIsNotAOneDayFinish() throws {
        let yesterday = clock.now.addingTimeInterval(-24 * 3600)
        speak(10, step: 1)
        recorder.noteBookFinished(pages: 100, words: 20_000, startedOn: yesterday, at: clock.now)
        XCTAssertFalse(try XCTUnwrap(try today()).finishedBookInOneDay)
        XCTAssertEqual(try XCTUnwrap(try today()).booksFinished, 1)
    }

    func testTheFirstFlushWithTimeStampsTheBook() throws {
        let book = Book(title: "Middlemarch", totalWords: 320_000)
        context.insert(book)
        recorder.beginBook(book, pageCount: 900)
        XCTAssertNil(book.firstListenedAt)

        speak(10, step: 1)
        recorder.flush()
        XCTAssertEqual(book.firstListenedAt, clock.now)

        // It is stamped once, not on every flush.
        let stamped = book.firstListenedAt
        clock.now = clock.now.addingTimeInterval(60)
        recorder.noteDiscontinuity()
        speak(10, step: 1)
        recorder.flush()
        XCTAssertEqual(book.firstListenedAt, stamped)
    }

    /// Books imported before v1.4 have no `firstListenedAt`. Anything already
    /// part-read has plainly been listened to, so opening it stamps the best
    /// date on hand — otherwise "books started" undercounts them forever.
    func testALegacyBookIsStampedWhenItIsOpened() throws {
        let lastRead = clock.now.addingTimeInterval(-30 * 24 * 3600)
        let book = Book(title: "Imported before v1.4",
                        lastReadAt: lastRead,
                        currentOffset: 5_000,
                        totalLength: 10_000)
        context.insert(book)
        recorder.beginBook(book, pageCount: 300)
        XCTAssertEqual(book.firstListenedAt, lastRead)

        let untouched = Book(title: "Never opened")
        context.insert(untouched)
        recorder.beginBook(untouched, pageCount: 10)
        XCTAssertNil(untouched.firstListenedAt, "nothing has been heard from it yet")
    }

    /// …and a legacy book must not hand out "One Sitting" on the strength of a
    /// missing start date. It was half read when it was opened.
    func testFinishingALegacyBookIsNotAOneSittingFinish() throws {
        let book = Book(title: "Half read, long ago", currentOffset: 5_000, totalLength: 10_000)
        context.insert(book)
        recorder.beginBook(book, pageCount: 300)
        speak(10, step: 1)
        recorder.noteBookFinished(at: clock.now)

        let day = try XCTUnwrap(try today())
        XCTAssertEqual(day.booksFinished, 1)
        XCTAssertFalse(day.finishedBookInOneDay)
        XCTAssertFalse(try unlockedIDs().contains("book.oneday"))
    }

    /// The guard is about where the book was *opened*, not how far it got: a
    /// book started at the beginning today is still one sitting.
    func testABookOpenedAtItsStartAndFinishedTodayIsOneSitting() throws {
        let book = Book(title: "Novella", currentOffset: 0, totalLength: 10_000,
                        firstListenedAt: clock.now)
        context.insert(book)
        recorder.beginBook(book, pageCount: 80)
        speak(10, step: 1)
        recorder.noteBookFinished(at: clock.now)
        XCTAssertTrue(try XCTUnwrap(try today()).finishedBookInOneDay)
    }

    func testFinishingUsesTheCurrentBooksPagesAndWords() throws {
        let book = Book(title: "Anathem", totalWords: 340_000, firstListenedAt: clock.now)
        context.insert(book)
        recorder.beginBook(book, pageCount: 981)
        speak(10, step: 1)
        recorder.noteBookFinished(at: clock.now)
        let day = try XCTUnwrap(try today())
        XCTAssertEqual(day.maxFinishedBookPages, 981)
        XCTAssertEqual(day.maxFinishedBookWords, 340_000)
        XCTAssertTrue(day.finishedBookInOneDay)
    }

    // MARK: - Snapshots off the store

    func testSnapshotIsBuiltFromSeededRows() throws {
        let anchor = utc.startOfDay(for: start)
        for offset in 0..<4 {
            let day = utc.date(byAdding: .day, value: -offset, to: anchor)!
            context.insert(ListeningDay(day: day, seconds: 900, words: 2_000,
                                        booksFinished: offset == 0 ? 1 : 0,
                                        topWPM: Double(200 + offset * 10),
                                        hoursMask: 1 << 5))
        }
        // Two mirrored copies of the same day must not double the streak.
        context.insert(ListeningDay(day: anchor, seconds: 60, words: 100))
        let started = Book(title: "Started", firstListenedAt: start)
        context.insert(started)
        context.insert(Book(title: "Never opened"))
        try context.save()

        let snapshot = recorder.buildSnapshot(at: clock.now, in: context)
        XCTAssertEqual(snapshot.days.count, 4)
        XCTAssertEqual(snapshot.totalSeconds, 3_660, accuracy: 1e-9)
        XCTAssertEqual(snapshot.totalWords, 8_100)
        XCTAssertEqual(snapshot.booksFinished, 1)
        XCTAssertEqual(snapshot.booksStarted, 1)
        XCTAssertEqual(snapshot.topSustainedWPM, 230, accuracy: 1e-9)
        XCTAssertEqual(snapshot.currentStreak, 4)
        XCTAssertEqual(snapshot.bestStreak, 4)
        XCTAssertTrue(snapshot.didListen(inHours: 5...5))
        XCTAssertEqual(started.firstListenedAt, start)
    }

    // MARK: - Achievements and the banner

    func testAchievementsUnlockAtFlushAndAreNeverReshown() throws {
        let book = Book(title: "A Book")
        context.insert(book)
        recorder.beginBook(book, pageCount: 12)
        speak(10, step: 1)
        recorder.flush()

        XCTAssertTrue(try unlockedIDs().contains("first.started"))
        XCTAssertEqual(recorder.banner?.id, "first.started")

        // A second flush with the same facts unlocks nothing new and writes no
        // second row.
        let before = try context.fetch(FetchDescriptor<AchievementState>()).count
        recorder.noteDiscontinuity()
        speak(10, step: 1)
        recorder.flush()
        XCTAssertEqual(try context.fetch(FetchDescriptor<AchievementState>()).count, before)
    }

    func testTenMinutesAtSixHundredWordsUnlocksSpeedReader() throws {
        recorder.setSpeed(wpm: 640)
        speak(700, step: 1, words: 10)
        recorder.flush()
        XCTAssertTrue(try unlockedIDs().contains("speed.600"))
        XCTAssertFalse(try unlockedIDs().contains("hours.1"), "700 s is not an hour")
    }

    /// The unlocked-id cache is taken once and then trusted, so an unlock that
    /// arrives from another device mid-session isn't in it. Writing a second
    /// row for it would both duplicate the record and re-fire its banner.
    func testAnUnlockMirroredFromAnotherDeviceIsNotWrittenTwice() throws {
        // A first flush with nothing to win: the cache is now "{}".
        speak(10, step: 1)
        recorder.flush()
        XCTAssertTrue(try unlockedIDs().isEmpty)
        XCTAssertNil(recorder.banner)

        // CloudKit merges the other device's library and its unlock.
        context.insert(AchievementState(achievementID: "first.started", unlockedAt: clock.now))
        context.insert(Book(title: "Read on the phone", firstListenedAt: clock.now))
        try context.save()

        recorder.noteDiscontinuity()
        speak(10, step: 1)
        recorder.flush()

        XCTAssertEqual(try context.fetch(FetchDescriptor<AchievementState>()).count, 1,
                       "the criterion is satisfied, but it was already won")
        XCTAssertNil(recorder.banner)
    }

    func testSeveralUnlocksQueueOneAtATime() throws {
        // A day carried over from another device: enough for several tiers at
        // the first flush of this session.
        context.insert(ListeningDay(day: utc.startOfDay(for: start),
                                    seconds: 40_000, words: 150_000))
        try context.save()

        speak(10, step: 1)
        recorder.flush()

        let unlocked = try unlockedIDs()
        XCTAssertTrue(unlocked.contains("words.10k"))
        XCTAssertTrue(unlocked.contains("words.100k"))
        XCTAssertTrue(unlocked.contains("hours.10"))
        // Only the first is on screen; the rest wait their turn.
        XCTAssertEqual(recorder.banner?.id, "words.10k")

        recorder.dismissBanner()
        XCTAssertEqual(recorder.banner?.id, "words.100k")
        recorder.dismissBanner()
        XCTAssertEqual(recorder.banner?.id, "hours.1")
        recorder.dismissBanner()
        XCTAssertEqual(recorder.banner?.id, "hours.10")
        recorder.dismissBanner()
        XCTAssertNil(recorder.banner, "the queue drains and stays empty")
    }
}
