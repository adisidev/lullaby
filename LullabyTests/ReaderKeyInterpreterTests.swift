import Foundation
import XCTest
@testable import Lullaby

/// The v1.4 §1 key grammar: counts, two-key sequences, the timeout, Esc, and
/// vim's `0` rule. All pure — no view, no engine.
final class ReaderKeyInterpreterTests: XCTestCase {

    /// A clock the test moves by hand, so the 600 ms timeout can be crossed
    /// without sleeping.
    private final class TestClock {
        var now = Date(timeIntervalSinceReferenceDate: 0)
        func advance(_ seconds: TimeInterval) { now.addTimeInterval(seconds) }
    }

    private func makeInterpreter() -> (ReaderKeyInterpreter, TestClock) {
        let clock = TestClock()
        return (ReaderKeyInterpreter(now: { clock.now }), clock)
    }

    private func type(_ keys: String, into interpreter: ReaderKeyInterpreter) -> [ReaderKeyInterpreter.Outcome] {
        keys.map { interpreter.input($0) }
    }

    // MARK: - Single keys

    func testPlainMotionsResolveWithACountOfOne() {
        let (interpreter, _) = makeInterpreter()
        XCTAssertEqual(interpreter.input("w"), .perform(.command(.nextWord, count: 1)))
        XCTAssertEqual(interpreter.input("b"), .perform(.command(.previousWord, count: 1)))
        XCTAssertEqual(interpreter.input("j"), .perform(.command(.nextSentence, count: 1)))
        XCTAssertEqual(interpreter.input("k"), .perform(.command(.previousSentence, count: 1)))
        XCTAssertEqual(interpreter.input("h"), .perform(.command(.previousWord, count: 1)))
        XCTAssertEqual(interpreter.input("l"), .perform(.command(.nextWord, count: 1)))
        XCTAssertEqual(interpreter.input("J"), .perform(.command(.forwardSeconds, count: 1)))
        XCTAssertEqual(interpreter.input("K"), .perform(.command(.backSeconds, count: 1)))
        XCTAssertEqual(interpreter.input("G"), .perform(.command(.bookEnd, count: 1)))
        XCTAssertEqual(interpreter.input("$"), .perform(.command(.paragraphEnd, count: 1)))
        XCTAssertEqual(interpreter.input(" "), .perform(.command(.playPause, count: 1)))
    }

    func testUnknownKeysFallThrough() {
        let (interpreter, _) = makeInterpreter()
        for character: Character in ["\t", "x", "q", "@"] {
            XCTAssertEqual(interpreter.input(character), .unhandled, "‘\(character)’ should fall through")
        }
    }

    // MARK: - Counts

    func testACountMultipliesTheNextMotion() {
        let (interpreter, _) = makeInterpreter()
        XCTAssertEqual(interpreter.input("3"), .pending)
        XCTAssertEqual(interpreter.input("w"), .perform(.command(.nextWord, count: 3)))
    }

    func testMultiDigitCounts() {
        let (interpreter, _) = makeInterpreter()
        XCTAssertEqual(type("12", into: interpreter), [.pending, .pending])
        XCTAssertEqual(interpreter.input("]"), .perform(.command(.nextChapter, count: 12)))
    }

    /// vim's rule, and the one place the grammar is genuinely ambiguous: `0`
    /// with nothing pending is the start-of-paragraph motion, but `0` after a
    /// digit is just a digit.
    func testZeroIsAMotionOnItsOwnAndADigitInsideACount() {
        let (interpreter, _) = makeInterpreter()
        XCTAssertEqual(interpreter.input("0"), .perform(.command(.paragraphStart, count: 1)))

        XCTAssertEqual(interpreter.input("1"), .pending)
        XCTAssertEqual(interpreter.input("0"), .pending, "0 continues a count rather than firing the motion")
        XCTAssertEqual(interpreter.input("w"), .perform(.command(.nextWord, count: 10)))
    }

