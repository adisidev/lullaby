import Foundation
import XCTest
@testable import Hearsay

/// The sleep timer's rules (v1.5 §G1). The engine owns a ticker and a
/// `pause()`; every decision it makes is one of these functions, so all of them
/// are testable without a synthesizer or a clock.
final class SleepTimerTests: XCTestCase {

    private let now = Date(timeIntervalSince1970: 1_700_000_000)

    private func decide(_ mode: SleepTimer.Mode,
                        at offset: TimeInterval = 0,
                        isPlaying: Bool = true,
                        pausedSince: Date? = nil) -> SleepTimer.Decision {
        SleepTimer.decide(mode: mode,
                          now: now.addingTimeInterval(offset),
                          isPlaying: isPlaying,
                          pausedSince: pausedSince)
    }

    // MARK: - The clock

    func testAnUnarmedTimerNeverFires() {
        XCTAssertEqual(decide(.off, at: 100_000), .wait)
    }

    func testAClockTimerWaitsUntilItsDeadline() {
        let mode = SleepTimer.Mode.clock(fireAt: now.addingTimeInterval(900))
        XCTAssertEqual(decide(mode), .wait)
        XCTAssertEqual(decide(mode, at: 899), .wait)
    }

    func testAClockTimerFiresOnItsDeadline() {
        let mode = SleepTimer.Mode.clock(fireAt: now.addingTimeInterval(900))
        XCTAssertEqual(decide(mode, at: 900), .fire)
        XCTAssertEqual(decide(mode, at: 5_000), .fire)
    }

    /// The scenario the timer exists for: you stop touching the device. Pausing
    /// by hand — or by pulling out headphones — must not throw the timer away.
    func testPausingByHandDoesNotCancelAnArmedTimer() {
        let mode = SleepTimer.Mode.clock(fireAt: now.addingTimeInterval(900))
        XCTAssertEqual(decide(mode, at: 60, isPlaying: false, pausedSince: now), .wait)
    }

    /// …but a timer armed on a book that was then never played must not fire in
    /// the middle of the next afternoon.
    func testATimerAbandonedForOverAnHourIsThrownAway() {
        let mode = SleepTimer.Mode.clock(fireAt: now.addingTimeInterval(86_400))
        let pausedSince = now
        XCTAssertEqual(decide(mode, at: SleepTimer.abandonedAfter, isPlaying: false, pausedSince: pausedSince), .wait,
                       "exactly an hour is still inside the window")
        XCTAssertEqual(decide(mode, at: SleepTimer.abandonedAfter + 1, isPlaying: false, pausedSince: pausedSince), .cancel)
    }

    /// Abandonment beats the deadline: a timer that has been idle for hours is
    /// disarmed rather than fired, whatever its own clock says.
    func testAbandonmentWinsOverAnElapsedDeadline() {
        let mode = SleepTimer.Mode.clock(fireAt: now.addingTimeInterval(60))
        XCTAssertEqual(decide(mode, at: 7_200, isPlaying: false, pausedSince: now), .cancel)
    }

    func testPlayingIsNeverAbandoned() {
        let mode = SleepTimer.Mode.clock(fireAt: now.addingTimeInterval(86_400))
        XCTAssertEqual(decide(mode, at: 50_000, isPlaying: true, pausedSince: nil), .wait)
    }

    // MARK: - End of chapter

    /// Not a clock decision at all: it is answered by word boundaries.
    func testEndOfChapterNeverFiresFromTheTicker() {
        XCTAssertEqual(decide(.endOfChapter(chapter: 3), at: 100_000), .wait)
    }

    func testEndOfChapterIsAlsoAbandonedAfterAnHour() {
        XCTAssertEqual(decide(.endOfChapter(chapter: 3),
                              at: 4_000,
                              isPlaying: false,
                              pausedSince: now), .cancel)
    }

    func testTheChapterItWasArmedInDoesNotFire() {
        XCTAssertFalse(SleepTimer.crossedChapter(mode: .endOfChapter(chapter: 2), currentChapter: 2))
    }

    func testLeavingTheChapterFires() {
        XCTAssertTrue(SleepTimer.crossedChapter(mode: .endOfChapter(chapter: 2), currentChapter: 3))
        // Backwards counts too — the head left the chapter either way, and only
        // spoken boundaries ask this question.
        XCTAssertTrue(SleepTimer.crossedChapter(mode: .endOfChapter(chapter: 2), currentChapter: 1))
    }

    /// A book with no chapter structure has nothing to be the end of, and an
    /// unknown current chapter is not evidence of having left one.
    func testAChapterlessBookNeverCrosses() {
        XCTAssertFalse(SleepTimer.crossedChapter(mode: .endOfChapter(chapter: nil), currentChapter: 4))
        XCTAssertFalse(SleepTimer.crossedChapter(mode: .endOfChapter(chapter: 2), currentChapter: nil))
    }

    func testOtherModesNeverCross() {
        XCTAssertFalse(SleepTimer.crossedChapter(mode: .off, currentChapter: 9))
        XCTAssertFalse(SleepTimer.crossedChapter(mode: .clock(fireAt: now), currentChapter: 9))
    }

    // MARK: - What the menu shows

