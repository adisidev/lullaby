import Foundation
import XCTest
@testable import Hearsay

/// The clean↔raw machinery on its own, with no PDF in sight: the char-run
/// copier, the furniture detector, and the map's lookups.
final class PDFPositionMapTests: XCTestCase {

    // MARK: - The char-run copier

    /// Cleans a whole string as one block and returns the run.
    private func clean(_ raw: String) -> CleanedRun {
        let ns = raw as NSString
        return PDFTextCleaner.clean(range: NSRange(location: 0, length: ns.length), in: ns)
    }

    /// Every segment must reproduce the raw characters it claims to own,
    /// modulo whitespace normalisation.
    private func assertSegmentsAreFaithful(_ run: CleanedRun,
                                           raw: String,
                                           file: StaticString = #filePath,
                                           line: UInt = #line) {
        let rawNS = raw as NSString
        let cleanNS = run.text as NSString
        var previousCleanEnd = 0
        var previousRawEnd = 0
        for segment in run.segments {
            XCTAssertGreaterThanOrEqual(segment.cleanStart, previousCleanEnd, "segments must not overlap", file: file, line: line)
            XCTAssertGreaterThanOrEqual(segment.rawStart, previousRawEnd, "raw order must be monotonic", file: file, line: line)
            previousCleanEnd = segment.cleanEnd
            previousRawEnd = segment.rawEnd
            XCTAssertLessThanOrEqual(segment.cleanEnd, cleanNS.length, file: file, line: line)
            XCTAssertLessThanOrEqual(segment.rawEnd, rawNS.length, file: file, line: line)
            for offset in 0..<segment.length {
                let cleanChar = cleanNS.character(at: segment.cleanStart + offset)
                let rawChar = rawNS.character(at: segment.rawStart + offset)
                if cleanChar == rawChar { continue }
                // The only permitted substitution is whitespace -> space.
                XCTAssertEqual(cleanChar, 0x20, file: file, line: line)
                XCTAssertTrue(PDFTextCleaner.isWhitespace(rawChar),
                              "clean ' ' must sit on raw whitespace", file: file, line: line)
            }
        }
    }

    func testWhitespaceRunsCollapse() {
        let raw = "  one   two\n\n\nthree  "
        let run = clean(raw)
        XCTAssertEqual(run.text, "one two three")
        assertSegmentsAreFaithful(run, raw: raw)
    }

    func testSingleNewlineKeepsTheRunMappedOneToOne() {
        let raw = "one\ntwo"
        let run = clean(raw)
        XCTAssertEqual(run.text, "one two")
        // A single whitespace character maps 1:1 onto a space, so this is one
        // uninterrupted segment.
        XCTAssertEqual(run.segments.count, 1)
        XCTAssertEqual(run.segments[0], PDFPositionMap.Segment(cleanStart: 0, rawStart: 0, length: 7))
        assertSegmentsAreFaithful(run, raw: raw)
    }

    func testLineBreakHyphensAreRejoinedAndEndTheSegment() {
        let raw = "exam-\nple here"
        let run = clean(raw)
        XCTAssertEqual(run.text, "example here")
        XCTAssertEqual(run.segments.count, 2)
        XCTAssertEqual(run.segments[0], PDFPositionMap.Segment(cleanStart: 0, rawStart: 0, length: 4))
        XCTAssertEqual(run.segments[1].cleanStart, 4)
        XCTAssertEqual(run.segments[1].rawStart, 6)
        assertSegmentsAreFaithful(run, raw: raw)
    }

    func testHyphenationToleratesPaddingAroundTheBreak() {
        XCTAssertEqual(clean("exam-  \n  ple").text, "example")
        XCTAssertEqual(clean("exam-\r\nple").text, "example")
    }

    // MARK: - Dot leaders

    /// Found by the v1.2 corpus: the Constitution Annotated carried 725k
    /// characters of contents-page leader dots into `fullText`, which nothing
    /// speaks and everything counts.
    func testDotLeadersCollapseToASingleSpace() {
        let raw = "Introduction ........................ ix"
        let run = clean(raw)
        XCTAssertEqual(run.text, "Introduction ix")
        assertSegmentsAreFaithful(run, raw: raw)
    }

    func testDotLeaderWithoutSurroundingSpacesStillSeparates() {
        let raw = "Article I....45"
        XCTAssertEqual(clean(raw).text, "Article I 45")
    }

    func testEllipsisIsNotALeader() {
        // Three dots is punctuation; the threshold is four.
        XCTAssertEqual(clean("wait... what").text, "wait... what")
        XCTAssertEqual(clean("wait… what").text, "wait… what")
        // …and since v1.4 a *four*-dot run is punctuation too unless a page
        // number follows it, because "He was gone.... The rest is silence."
        // otherwise loses the full stop that ends the sentence. Six dots is
        // typography by length whatever comes next.
        XCTAssertEqual(clean("wait.... what").text, "wait.... what")
        XCTAssertEqual(clean("wait.... 12").text, "wait 12")
        XCTAssertEqual(clean("wait...... what").text, "wait what")
    }