    func testACountIsConsumedByTheMotionItPrefixes() {
        let (interpreter, _) = makeInterpreter()
        _ = type("3w", into: interpreter)
        XCTAssertEqual(interpreter.input("w"), .perform(.command(.nextWord, count: 1)),
                       "the count must not stick to the next motion too")
    }

    func testCommandsThatIgnoreACountGetOne() {
        let (interpreter, _) = makeInterpreter()
        _ = interpreter.input("5")
        XCTAssertEqual(interpreter.input("$"), .perform(.command(.paragraphEnd, count: 1)))
        _ = interpreter.input("5")
        XCTAssertEqual(interpreter.input(" "), .perform(.command(.playPause, count: 1)))
    }

    func testCountsAreCappedRatherThanOverflowing() {
        let (interpreter, _) = makeInterpreter()
        _ = type("999999", into: interpreter)
        XCTAssertEqual(interpreter.input("w"), .perform(.command(.nextWord, count: 999)))
    }

    func testAnUnknownKeyThrowsAwayAHalfTypedCount() {
        let (interpreter, _) = makeInterpreter()
        _ = interpreter.input("4")
        XCTAssertEqual(interpreter.input("x"), .unhandled)
        XCTAssertFalse(interpreter.hasPendingInput)
        XCTAssertEqual(interpreter.input("w"), .perform(.command(.nextWord, count: 1)))
    }

    // MARK: - Sequences

    func testGGGoesToTheStartOfTheBook() {
        let (interpreter, _) = makeInterpreter()
        XCTAssertEqual(interpreter.input("g"), .pending)
        XCTAssertEqual(interpreter.input("g"), .perform(.command(.bookStart, count: 1)))
    }

    func testZZRecentres() {
        let (interpreter, _) = makeInterpreter()
        XCTAssertEqual(interpreter.input("z"), .pending)
        XCTAssertEqual(interpreter.input("z"), .perform(.command(.recenter, count: 1)))
    }

    func testAnUnfinishedSequenceCancels() {
        let (interpreter, _) = makeInterpreter()
        XCTAssertEqual(interpreter.input("g"), .pending)
        XCTAssertEqual(interpreter.input("w"), .cancelled(byEscape: false),
                       "gw means nothing; it must not fall through to w")
        XCTAssertFalse(interpreter.hasPendingInput)
    }

    /// The operator path used to hand its count straight to the command,
    /// which let `3gg` and `3zz` smuggle a count past `acceptsCount`.
    func testASequenceCommandThatIgnoresACountStillGetsOne() {
        let (interpreter, _) = makeInterpreter()
        _ = type("3g", into: interpreter)
        XCTAssertEqual(interpreter.input("g"), .perform(.command(.bookStart, count: 1)))

        _ = type("12z", into: interpreter)
        XCTAssertEqual(interpreter.input("z"), .perform(.command(.recenter, count: 1)))
    }

    /// A dead-end sequence and Esc are both "nothing runs", but they are not
    /// the same event: only Esc closes the help overlay and the search field.
    func testADeadSequenceIsCancelledWithoutBeingEscape() {
        let (interpreter, _) = makeInterpreter()
        for sequence in ["gw", "zw", "m]", "''"] {
            let outcomes = type(sequence, into: interpreter)
            XCTAssertEqual(outcomes.last, .cancelled(byEscape: false),
                           "‘\(sequence)’ must not read as an Esc")
            XCTAssertFalse(interpreter.hasPendingInput)
        }
        XCTAssertEqual(interpreter.input(ReaderKeyInterpreter.escape), .cancelled(byEscape: true))
    }

    // MARK: - Marks

    func testSettingAndJumpingToAMark() {
        let (interpreter, _) = makeInterpreter()
        XCTAssertEqual(interpreter.input("m"), .pending)
        XCTAssertEqual(interpreter.input("q"), .perform(.setMark("q")))

        XCTAssertEqual(interpreter.input("'"), .pending)
        XCTAssertEqual(interpreter.input("q"), .perform(.jumpToMark("q")))
    }

