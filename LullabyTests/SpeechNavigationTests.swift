import Foundation
import XCTest
@testable import Lullaby

/// `SpeechEngine`'s navigation, with nothing actually speaking: the clamping
/// behaviour v1.2 §5 requires at the two ends of a book, plus the new
/// paragraph and seconds jumps from §2.
@MainActor
final class SpeechNavigationTests: XCTestCase {

    private func makeContent() -> BookContent {
        let builder = BookContentBuilder()
        builder.beginChapter(title: "One")
        builder.append(paragraph: "Alpha beta gamma delta. Epsilon zeta eta theta.")
        builder.append(paragraph: "Iota kappa lambda mu. Nu xi omicron pi.")
        builder.closeChapter()
        builder.beginChapter(title: "Two")
        builder.append(paragraph: "Rho sigma tau upsilon. Phi chi psi omega.")
        builder.append(paragraph: "Aleph beth gimel daleth. He waw zayin heth.")
        builder.closeChapter()
        return builder.build()
    }

    private func makeEngine() -> SpeechEngine {
        let engine = SpeechEngine()
        engine.load(content: makeContent(),
                    book: nil,
                    modelContext: nil,
                    startOffset: 0,
                    multiplier: 1.0,
                    voiceIdentifier: nil)
        return engine
    }

    // MARK: - Paragraphs

    func testSkipParagraphMovesOneParagraphAtATime() {
        let engine = makeEngine()
        let content = engine.content!
        XCTAssertEqual(content.paragraphs.count, 4)

        engine.skipParagraph(1)
        XCTAssertEqual(engine.currentParagraphIndex, 1)
        engine.skipParagraph(2)
        XCTAssertEqual(engine.currentParagraphIndex, 3)
        engine.skipParagraph(-1)
        XCTAssertEqual(engine.currentParagraphIndex, 2)
    }

    func testSkipParagraphClampsAtBothEnds() {
        let engine = makeEngine()

        engine.skipParagraph(-5)
        XCTAssertEqual(engine.currentParagraphIndex, 0)
        XCTAssertEqual(engine.currentOffset, 0)

        engine.skipParagraph(999)
        XCTAssertEqual(engine.currentParagraphIndex, engine.content!.paragraphs.count - 1)

        engine.skipParagraph(999)
        XCTAssertEqual(engine.currentParagraphIndex, engine.content!.paragraphs.count - 1)
    }

    func testSkipParagraphOnAnUnloadedEngineIsHarmless() {
        let engine = SpeechEngine()
        engine.skipParagraph(1)
        engine.skipSentence(1)
        engine.skipChapter(1)
        engine.skipSeconds(15)
        XCTAssertEqual(engine.currentOffset, 0)
    }

    // MARK: - Sentences and chapters

    func testSkipSentenceAndChapterClampSilently() {
        let engine = makeEngine()

        engine.skipSentence(-10)
        XCTAssertEqual(engine.currentOffset, 0)
        engine.skipSentence(10_000)
        let end = engine.currentOffset
        engine.skipSentence(10_000)
        XCTAssertEqual(engine.currentOffset, end, "no wrap-around at the end of the book")

        engine.skipChapter(-10)
        XCTAssertEqual(engine.currentChapterIndex, 0)
        engine.skipChapter(10)
        XCTAssertEqual(engine.currentChapterIndex, 1)
        engine.skipChapter(10)
        XCTAssertEqual(engine.currentChapterIndex, 1)
    }

    // MARK: - Seconds

    func testSkipSecondsMovesByTheEstimatorsWordRate() {
        let engine = makeEngine()
        let secondsPerWord = engine.secondsPerWord
        XCTAssertGreaterThan(secondsPerWord, 0)

        let words = Int((15.0 / secondsPerWord).rounded())
        engine.skipSeconds(15)
        // The book is far shorter than 15 seconds of speech, so this clamps to
        // the last word — which is the interesting half of the contract.
        XCTAssertGreaterThan(words, engine.totalWords)
        XCTAssertEqual(engine.currentWordIndex, engine.totalWords - 1)

        engine.skipSeconds(-15)
        XCTAssertEqual(engine.currentWordIndex, 0)
        XCTAssertEqual(engine.currentOffset, 0)
    }

    func testSkipSecondsWithinTheBookLandsOnAWordStart() {
        let engine = makeEngine()
        // One word's worth of time, so the jump stays inside the text.
        engine.skipSeconds(engine.secondsPerWord * 3)
        XCTAssertEqual(engine.currentWordIndex, 3)
        XCTAssertEqual(engine.currentWordRange?.location, engine.currentOffset)
    }

    func testSkipZeroSecondsDoesNothing() {
        let engine = makeEngine()
        engine.skipParagraph(2)
        let offset = engine.currentOffset
        engine.skipSeconds(0)
        XCTAssertEqual(engine.currentOffset, offset)
    }

    // MARK: - Words (v1.4 §1: `w` / `b` / `h` / `l`)

    func testSkipWordMovesOneWordAtATime() {
        let engine = makeEngine()
        engine.skipWord(1)
        XCTAssertEqual(engine.currentWordIndex, 1)
        engine.skipWord(3)
        XCTAssertEqual(engine.currentWordIndex, 4)
        engine.skipWord(-2)
        XCTAssertEqual(engine.currentWordIndex, 2)
        XCTAssertEqual(engine.currentWordRange?.location, engine.currentOffset,
                       "the head must land on a word start")
    }

