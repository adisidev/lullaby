import Foundation
import XCTest
@testable import Lullaby

/// D15 — the word-splitting arithmetic behind the coalesced-boundary stepper.
///
/// `AVSpeechSynthesizer` batches word-boundary callbacks at high rates, which
/// is exactly where RSVP lives: one callback covering "the quick brown fox"
/// used to show `the` and silently skip three words. The engine publishes the
/// callback's first word itself and asks this type for the rest.
final class CoalescedWordStepperTests: XCTestCase {

    private let secondsPerWord = 0.25

    // MARK: - Nothing to do

    func testASingleWordCallbackNeedsNoStepper() {
        XCTAssertNil(CoalescedWordStepper.plan(firstWordIndex: 7,
                                               lastWordIndex: 7,
                                               secondsPerWord: secondsPerWord))
    }

    /// Defensive: a callback whose range somehow resolves backwards.
    func testABackwardsRangeNeedsNoStepper() {
        XCTAssertNil(CoalescedWordStepper.plan(firstWordIndex: 7,
                                               lastWordIndex: 3,
                                               secondsPerWord: secondsPerWord))
    }

    func testANonsenseRateProducesNoPlan() {
        for rate in [0.0, -1.0, Double.nan, Double.infinity] {
            XCTAssertNil(CoalescedWordStepper.plan(firstWordIndex: 0,
                                                   lastWordIndex: 5,
                                                   secondsPerWord: rate),
                         "rate \(rate) must not produce a schedule")
        }
    }

    // MARK: - The ordinary coalesced case

    /// Four words in one callback: the first is already on screen, so three
    /// steps follow it, in order, one word apart.
    func testAFourWordCallbackStepsTheRemainingThree() {
        let plan = CoalescedWordStepper.plan(firstWordIndex: 10,
                                             lastWordIndex: 13,
                                             secondsPerWord: secondsPerWord)
        XCTAssertEqual(plan?.wordIndices, [11, 12, 13])
        XCTAssertEqual(plan?.interval ?? 0, secondsPerWord, accuracy: 0.0001)
    }

    func testTwoWordsProduceExactlyOneStep() {
        let plan = CoalescedWordStepper.plan(firstWordIndex: 0,
                                             lastWordIndex: 1,
                                             secondsPerWord: secondsPerWord)
        XCTAssertEqual(plan?.wordIndices, [1])
    }

    /// The steps must land inside the interval the *next* real callback is
    /// due in: the whole batch takes one word-time per word, and the last step
    /// fires just as the following callback arrives.
    func testTheScheduleFitsInsideTheCallbackInterval() throws {
        let plan = try XCTUnwrap(CoalescedWordStepper.plan(firstWordIndex: 0,
                                                           lastWordIndex: 5,
                                                           secondsPerWord: secondsPerWord))
        let total = plan.interval * Double(plan.wordIndices.count)
        let expectedCallbackGap = secondsPerWord * 6
        XCTAssertLessThanOrEqual(total, expectedCallbackGap)
    }

    // MARK: - Clamping

    func testTheIntervalIsFlooredSoStepsStayVisible() {
        // 1200 wpm is 0.05 s per word; the floor is lower still, so this is
        // passed straight through, but a pathological rate is not.
        let fast = CoalescedWordStepper.plan(firstWordIndex: 0, lastWordIndex: 3,
                                             secondsPerWord: 0.0001)
        XCTAssertEqual(fast?.interval ?? 0, CoalescedWordStepper.minimumInterval, accuracy: 0.0001)
    }

    func testTheIntervalIsCappedSoAStaleScheduleCannotLinger() {
        let slow = CoalescedWordStepper.plan(firstWordIndex: 0, lastWordIndex: 3,
                                             secondsPerWord: 30)
        XCTAssertEqual(slow?.interval ?? 0, CoalescedWordStepper.maximumInterval, accuracy: 0.0001)
    }

    /// A voice that reports its entire utterance as one range must not pin the
    /// highlight to a schedule stretching minutes into the future.
    func testTheNumberOfStepsIsCapped() throws {
        let plan = try XCTUnwrap(CoalescedWordStepper.plan(firstWordIndex: 0,
                                                           lastWordIndex: 100_000,
                                                           secondsPerWord: secondsPerWord))
        XCTAssertEqual(plan.wordIndices.count, CoalescedWordStepper.maxSteps)
        XCTAssertEqual(plan.wordIndices.first, 1)
        XCTAssertEqual(plan.wordIndices.last, CoalescedWordStepper.maxSteps)
    }

    func testAnExplicitCapIsHonoured() throws {
        let plan = try XCTUnwrap(CoalescedWordStepper.plan(firstWordIndex: 40,
                                                           lastWordIndex: 90,
                                                           secondsPerWord: secondsPerWord,
                                                           maxSteps: 4))
        XCTAssertEqual(plan.wordIndices, [41, 42, 43, 44])
    }

    func testAZeroCapProducesNoPlan() {
        XCTAssertNil(CoalescedWordStepper.plan(firstWordIndex: 0,
                                               lastWordIndex: 9,
                                               secondsPerWord: secondsPerWord,
                                               maxSteps: 0))
    }

    // MARK: - Continuity with the engine's own bookkeeping

    /// The engine publishes the callback's first word before asking for a plan,
    /// so the plan must never repeat it — a repeated index would make RSVP
    /// flash the same word twice and the highlight stall.
    func testThePlanNeverRepeatsTheWordAlreadyPublished() throws {
        for first in [0, 1, 999] {
            let plan = try XCTUnwrap(CoalescedWordStepper.plan(firstWordIndex: first,
                                                               lastWordIndex: first + 5,
                                                               secondsPerWord: secondsPerWord))
            XCTAssertFalse(plan.wordIndices.contains(first))
            XCTAssertEqual(plan.wordIndices, Array((first + 1)...(first + 5)))
        }
    }
}
