import XCTest
@testable import Lullaby

/// v1.3 §3: the chapter browser's row model. The view is untested, but
/// everything it *shows* is computed here.
final class ChapterRowsTests: XCTestCase {

    private let chapters = [
        Chapter(index: 0, title: "One", location: 0, length: 100),
        Chapter(index: 1, title: "Two", location: 100, length: 100),
        Chapter(index: 2, title: "Three", location: 200, length: 100)
    ]

    /// Two words per 10 characters, so the arithmetic below is easy to follow.
    private func wordCount(_ range: NSRange) -> Int { range.length / 5 }

    private func rows(currentOffset: Int,
                      secondsPerWord: Double = 0.3,
                      pageLabel: @escaping (Int) -> String? = { _ in nil }) -> [ChapterRow] {
        ChapterRows.make(chapters: chapters,
                         currentOffset: currentOffset,
                         totalLength: 300,
                         secondsPerWord: secondsPerWord,
                         wordCount: wordCount,
                         pageLabel: pageLabel)
    }

    func testStatesSplitAtTheCurrentOffset() {
        let states = rows(currentOffset: 150).map(\.state)
        XCTAssertEqual(states, [.finished, .current, .upcoming])
    }

    func testTheFirstChapterIsCurrentAtTheStartOfTheBook() {
        XCTAssertEqual(rows(currentOffset: 0).map(\.state), [.current, .upcoming, .upcoming])
    }

    func testProgressIsMeasuredInsideTheChapter() {
        let row = rows(currentOffset: 125)[1]
        XCTAssertEqual(row.progress, 0.25, accuracy: 1e-9)
        // Chapters that aren't current still report a sane number.
        XCTAssertEqual(rows(currentOffset: 125)[2].progress, 0, accuracy: 1e-9)
    }

    func testChaptersWithNoLengthRunToTheNextOne() {
        let unsized = [
            Chapter(index: 0, title: "One", location: 0, length: 0),
            Chapter(index: 1, title: "Two", location: 120, length: 0)
        ]
        let made = ChapterRows.make(chapters: unsized,
                                    currentOffset: 130,
                                    totalLength: 300,
                                    secondsPerWord: 0.3,
                                    wordCount: wordCount,
                                    pageLabel: { _ in nil })
        XCTAssertEqual(made.map(\.state), [.finished, .current])
        // The second chapter's span is 120..<300, i.e. 36 words at 0.3 s.
        XCTAssertEqual(made[1].durationLabel, DurationFormatter.compact(36 * 0.3))
    }

    func testDurationUsesTheCurrentPace() {
        // 100 characters -> 20 words; at 0.3 s per word that is 6 s, which
        // rounds up to the smallest unit the formatter has.
        XCTAssertEqual(rows(currentOffset: 0)[0].durationLabel, "1m")
        // Same chapter, a tenth of the speed: 20 words × 3 s = 60 s.
        XCTAssertEqual(rows(currentOffset: 0, secondsPerWord: 3.0)[0].durationLabel, "1m")
        XCTAssertEqual(rows(currentOffset: 0, secondsPerWord: 300)[0].durationLabel, "1h 40m")
    }

    func testUntitledChaptersGetANumber() {
        let blank = [Chapter(index: 0, title: "   ", location: 0, length: 10)]
        let made = ChapterRows.make(chapters: blank,
                                    currentOffset: 0,
                                    totalLength: 10,
                                    secondsPerWord: 0.3,
                                    wordCount: wordCount,
                                    pageLabel: { _ in nil })
        XCTAssertEqual(made[0].title, "Chapter 1")
    }

    // MARK: - Location labels

    func testPDFBooksShowPageNumbers() {
        // `pdfMap` page indices are zero-based; the label is not.
        let labels = rows(currentOffset: 0, pageLabel: { offset in String(offset / 100 + 13) })
            .map(\.locationLabel)
        XCTAssertEqual(labels, ["p. 13", "p. 14", "p. 15"])
    }

    /// A PDF's *printed* page label is frequently neither sequential nor
    /// arabic. Front matter reads "xiv", not "14", and sending a reader to
    /// page 14 of such a book sends them to the wrong place.
    func testPrintedPageLabelsAreShownVerbatim() {
        let labels = rows(currentOffset: 0, pageLabel: { offset in ["xii", "xiii", "1"][offset / 100] })
            .map(\.locationLabel)
        XCTAssertEqual(labels, ["p. xii", "p. xiii", "p. 1"])
    }

    func testBooksWithoutAMapShowPercentages() {
        XCTAssertEqual(rows(currentOffset: 0).map(\.locationLabel), ["0%", "33%", "67%"])
    }

    func testLocationFormatting() {
        XCTAssertEqual(ChapterRowFormat.location(pageLabel: "214", location: 0, totalLength: 100), "p. 214")
        XCTAssertEqual(ChapterRowFormat.location(pageLabel: "xiv", location: 0, totalLength: 100), "p. xiv")
        XCTAssertEqual(ChapterRowFormat.location(pageLabel: nil, location: 37, totalLength: 100), "37%")
        XCTAssertEqual(ChapterRowFormat.location(pageLabel: nil, location: 100, totalLength: 100), "100%")
        XCTAssertEqual(ChapterRowFormat.location(pageLabel: nil, location: 5, totalLength: 0), "")
        // A blank label is not a label.
        XCTAssertEqual(ChapterRowFormat.location(pageLabel: "  ", location: 50, totalLength: 100), "50%")
    }

    func testDurationFormatting() {
        XCTAssertEqual(ChapterRowFormat.duration(0), "—")
        XCTAssertEqual(ChapterRowFormat.duration(-5), "—")
        XCTAssertEqual(ChapterRowFormat.duration(.nan), "—")
        XCTAssertEqual(ChapterRowFormat.duration(45), "1m")
        XCTAssertEqual(ChapterRowFormat.duration(12 * 60), "12m")
        XCTAssertEqual(ChapterRowFormat.duration(3600 + 4 * 60), "1h 04m")
    }

    /// Every duration the app shows rounds up, so the chapter list can never
    /// sum to less than the total the speed row is advertising (v1.5 §F5).
    func testDurationsRoundUpToTheMinute() {
        XCTAssertEqual(ChapterRowFormat.duration(61), "2m")
        XCTAssertEqual(ChapterRowFormat.duration(3_601), "1h 01m")
    }

    // MARK: - Exact figures from the duration model (v1.5 §F3)

    /// When the model has measured a chapter, its seconds are what the row
    /// shows — not words × pace. Asked by *position in the list*, because
    /// `Chapter.index` is whatever the parser that produced it chose.
    func testAMeasuredChapterUsesTheModelsSecondsInsteadOfThePace() {
        let made = ChapterRows.make(chapters: chapters,
                                    currentOffset: 0,
                                    totalLength: 300,
                                    secondsPerWord: 0.3,
                                    wordCount: wordCount,
                                    pageLabel: { _ in nil },
                                    chapterSeconds: { $0 == 1 ? 3_600 : nil })
        XCTAssertEqual(made[0].durationLabel, "1m")      // 20 words × 0.3 s
        XCTAssertEqual(made[1].durationLabel, "1h 00m")  // measured
        XCTAssertEqual(made[2].durationLabel, "1m")
    }
}