    func testTrailingAndLeadingLeadersAreDropped() {
        for raw in ["Contents .........",
                    "......... Contents",
                    "Contents  .........",
                    "Contents ..... ..... "] {
            let run = clean(raw)
            XCTAssertEqual(run.text, "Contents", "cleaning “\(raw)”")
            // The whole point: no segment may survive pointing past the text
            // it belongs to.
            assertSegmentsAreFaithful(run, raw: raw)
            for segment in run.segments {
                XCTAssertLessThanOrEqual(segment.cleanEnd, run.utf16Length, "cleaning “\(raw)”")
            }
        }
    }

    func testLeaderWeightCountsMultiDotCharacters() {
        let raw = "Title …… 4"
        // Two ellipsis characters are worth six dots, so they are a leader.
        XCTAssertEqual(clean(raw).text, "Title 4")
        assertSegmentsAreFaithful(clean(raw), raw: raw)
    }

    func testDigitRangesSurviveHyphenation() {
        // The old regex required a letter on both sides; so does the copier.
        XCTAssertEqual(clean("1990-\n1995").text, "1990- 1995")
        XCTAssertEqual(clean("well-known").text, "well-known")
    }

    func testDehyphenatedWordMapsBackOntoARawRangeIncludingTheHyphen() {
        let raw = "exam-\nple here"
        let run = clean(raw)
        let map = PDFPositionMap(pages: [
            PDFPositionMap.Page(pageIndex: 0, cleanStart: 0, cleanLength: run.utf16Length, segments: run.segments)
        ])
        let example = (run.text as NSString).range(of: "example")
        let mapped = map.rawRange(forCleanRange: example)
        XCTAssertEqual(mapped?.pageIndex, 0)
        XCTAssertEqual((raw as NSString).substring(with: mapped!.range), "exam-\nple",
                       "the raw range must span the hyphen and the break")
    }

    func testBlocksAreSeparatedByBlankLines() {
        let blocks = PDFTextCleaner.cleanedBlocks(inPageText: "One line\nsame paragraph\n\nSecond paragraph\n\n\nThird")
        XCTAssertEqual(blocks.map(\.text), ["One line same paragraph", "Second paragraph", "Third"])
    }

    func testDroppedLinesSeparateBlocks() {
        let raw = "Running Header\nBody one.\nBody two."
        let lines = PDFTextCleaner.lines(in: raw as NSString)
        let ranges = PDFTextCleaner.blockRanges(lines: lines, dropped: [0])
        XCTAssertEqual(ranges.count, 1)
        XCTAssertEqual(PDFTextCleaner.clean(range: ranges[0], in: raw as NSString).text,
                       "Body one. Body two.")
    }

    // MARK: - Furniture detection

    func testPageNumberShapes() {
        for line in ["12", "3", "1984", "iv", "xiv", "Page 7", "page 7 of 40",
                     "- 12 -", "— 12 —", "[12]", "· 12 ·", "(12)", "~ 12 ~"] {
            XCTAssertTrue(PDFTextCleaner.isPageNumberLine(line), "\(line) should read as a page number")
        }
        // Roman-numeral matching is case-consistent, so title-case words that
        // happen to use only the letters i v x l c d m are kept.
        for line in ["Chapter 12 begins", "In 1984 the world changed", "12 angry men",
                     "", "The Compleat Reader", "Notes", "Civil", "Mix", "Did"] {
            XCTAssertFalse(PDFTextCleaner.isPageNumberLine(line), "\(line) should be kept")
        }
        // Since v1.4 the ALL-CAPS roman form is not a per-line shape at all.
        // It is ambiguous in a way the lower-case one is not — a book that
        // numbers its poems or its acts numbers them "XVII" — so whether a
        // document's all-caps romans are pagination is decided once, for the
        // whole document, by whether the sequence tracks the pages.
        for line in ["XVII", "XIV", "— XIV —"] {
            XCTAssertFalse(PDFTextCleaner.isPageNumberLine(line),
                           "\(line) is settled by isRomanPagination, not by shape")
            XCTAssertNotNil(PDFTextCleaner.uppercaseRomanValue(ofLine: line))
        }
    }

    func testFurnitureKeyIgnoresDigitsAndSpacing() {
        XCTAssertEqual(PDFTextCleaner.furnitureKey("Chapter 3 · 47"),
                       PDFTextCleaner.furnitureKey("Chapter 5 · 112"))
        XCTAssertEqual(PDFTextCleaner.furnitureKey("  12  "), "")
    }