    func testRemainingIsOnlyMeaningfulForAClock() {
        let clock = SleepTimer.remaining(mode: .clock(fireAt: now.addingTimeInterval(120)), now: now)
        XCTAssertEqual(clock ?? -1, 120, accuracy: 0.001)
        XCTAssertNil(SleepTimer.remaining(mode: .off, now: now))
        XCTAssertNil(SleepTimer.remaining(mode: .endOfChapter(chapter: 0), now: now))
    }

    func testRemainingNeverGoesNegative() {
        XCTAssertEqual(SleepTimer.remaining(mode: .clock(fireAt: now.addingTimeInterval(-90)), now: now), 0)
    }

    /// A countdown, so it shows seconds — and rounds *up*, so a timer with 0.4 s
    /// left reads "0:01" rather than "0:00" while still armed.
    func testTheCountdownIsMinutesAndSeconds() {
        XCTAssertEqual(SleepTimer.countdown(0.4), "0:01")
        XCTAssertEqual(SleepTimer.countdown(59), "0:59")
        XCTAssertEqual(SleepTimer.countdown(60), "1:00")
        XCTAssertEqual(SleepTimer.countdown(900), "15:00")
        XCTAssertEqual(SleepTimer.countdown(3_600), "1:00:00")
        XCTAssertEqual(SleepTimer.countdown(3_852), "1:04:12")
        XCTAssertEqual(SleepTimer.countdown(0), "0:00")
        XCTAssertEqual(SleepTimer.countdown(.nan), "0:00")
    }

    func testTheStatusLineSaysWhatIsArmed() {
        XCTAssertEqual(SleepTimer.status(mode: .off, remaining: nil), "Sleep timer off")
        XCTAssertEqual(SleepTimer.status(mode: .clock(fireAt: now), remaining: 4_200),
                       "Sleep timer, 1 hour 10 minutes left")
        XCTAssertEqual(SleepTimer.status(mode: .endOfChapter(chapter: 1), remaining: nil),
                       "Sleep timer, pausing at the end of this chapter")
    }

    func testTheMenuOffersTheFourDurationsAndTheChapter() {
        XCTAssertEqual(SleepTimer.Option.minuteChoices, [5, 15, 30, 60])
        XCTAssertEqual(SleepTimer.Option.minutes(15).title, "15 minutes")
        XCTAssertEqual(SleepTimer.Option.endOfChapter.title, "End of chapter")
        XCTAssertNotEqual(SleepTimer.Option.minutes(5).id, SleepTimer.Option.endOfChapter.id)
    }
}

/// The engine's half: arming, disarming, and the one thing that must always
/// take the timer with it. No audio is involved — nothing here plays.
@MainActor
final class SleepTimerEngineTests: XCTestCase {

    private func makeEngine() -> SpeechEngine {
        let builder = BookContentBuilder()
        builder.beginChapter(title: "One")
        builder.append(paragraph: "Alpha beta gamma delta. Epsilon zeta eta theta.")
        builder.closeChapter()
        builder.beginChapter(title: "Two")
        builder.append(paragraph: "Iota kappa lambda mu. Nu xi omicron pi.")
        builder.closeChapter()
        let engine = SpeechEngine()
        engine.load(content: builder.build(),
                    book: nil,
                    modelContext: nil,
                    startOffset: 0,
                    multiplier: 1.0,
                    voiceIdentifier: nil)
        return engine
    }

    func testNothingIsArmedByDefault() {
        let engine = makeEngine()
        XCTAssertFalse(engine.isSleepTimerArmed)
        XCTAssertNil(engine.sleepSecondsRemaining)
    }

    func testArmingAClockTimerPublishesItsCountdownImmediately() {
        let engine = makeEngine()
        engine.armSleepTimer(.minutes(30))
        XCTAssertTrue(engine.isSleepTimerArmed)
        guard let remaining = engine.sleepSecondsRemaining else { return XCTFail("no countdown") }
        XCTAssertEqual(remaining, 1_800, accuracy: 2)
    }

    /// The menu re-arms rather than stacking timers.
    func testArmingAgainReplacesTheOldTimer() {
        let engine = makeEngine()
        engine.armSleepTimer(.minutes(60))
        engine.armSleepTimer(.minutes(5))
        guard let remaining = engine.sleepSecondsRemaining else { return XCTFail("no countdown") }
        XCTAssertEqual(remaining, 300, accuracy: 2)
    }

    func testEndOfChapterArmsAgainstTheChapterTheHeadIsIn() {
        let engine = makeEngine()
        engine.armSleepTimer(.endOfChapter)
        XCTAssertEqual(engine.sleepTimerMode, .endOfChapter(chapter: 0))
        XCTAssertNil(engine.sleepSecondsRemaining, "an end-of-chapter timer has no countdown")
    }

    func testTurningItOffDisarmsIt() {
        let engine = makeEngine()
        engine.armSleepTimer(.minutes(15))
        engine.cancelSleepTimer()
        XCTAssertFalse(engine.isSleepTimerArmed)
        XCTAssertEqual(engine.sleepTimerMode, .off)
        XCTAssertNil(engine.sleepSecondsRemaining)
    }

    /// The timer dies with the reader (spec G1): nothing about it is persisted,
    /// and it must not survive into the next book the engine loads.
    func testUnloadingTheBookTakesTheTimerWithIt() {
        let engine = makeEngine()
        engine.armSleepTimer(.minutes(15))
        engine.unload()
        XCTAssertFalse(engine.isSleepTimerArmed)
        XCTAssertNil(engine.sleepSecondsRemaining)
    }
}