    func testAMarkOperatorTakesOnlyLowercaseLetters() {
        let (interpreter, _) = makeInterpreter()
        _ = interpreter.input("m")
        XCTAssertEqual(interpreter.input("]"), .cancelled(byEscape: false))
        _ = interpreter.input("m")
        XCTAssertEqual(interpreter.input("Q"), .cancelled(byEscape: false))
        _ = interpreter.input("m")
        XCTAssertEqual(interpreter.input("4"), .cancelled(byEscape: false))
    }

    /// The letters belong to `PDFView` right up until `m` or `'` is pressed —
    /// this is why `ReaderPDFView` asks the interpreter and not the static
    /// table.
    func testLettersAreOwnedOnlyWhileAMarkOperatorIsPending() {
        let (interpreter, _) = makeInterpreter()
        XCTAssertFalse(interpreter.owns("q"))
        XCTAssertFalse(interpreter.owns("a"))

        _ = interpreter.input("m")
        XCTAssertTrue(interpreter.owns("q"))
        XCTAssertTrue(interpreter.owns("a"))

        _ = interpreter.input("q")
        XCTAssertFalse(interpreter.owns("q"))
    }

    func testTheTableKeysAreAlwaysOwnedAndDigitsWithThem() {
        let (interpreter, _) = makeInterpreter()
        for character: Character in [" ", "w", "b", "j", "k", "h", "l", "J", "K", "G", "$",
                                     "{", "}", "[", "]", "(", ")", "=", "-", "/", "n", "N",
                                     ".", "?", "g", "z", "m", "'",
                                     "0", "1", "5", "9"] {
            XCTAssertTrue(interpreter.owns(character), "‘\(character)’ should be owned")
        }
        for character: Character in ["\t", "x", "q", "@", "Z"] {
            XCTAssertFalse(interpreter.owns(character), "‘\(character)’ should fall through")
        }
    }

    // MARK: - Timeout and Esc

    func testPendingStateExpiresAfterTheTimeout() {
        let (interpreter, clock) = makeInterpreter()
        XCTAssertEqual(interpreter.input("3"), .pending)
        clock.advance(ReaderKeyInterpreter.pendingTimeout + 0.05)
        XCTAssertFalse(interpreter.hasPendingInput)
        XCTAssertEqual(interpreter.input("w"), .perform(.command(.nextWord, count: 1)))
    }

    func testPendingStateSurvivesInsideTheTimeout() {
        let (interpreter, clock) = makeInterpreter()
        _ = interpreter.input("3")
        clock.advance(ReaderKeyInterpreter.pendingTimeout / 2)
        XCTAssertTrue(interpreter.hasPendingInput)
        XCTAssertEqual(interpreter.input("w"), .perform(.command(.nextWord, count: 3)))
    }

    func testEachKeystrokeRestartsTheTimeoutClock() {
        let (interpreter, clock) = makeInterpreter()
        _ = interpreter.input("1")
        clock.advance(ReaderKeyInterpreter.pendingTimeout * 0.75)
        _ = interpreter.input("2")
        clock.advance(ReaderKeyInterpreter.pendingTimeout * 0.75)
        XCTAssertEqual(interpreter.input("w"), .perform(.command(.nextWord, count: 12)))
    }

    func testAnOperatorAlsoExpires() {
        let (interpreter, clock) = makeInterpreter()
        _ = interpreter.input("m")
        clock.advance(ReaderKeyInterpreter.pendingTimeout + 0.05)
        XCTAssertFalse(interpreter.owns("q"), "the mark letters go back to the PDF view")
        XCTAssertEqual(interpreter.input("w"), .perform(.command(.nextWord, count: 1)))
    }

