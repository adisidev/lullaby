import CoreGraphics
import XCTest
@testable import Hearsay

/// The four per-character and per-document rules of the cleaner that the corpus
/// caught out (v1.4): dot leaders, all-caps roman numerals, the three hyphens,
/// and the five line breaks. Everything here is driven directly, without a
/// PDF — these are decisions about characters, and a fixture PDF would only be
/// a slower way of writing the same strings down.
final class PDFTextCleanerRulesTests: XCTestCase {

    /// A whole string through the char-run copier, as a page with one block.
    private func cleaned(_ raw: String) -> String {
        let ns = raw as NSString
        return PDFTextCleaner.clean(range: NSRange(location: 0, length: ns.length), in: ns).text
    }

    // MARK: - Leaders

    /// The Statistical Abstract sets its leaders as single dots a space apart —
    /// 719,228 of them, which is 1.35 million characters of `fullText` that are
    /// never spoken and that the progress bar and the ETA divided by.
    func testSpacedLeadersCollapse() {
        XCTAssertEqual(cleaned("Total. . . . . 37,606"), "Total 37,606")
        XCTAssertEqual(cleaned("50 to 54 years old . . . . . . . 21,761"),
                       "50 to 54 years old 21,761")
        XCTAssertEqual(cleaned("Total.\t.\t.\t.\t. 12"), "Total 12", "tabs are gaps too")
        XCTAssertEqual(cleaned("Under 5 years .  .  .  .  .  . 21,100"), "Under 5 years 21,100",
                       "two spaces between dots is still one leader")
    }

    /// …and Chicago's elided sentence is four dots, spaced, which is why the
    /// bar for a spaced run is five and not four.
    func testAFourDotSpacedEllipsisInProseSurvives() {
        let quoted = "\u{201C}He was gone . . . . and nobody spoke.\u{201D}"
        XCTAssertEqual(cleaned(quoted), quoted)
    }

    func testThreeSpacesBreakALeaderRun() {
        // The dots survive as punctuation; only the whitespace runs collapse,
        // which they would anywhere. `maximumLeaderGap` is two.
        XCTAssertEqual(cleaned("Total.   .   .   .   . 5"), "Total. . . . . 5")
        XCTAssertNil(PDFTextCleaner.leaderRunEnd(from: 5,
                                                 limit: ("Total.   .   . 5" as NSString).length,
                                                 in: "Total.   .   . 5" as NSString))
    }

    func testLettersBetweenDotsAreNotALeader() {
        XCTAssertEqual(cleaned("Washington, D. C. and S. C."), "Washington, D. C. and S. C.")
    }

    func testANewlineBreaksALeaderRun() {
        XCTAssertEqual(cleaned("Chapter . .\n. . . 9"), "Chapter . . . . . 9")
    }

    /// A contiguous run of four is the ambiguous case, and only what follows it
    /// can settle the question. Both of these are real shapes.
    func testAShortContiguousRunIsALeaderOnlyWhenAPageNumberFollowsIt() {
        XCTAssertEqual(cleaned("Introduction .... 9"), "Introduction 9")
        XCTAssertEqual(cleaned("Preface .... xiv"), "Preface xiv")
        XCTAssertEqual(cleaned("Appendix .... XIV"), "Appendix XIV")
        XCTAssertEqual(cleaned("Table 3 .... 1,204"), "Table 3 1,204")

        let prose = "He was gone.... The rest is silence."
        XCTAssertEqual(cleaned(prose), prose, "a four-dot ellipsis must keep its full stop")
        let midSentence = "and then.... he left"
        XCTAssertEqual(cleaned(midSentence), midSentence)
    }

    func testALongContiguousRunIsALeaderWhateverFollowsIt() {
        XCTAssertEqual(cleaned("He was gone....... The rest is silence."),
                       "He was gone The rest is silence.")
        XCTAssertEqual(cleaned("Introduction .......... ix"), "Introduction ix")
    }

    func testALeaderThatEndsTheBlockTrailsNothing() {
        XCTAssertEqual(cleaned("Contents ........."), "Contents")
        XCTAssertEqual(cleaned("Contents \u{2026}\u{2026}"), "Contents", "two ellipsis characters are six dots")
    }