    func testRecurringHeadersNeedAtLeastThreePages() {
        func page(_ header: String, _ body: String) -> [PDFRawLine] {
            PDFTextCleaner.lines(in: "\(header)\n\(body)\nmore body here\nand a closing line" as NSString)
        }
        let twoPages = [page("A Running Head", "alpha"), page("A Running Head", "bravo")]
        XCTAssertTrue(PDFTextCleaner.droppedIndices(pages: twoPages).allSatisfy(\.isEmpty),
                      "two pages is below the floor of 3")

        let fourPages = [page("A Running Head", "alpha"), page("A Running Head", "bravo"),
                         page("A Running Head", "charlie"), page("A Running Head", "delta")]
        let dropped = PDFTextCleaner.droppedIndices(pages: fourPages)
        XCTAssertTrue(dropped.allSatisfy { $0.contains(0) })
        XCTAssertTrue(dropped.allSatisfy { !$0.contains(1) }, "body must survive")
    }

    func testFurnitureIsOnlyStrippedInsideTheCandidateZone() {
        // "42" sits in the middle of the page, so it is body text.
        let lines = PDFTextCleaner.lines(in: "First line\nSecond line\n42\nFourth line\nFifth line" as NSString)
        let dropped = PDFTextCleaner.droppedIndices(pages: [lines, lines, lines])
        XCTAssertFalse(dropped[0].contains(2))
    }

    // MARK: - Map lookups

    /// pages: 0 -> clean 0..<10 (raw 100..<110), 1 -> clean 12..<22 (raw 5..<15)
    private var twoPageMap: PDFPositionMap {
        PDFPositionMap(pages: [
            .init(pageIndex: 0, cleanStart: 0, cleanLength: 10,
                  segments: [.init(cleanStart: 0, rawStart: 100, length: 10)]),
            .init(pageIndex: 1, cleanStart: 12, cleanLength: 10,
                  segments: [.init(cleanStart: 12, rawStart: 5, length: 10)])
        ])
    }

    func testCleanOffsetResolvesToTheRightPage() {
        let map = twoPageMap
        XCTAssertEqual(map.rawLocation(forCleanOffset: 0)?.pageIndex, 0)
        XCTAssertEqual(map.rawLocation(forCleanOffset: 0)?.rawOffset, 100)
        XCTAssertEqual(map.rawLocation(forCleanOffset: 9)?.rawOffset, 109)
        XCTAssertEqual(map.rawLocation(forCleanOffset: 12)?.pageIndex, 1)
        XCTAssertEqual(map.rawLocation(forCleanOffset: 12)?.rawOffset, 5)
        XCTAssertEqual(map.rawLocation(forCleanOffset: 21)?.rawOffset, 14)
        // The paragraph separator between the pages belongs to the first page.
        XCTAssertEqual(map.rawLocation(forCleanOffset: 10)?.pageIndex, 0)
    }

    func testRangesThatCrossAPageAreClampedToTheStartPage() {
        let mapped = twoPageMap.rawRange(forCleanRange: NSRange(location: 8, length: 8))
        XCTAssertEqual(mapped?.pageIndex, 0)
        XCTAssertEqual(mapped?.range, NSRange(location: 108, length: 2))
    }

    func testReverseMappingSnapsIntoTheNearestSegment() {
        let map = twoPageMap
        XCTAssertEqual(map.cleanOffset(pageIndex: 0, rawOffset: 103), 3)
        // Before the first segment on the page (a stripped header).
        XCTAssertEqual(map.cleanOffset(pageIndex: 0, rawOffset: 20), 0)
        // After the last segment on the page (a stripped footer).
        XCTAssertEqual(map.cleanOffset(pageIndex: 0, rawOffset: 400), 9)
        XCTAssertNil(map.cleanOffset(pageIndex: 7, rawOffset: 0), "unknown page maps nowhere")
    }

    func testEmptyPagesAreSkipped() {
        let map = PDFPositionMap(pages: [
            .init(pageIndex: 0, cleanStart: 0, cleanLength: 0, segments: []),
            .init(pageIndex: 1, cleanStart: 0, cleanLength: 5,
                  segments: [.init(cleanStart: 0, rawStart: 0, length: 5)]),
            .init(pageIndex: 2, cleanStart: 5, cleanLength: 0, segments: [])
        ])
        XCTAssertEqual(map.rawLocation(forCleanOffset: 0)?.pageIndex, 1)
        XCTAssertEqual(map.rawLocation(forCleanOffset: 5)?.pageIndex, 1)
        XCTAssertNil(map.cleanOffset(pageIndex: 0, rawOffset: 0))
        XCTAssertEqual(map.cleanStart(ofPage: 1), 0)
        XCTAssertNil(map.cleanStart(ofPage: 2))
    }

    func testSurvivesEncodingRoundTrip() throws {
        let data = try JSONEncoder().encode(twoPageMap)
        let decoded = try JSONDecoder().decode(PDFPositionMap.self, from: data)
        XCTAssertEqual(decoded, twoPageMap)
    }
}