    func testSkipWordClampsAtBothEnds() {
        let engine = makeEngine()
        engine.skipWord(-10)
        XCTAssertEqual(engine.currentWordIndex, 0)
        XCTAssertEqual(engine.currentOffset, 0)

        engine.skipWord(100_000)
        XCTAssertEqual(engine.currentWordIndex, engine.totalWords - 1)
        engine.skipWord(100_000)
        XCTAssertEqual(engine.currentWordIndex, engine.totalWords - 1, "no wrap-around")
    }

    func testSkipZeroWordsDoesNothing() {
        let engine = makeEngine()
        engine.skipWord(5)
        let offset = engine.currentOffset
        engine.skipWord(0)
        XCTAssertEqual(engine.currentOffset, offset)
    }

    /// A count is just a bigger delta, so `3w` has to land where three `w`s do.
    func testACountedWordSkipMatchesRepeatedOnes() {
        let counted = makeEngine()
        counted.skipWord(4)

        let repeated = makeEngine()
        for _ in 0..<4 { repeated.skipWord(1) }

        XCTAssertEqual(counted.currentOffset, repeated.currentOffset)
    }

    // MARK: - Book and paragraph ends (`gg`, `G`, `0`, `$`)

    func testJumpToBookStartAndEnd() {
        let engine = makeEngine()
        engine.jumpToBookEnd()
        XCTAssertEqual(engine.currentWordIndex, engine.totalWords - 1)
        XCTAssertEqual(engine.currentParagraphIndex, engine.content!.paragraphs.count - 1)

        engine.jumpToBookStart()
        XCTAssertEqual(engine.currentOffset, 0)
        XCTAssertEqual(engine.currentWordIndex, 0)
    }

    func testParagraphStartReturnsToTheHeadOfTheCurrentParagraph() {
        let engine = makeEngine()
        engine.skipParagraph(2)
        let start = engine.currentOffset
        engine.skipWord(3)
        XCTAssertGreaterThan(engine.currentOffset, start)

        engine.jumpToParagraphStart()
        XCTAssertEqual(engine.currentOffset, start)
        XCTAssertEqual(engine.currentParagraphIndex, 2)
    }

    /// `$` is the *last word* of the paragraph, not the character after it —
    /// seeking past the end would snap into the next paragraph.
    func testParagraphEndStaysInsideTheParagraph() {
        let engine = makeEngine()
        engine.skipParagraph(1)
        engine.jumpToParagraphEnd()

        let paragraph = engine.content!.paragraphs[1]
        XCTAssertEqual(engine.currentParagraphIndex, 1)
        XCTAssertGreaterThanOrEqual(engine.currentOffset, paragraph.location)
        XCTAssertLessThan(engine.currentOffset, paragraph.range.upperBoundExclusive)
        XCTAssertEqual(engine.currentWordText, "pi", "the paragraph's last word, not the full stop after it")
    }

    func testParagraphStartIsIdempotentAndParagraphEndIsToo() {
        let engine = makeEngine()
        engine.skipParagraph(3)
        engine.jumpToParagraphStart()
        let start = engine.currentOffset
        engine.jumpToParagraphStart()
        XCTAssertEqual(engine.currentOffset, start)

        engine.jumpToParagraphEnd()
        let end = engine.currentOffset
        engine.jumpToParagraphEnd()
        XCTAssertEqual(engine.currentOffset, end)
    }

    func testTheNewJumpsAreHarmlessOnAnUnloadedEngine() {
        let engine = SpeechEngine()
        engine.skipWord(1)
        engine.jumpToBookStart()
        engine.jumpToBookEnd()
        engine.jumpToParagraphStart()
        engine.jumpToParagraphEnd()
        XCTAssertEqual(engine.currentOffset, 0)
    }

    // MARK: - The whole-document estimate (v1.4 §2, v1.5 §F)

    /// The figure comes from `BookDurationModel` now, not from the live
    /// estimator: words × pace, cushioned because nothing has been rendered
    /// yet, and rounded up to the minute because the user would rather be
    /// overestimated. Never *less* than the raw words × pace — that would be
    /// the underestimate this feature exists to rule out.
    func testWholeBookSecondsIsACushionedOverestimateRoundedUpToTheMinute() {
        let engine = makeEngine()
        XCTAssertGreaterThan(engine.totalWords, 0)
        let raw = Double(engine.totalWords) * engine.secondsPerWord
        XCTAssertGreaterThanOrEqual(engine.wholeBookSeconds, raw)
        XCTAssertEqual(engine.wholeBookSeconds.truncatingRemainder(dividingBy: 60), 0, accuracy: 1e-9)
        XCTAssertEqual(engine.wholeBookSeconds,
                       BookDurationMath.roundedUpToMinute(raw * BookDurationMath.samplingCushion),
                       accuracy: 0.0001)
        // And it is not exact until every segment has actually been rendered.
        XCTAssertFalse(engine.isWholeBookDurationExact)
    }

    /// The same figure the speed row shows is what "time left" is measured
    /// against, so the two can never disagree.
    func testTimeLeftAtTheStartIsTheWholeBook() {
        let engine = makeEngine()
        engine.jumpToBookStart()
        XCTAssertEqual(engine.secondsRemaining, engine.wholeBookSeconds, accuracy: 0.0001)
    }

    func testWholeBookSecondsIsZeroWithNothingLoaded() {
        XCTAssertEqual(SpeechEngine().wholeBookSeconds, 0)
    }
}