    func testLeaderRunEndPointsPastTheLastDotAndNotPastTheGap() {
        let raw = "a. . . . . b" as NSString
        let end = PDFTextCleaner.leaderRunEnd(from: 1, limit: raw.length, in: raw)
        XCTAssertEqual(end, 10, "the run ends on its last dot, never on the space after it")
        XCTAssertEqual(raw.substring(with: NSRange(location: 1, length: 9)), ". . . . .")
    }

    func testOrdinaryPunctuationIsNeverALeader() {
        for text in ["Wait...", "Wait…", "a. b. c.", "1.2.3.4", "..."] {
            XCTAssertNil(PDFTextCleaner.leaderRunEnd(from: (text as NSString).range(of: ".").location,
                                                     limit: (text as NSString).length,
                                                     in: text as NSString),
                         "“\(text)” was read as a leader")
        }
    }

    // MARK: - Roman numerals

    func testRomanValueParsesBothNotations() {
        XCTAssertEqual(PDFTextCleaner.romanValue("I"), 1)
        XCTAssertEqual(PDFTextCleaner.romanValue("IV"), 4)
        XCTAssertEqual(PDFTextCleaner.romanValue("IIII"), 4, "old books and clock faces write it")
        XCTAssertEqual(PDFTextCleaner.romanValue("IX"), 9)
        XCTAssertEqual(PDFTextCleaner.romanValue("XIV"), 14)
        XCTAssertEqual(PDFTextCleaner.romanValue("XXVIII"), 28)
        XCTAssertEqual(PDFTextCleaner.romanValue("MCMXCIV"), 1994)
    }

    func testRomanValueRejectsWhatIsNotOne() {
        XCTAssertNil(PDFTextCleaner.romanValue(""))
        XCTAssertNil(PDFTextCleaner.romanValue("Hello"))
        XCTAssertNil(PDFTextCleaner.romanValue("XI4"))
        XCTAssertNil(PDFTextCleaner.romanValue(String(repeating: "M", count: 20)))
    }

    func testUppercaseRomanValueIsCaseSensitiveAndUndecorates() {
        XCTAssertEqual(PDFTextCleaner.uppercaseRomanValue(ofLine: "XIV"), 14)
        XCTAssertEqual(PDFTextCleaner.uppercaseRomanValue(ofLine: "  XXVIII  "), 28)
        XCTAssertEqual(PDFTextCleaner.uppercaseRomanValue(ofLine: "— XIV —"), 14)
        XCTAssertEqual(PDFTextCleaner.uppercaseRomanValue(ofLine: "[ XIV ]"), 14)
        XCTAssertNil(PDFTextCleaner.uppercaseRomanValue(ofLine: "xiv"), "lower case is a folio, not this")
        XCTAssertNil(PDFTextCleaner.uppercaseRomanValue(ofLine: "Chapter XIV"))
    }

    func testRomanPaginationNeedsTheSequenceToTrackThePages() {
        XCTAssertTrue(PDFTextCleaner.isRomanPagination([(2, 1), (3, 2), (4, 3), (5, 4)]),
                      "a front-matter folio run advances with the pages")
        XCTAssertTrue(PDFTextCleaner.isRomanPagination([(2, 1), (3, 2), (4, 3), (5, 4), (6, 5), (9, 6)]),
                      "one page out of six may miss its folio")
        // Crane's poem numbers, as they actually fall in *The Black Riders*.
        XCTAssertFalse(PDFTextCleaner.isRomanPagination(
            [(7, 13), (10, 21), (13, 28), (14, 30), (18, 39), (19, 43), (21, 49), (23, 52)]),
                       "poem numbers advance with the poems, not the pages")
        XCTAssertFalse(PDFTextCleaner.isRomanPagination([(1, 1), (2, 2)]),
                       "two samples are not a sequence")
        XCTAssertFalse(PDFTextCleaner.isRomanPagination([]))
    }

    /// A page of lines with no geometry at all, so the string-order candidate
    /// zone (first two and last two non-blank lines) is the one under test.
    private func linedPage(_ texts: [String]) -> [PDFRawLine] {
        var lines: [PDFRawLine] = []
        var location = 0
        for text in texts {
            let length = (text as NSString).length
            lines.append(PDFRawLine(range: NSRange(location: location, length: length), text: text))
            location += length + 1
        }
        return lines
    }