    func testEscapeCancelsWhateverIsHalfTyped() {
        let (interpreter, _) = makeInterpreter()
        _ = type("3", into: interpreter)
        XCTAssertEqual(interpreter.input(ReaderKeyInterpreter.escape), .cancelled(byEscape: true))
        XCTAssertFalse(interpreter.hasPendingInput)
        XCTAssertEqual(interpreter.input("w"), .perform(.command(.nextWord, count: 1)))

        _ = interpreter.input("m")
        XCTAssertEqual(interpreter.input(ReaderKeyInterpreter.escape), .cancelled(byEscape: true))
        XCTAssertFalse(interpreter.hasPendingInput)
    }

    func testEscapeWithNothingPendingIsStillCancelled() {
        let (interpreter, _) = makeInterpreter()
        XCTAssertEqual(interpreter.input(ReaderKeyInterpreter.escape), .cancelled(byEscape: true))
    }

    func testPendingDescriptionTracksWhatWasTyped() {
        let (interpreter, clock) = makeInterpreter()
        XCTAssertNil(interpreter.pendingDescription)
        _ = type("12", into: interpreter)
        XCTAssertEqual(interpreter.pendingDescription, "12")
        _ = interpreter.input("m")
        XCTAssertEqual(interpreter.pendingDescription, "12m")
        clock.advance(ReaderKeyInterpreter.pendingTimeout + 0.05)
        XCTAssertNil(interpreter.pendingDescription)
    }

    // MARK: - Repeat

    func testOnlyMotionsAreRepeatable() {
        XCTAssertTrue(ReaderKeyInterpreter.Action.command(.nextWord, count: 3).isRepeatable)
        XCTAssertTrue(ReaderKeyInterpreter.Action.command(.bookEnd, count: 1).isRepeatable)
        XCTAssertTrue(ReaderKeyInterpreter.Action.jumpToMark("a").isRepeatable)
        XCTAssertFalse(ReaderKeyInterpreter.Action.setMark("a").isRepeatable)
        XCTAssertFalse(ReaderKeyInterpreter.Action.command(.playPause, count: 1).isRepeatable)
        XCTAssertFalse(ReaderKeyInterpreter.Action.command(.repeatLast, count: 1).isRepeatable,
                       "`.` repeating itself would loop forever")
        XCTAssertFalse(ReaderKeyInterpreter.Action.command(.toggleHelp, count: 1).isRepeatable)
        XCTAssertFalse(ReaderKeyInterpreter.Action.command(.openSearch, count: 1).isRepeatable)
    }

    // MARK: - Auto-repeat

    /// Holding a key must keep *moving* but must not keep *toggling*: at the
    /// system repeat rate a held space machine-guns play/pause.
    func testOnlyCumulativeActionsAutorepeat() {
        XCTAssertTrue(ReaderKeyInterpreter.Action.command(.nextWord, count: 1).allowsAutorepeat)
        XCTAssertTrue(ReaderKeyInterpreter.Action.command(.nextChapter, count: 3).allowsAutorepeat)
        XCTAssertTrue(ReaderKeyInterpreter.Action.command(.speedUp, count: 1).allowsAutorepeat)
        XCTAssertTrue(ReaderKeyInterpreter.Action.command(.searchNext, count: 1).allowsAutorepeat)

        XCTAssertFalse(ReaderKeyInterpreter.Action.command(.playPause, count: 1).allowsAutorepeat)
        XCTAssertFalse(ReaderKeyInterpreter.Action.command(.toggleHelp, count: 1).allowsAutorepeat)
        XCTAssertFalse(ReaderKeyInterpreter.Action.command(.openSearch, count: 1).allowsAutorepeat)
        XCTAssertFalse(ReaderKeyInterpreter.Action.command(.recenter, count: 1).allowsAutorepeat)
        XCTAssertFalse(ReaderKeyInterpreter.Action.command(.repeatLast, count: 1).allowsAutorepeat)
        XCTAssertFalse(ReaderKeyInterpreter.Action.setMark("a").allowsAutorepeat)
        XCTAssertFalse(ReaderKeyInterpreter.Action.jumpToMark("a").allowsAutorepeat)
    }
}