    private func romanDocument(values: [Int], prose: (Int) -> String) -> [[PDFRawLine]] {
        values.enumerated().map { pageIndex, value in
            let numeral = ["", "I", "II", "III", "IV", "V", "VI", "VII", "VIII", "IX", "X",
                           "XI", "XII", "XIII", "XIV", "XV", "XVI", "XVII", "XVIII", "XIX", "XX",
                           "XXI", "XXII", "XXIII", "XXIV", "XXV", "XXVI", "XXVII", "XXVIII"][value]
            return linedPage([numeral] + (0..<6).map { prose(pageIndex * 10 + $0) })
        }
    }

    private static let words = ["alpha", "bravo", "charlie", "delta", "echo", "foxtrot", "golf",
                                "hotel", "india", "juliett", "kilo", "lima", "mike", "november",
                                "oscar", "papa", "quebec", "romeo", "sierra", "tango"]

    private func prose(_ n: Int) -> String {
        let a = Self.words[n % Self.words.count]
        let b = Self.words[(n / Self.words.count) % Self.words.count]
        return "The \(a) \(b) line sat quietly in its own place upon the page."
    }

    func testAnUppercaseRomanFolioSequenceIsStripped() {
        // Eight front-matter pages numbered I…VIII, one per page.
        let pages = romanDocument(values: Array(1...8)) { prose($0) }
        let dropped = PDFTextCleaner.droppedIndices(pages: pages)
        for pageIndex in pages.indices {
            XCTAssertTrue(dropped[pageIndex].contains(0),
                          "page \(pageIndex): a genuine roman folio must still be stripped")
        }
    }

    func testUppercaseRomanPoemNumbersAreKept() {
        // Crane's shape: the numbers advance faster than the pages do.
        let pages = romanDocument(values: [3, 6, 9, 12, 15, 18, 21, 24]) { prose($0) }
        let dropped = PDFTextCleaner.droppedIndices(pages: pages)
        for pageIndex in pages.indices {
            XCTAssertFalse(dropped[pageIndex].contains(0),
                           "page \(pageIndex): a poem number is body text")
        }
    }

    func testLowercaseRomanFoliosAreStillStrippedOnSight() {
        // No sequence evidence at all — three unrelated pages — and they go
        // anyway, because a lower-case roman line has no other reading.
        let pages = [linedPage(["iv"] + (0..<6).map { prose($0) }),
                     linedPage(["xxvii"] + (0..<6).map { prose(20 + $0) }),
                     linedPage(["ix"] + (0..<6).map { prose(40 + $0) })]
        let dropped = PDFTextCleaner.droppedIndices(pages: pages)
        for pageIndex in pages.indices {
            XCTAssertTrue(dropped[pageIndex].contains(0), "page \(pageIndex): lower-case folio survived")
        }
    }

    // MARK: - The body-occurrence veto

    /// One page: a centred label above a white gap, some body, and — for the
    /// speaker-label case — the same label again in the middle of the page.
    private func labelledPage(head: String, midPage: String?, prose base: Int)
        -> (lines: [PDFRawLine], layout: PDFPageLayout) {
        var texts: [String] = [head]
        var rects: [CGRect] = [CGRect(x: 160, y: 560, width: 80, height: 10)]
        for row in 0..<10 {
            texts.append(prose(base + row))
            rects.append(CGRect(x: 100, y: 500 - CGFloat(row) * 14, width: 200, height: 10))
        }
        if let midPage {
            texts.append(midPage)
            rects.append(CGRect(x: 160, y: 340, width: 80, height: 10))
            for row in 10..<20 {
                texts.append(prose(base + row))
                rects.append(CGRect(x: 100, y: 320 - CGFloat(row - 10) * 14, width: 200, height: 10))
            }
        } else {
            for row in 10..<20 {
                texts.append(prose(base + row))
                rects.append(CGRect(x: 100, y: 360 - CGFloat(row - 10) * 14, width: 200, height: 10))
            }
        }
        return (linedPage(texts),
                PDFPageLayout(cropBox: CGRect(x: 0, y: 0, width: 400, height: 600),
                              lineRects: rects.map { Optional($0) }))
    }

    /// Twenty pages, of which the first five open with `label` above the white
    /// gap — comfortably over `geometricRecurrence`, and comfortably under the
    /// string-order rule's 30%, so it really is the *geometric* rule deciding —
    /// and the first `bodyPages` of those also carry it mid-page.
    private func labelledDocument(label: String, bodyPages: Int)
        -> (pages: [[PDFRawLine]], layouts: [PDFPageLayout?]) {
        var pages: [[PDFRawLine]] = []
        var layouts: [PDFPageLayout?] = []
        for index in 0..<20 {
            let built = labelledPage(head: index < 5 ? label : "Heading \(Self.words[index]) here",
                                     midPage: index < bodyPages ? label : nil,
                                     prose: index * 40)
            pages.append(built.lines)
            layouts.append(built.layout)
        }
        return (pages, layouts)
    }

    func testALabelThatAlsoAppearsInTheBodyIsNotARunningHead() {
        let document = labelledDocument(label: "ELECTRA", bodyPages: 5)
        let dropped = PDFTextCleaner.droppedIndices(pages: document.pages, layouts: document.layouts)
        for pageIndex in 0..<5 {
            XCTAssertFalse(dropped[pageIndex].contains(0),
                           "page \(pageIndex): a speaker label was stripped as a running head")
        }
    }

    func testARunningHeadThatNeverAppearsInTheBodyIsStillStripped() {
        let document = labelledDocument(label: "Sophist", bodyPages: 0)
        let dropped = PDFTextCleaner.droppedIndices(pages: document.pages, layouts: document.layouts)
        for pageIndex in 0..<5 {
            XCTAssertTrue(dropped[pageIndex].contains(0),
                          "page \(pageIndex): the running head survived")
        }
    }

    /// The veto has a floor: a label that wanders into the body once or twice
    /// is still a running head everywhere else.
    func testTwoBodyOccurrencesDoNotVetoARunningHead() {
        let document = labelledDocument(label: "Sophist", bodyPages: 2)
        let dropped = PDFTextCleaner.droppedIndices(pages: document.pages, layouts: document.layouts)
        for pageIndex in 0..<5 {
            XCTAssertTrue(dropped[pageIndex].contains(0),
                          "page \(pageIndex): two stray body lines vetoed a real running head")
        }
    }

    // MARK: - Hyphens

    func testSoftHyphenIsNeverRendered() {
        XCTAssertEqual(cleaned("co\u{00AD}operate"), "cooperate")
        XCTAssertEqual(cleaned("un\u{00AD}der\u{00AD}stand\u{00AD}ing"), "understanding")
    }

    func testAllThreeHyphensRejoinAcrossALineBreak() {
        XCTAssertEqual(cleaned("exam-\nple"), "example")
        XCTAssertEqual(cleaned("exam\u{2010}\nple"), "example")
        XCTAssertEqual(cleaned("exam\u{00AD}\nple"), "example")
    }

    func testARangeIsNotAHyphenatedWord() {
        XCTAssertEqual(cleaned("1990-\n1995"), "1990- 1995", "a digit before the hyphen is not a word")
        XCTAssertEqual(cleaned("well-known"), "well-known", "a hyphen inside a line is punctuation")
    }

    // MARK: - Line breaks

    func testTheOtherThreeLineBreaksAreLineBreaks() {
        for separator in ["\u{2028}", "\u{2029}", "\u{0085}"] {
            let raw = "first line\(separator)second line" as NSString
            XCTAssertEqual(PDFTextCleaner.lines(in: raw).map(\.text), ["first line", "second line"],
                           "U+\(String(separator.unicodeScalars.first!.value, radix: 16)) is a line break")
        }
        XCTAssertEqual(PDFTextCleaner.lines(in: "a\r\nb" as NSString).map(\.text), ["a", "b"],
                       "CR LF is still one break")
    }

    func testDehyphenationFiresAcrossTheOtherLineBreaksToo() {
        XCTAssertEqual(cleaned("exam-\u{2028}ple"), "example")
        XCTAssertEqual(cleaned("exam-\u{0085}ple"), "example")
        XCTAssertEqual(cleaned("exam-\r\nple"), "example")
    }

    /// The reason it matters: a page separated by U+2028 used to arrive as one
    /// enormous line, so its candidate zone was the whole page.
    func testAPageSeparatedByU2028HasNormalCandidateZones() {
        let raw = "The Compleat Reader\u{2028}Body one.\u{2028}Body two.\u{2028}- 12 -" as NSString
        let lines = PDFTextCleaner.lines(in: raw)
        XCTAssertEqual(lines.count, 4)
        XCTAssertEqual(PDFTextCleaner.candidateIndices(in: lines), [0, 1, 2, 3])
    }
}
