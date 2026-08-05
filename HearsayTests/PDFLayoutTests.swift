import CoreGraphics
import CoreText
import PDFKit
import XCTest
@testable import Hearsay

/// The geometry-aware furniture classifier (v1.3 §1).
///
/// Two halves. The first drives `PDFTextCleaner` directly with hand-built
/// `PDFPageLayout` values, because a rect is a rect and the interesting cases
/// (a page with no geometry at all, a footnote block one point too tall) are
/// far easier to state as coordinates than to draw. The second draws real
/// PDFs with Core Text at known positions and parses them, which is the only
/// way to prove that what PDFKit hands back lines up with `page.string` at
/// all.
final class PDFLayoutTests: XCTestCase {

    private var workDirectory: URL!

    override func setUpWithError() throws {
        workDirectory = FileManager.default.temporaryDirectory
            .appendingPathComponent("HearsayLayoutTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: workDirectory, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        if let workDirectory { try? FileManager.default.removeItem(at: workDirectory) }
    }

    // MARK: - Synthetic pages

    /// Distinct prose for a fixture line.
    ///
    /// `furnitureKey` strips digits, so "Body line 3 of page 7" and "Body line
    /// 4 of page 7" are the *same* key and twenty identical pages of them look
    /// exactly like a running header. Real prose does not do that; fixture
    /// prose has to be made not to.
    private static let words = [
        "alpha", "bravo", "charlie", "delta", "echo", "foxtrot", "golf", "hotel",
        "india", "juliett", "kilo", "lima", "mike", "november", "oscar", "papa",
        "quebec", "romeo", "sierra", "tango", "uniform", "victor", "whiskey",
        "xray", "yankee", "zulu", "anchor", "beacon", "cinder", "dapple", "ember"
    ]

    /// A word pair that is unique for every small integer.
    private func tag(_ number: Int) -> String {
        let count = Self.words.count
        return Self.words[number % count] + "-" + Self.words[(number / count) % count]
    }

    /// A short, unique two-word tag for a (page, row) pair — short enough to
    /// fit in a 150 pt column when the fixture is actually drawn.
    private func tag(page: Int, row: Int) -> String {
        tag(page) + " " + tag(row + 40)
    }

    private func prose(page: Int, row: Int) -> String {
        "The \(tag(page)) chapter, \(tag(row + 40)) line, sat quietly in its place."
    }


    /// One line of a made-up page: its text, and where it sits.
    private struct Placed {
        var text: String
        var x: CGFloat
        var width: CGFloat
        var y: CGFloat
        var height: CGFloat = 10

        var rect: CGRect { CGRect(x: x, y: y, width: width, height: height) }
    }

    /// Turns `Placed` values into the pair the classifier consumes: the raw
    /// lines (as if `PDFPage.string` had joined them with newlines) and the
    /// matching layout.
    private func page(_ placed: [Placed],
                      cropBox: CGRect = CGRect(x: 0, y: 0, width: 400, height: 600))
        -> (lines: [PDFRawLine], layout: PDFPageLayout) {
        var lines: [PDFRawLine] = []
        var rects: [CGRect?] = []
        var location = 0
        for item in placed {
            let length = (item.text as NSString).length
            lines.append(PDFRawLine(range: NSRange(location: location, length: length), text: item.text))
            rects.append(item.rect)
            location += length + 1
        }
        return (lines, PDFPageLayout(cropBox: cropBox, lineRects: rects))
    }

    /// A Plato-shaped page: running head, body column, margin letters, and
    /// (optionally) a footnote block set smaller.
    private func stephanusPage(number: Int,
                               head: String,
                               body: [String],
                               margins: [String],
                               footnotes: [(String, CGFloat)] = [])
        -> (lines: [PDFRawLine], layout: PDFPageLayout) {
        var placed: [Placed] = []
        // Marginalia come first in the string, exactly as PDFKit emits them
        // for the real book — which is what defeats a first/last-N zone.
        for (index, text) in margins.enumerated() {
            placed.append(Placed(text: text, x: 62, width: 8, y: 480 - CGFloat(index) * 100, height: 9))
        }
        placed.append(Placed(text: head, x: 100, width: 200, y: 560, height: 10))
        for (index, text) in body.enumerated() {
            placed.append(Placed(text: text, x: 100, width: 200, y: 520 - CGFloat(index) * 14, height: 10))
        }
        for (index, note) in footnotes.enumerated() {
            placed.append(Placed(text: note.0, x: 100, width: 180,
                                 y: 80 - CGFloat(index) * 10, height: note.1))
        }
        _ = number
        return page(placed)
    }

    private func documentOfStephanusPages(count: Int,
                                          head: (Int) -> String,
                                          footnotes: [(String, CGFloat)] = [])
        -> (pages: [[PDFRawLine]], layouts: [PDFPageLayout?]) {
        var pages: [[PDFRawLine]] = []
        var layouts: [PDFPageLayout?] = []
        for index in 0..<count {
            let body = (0..<20).map { prose(page: index, row: $0) }
            let built = stephanusPage(number: index,
                                      head: head(index),
                                      body: body,
                                      margins: ["b", "c", "d", "e", "\(index + 30)"],
                                      footnotes: footnotes)
            pages.append(built.lines)
            layouts.append(built.layout)
        }
        return (pages, layouts)
    }

    // MARK: - Marginalia

    func testMarginLettersAreDroppedWhereverTheyAppearInTheString() {
        let document = documentOfStephanusPages(count: 8) { "Sophist \($0 + 200)" }
        let dropped = PDFTextCleaner.droppedIndices(pages: document.pages, layouts: document.layouts)

        for (pageIndex, lines) in document.pages.enumerated() {
            let survivors = lines.indices.filter { !dropped[pageIndex].contains($0) }.map { lines[$0].text }
            for letter in ["b", "c", "d", "e"] {
                XCTAssertFalse(survivors.contains(letter),
                               "page \(pageIndex): the margin letter “\(letter)” survived")
            }
            XCTAssertFalse(survivors.contains("\(pageIndex + 30)"),
                           "page \(pageIndex): the margin section number survived")
            XCTAssertEqual(survivors.count, 20, "page \(pageIndex): the body should be untouched")
        }
    }

    /// The reason marginalia is a *geometric* rule and not a shape rule: the
    /// same one-letter line is furniture in the margin and content in the
    /// column.
    func testASingleLetterInsideTheBodyColumnSurvives() {
        var pages: [[PDFRawLine]] = []
        var layouts: [PDFPageLayout?] = []
        for index in 0..<8 {
            var body = (0..<20).map { prose(page: index, row: $0) }
            body[7] = "d"          // a list label, flush with the body column
            let built = stephanusPage(number: index,
                                      head: "Sophist \(index + 200)",
                                      body: body,
                                      margins: ["b", "c", "d"])
            pages.append(built.lines)
            layouts.append(built.layout)
        }
        let dropped = PDFTextCleaner.droppedIndices(pages: pages, layouts: layouts)

        for pageIndex in pages.indices {
            let bodyD = pages[pageIndex].indices.first {
                pages[pageIndex][$0].text == "d" && layouts[pageIndex]?.rect(at: $0)?.minX == 100
            }
            let marginD = pages[pageIndex].indices.first {
                pages[pageIndex][$0].text == "d" && layouts[pageIndex]?.rect(at: $0)?.minX == 62
            }
            XCTAssertNotNil(bodyD)
            XCTAssertNotNil(marginD)
            XCTAssertFalse(dropped[pageIndex].contains(bodyD!), "page \(pageIndex): body “d” was dropped")
            XCTAssertTrue(dropped[pageIndex].contains(marginD!), "page \(pageIndex): margin “d” survived")
        }
    }

    // MARK: - Running heads

    func testRunningHeadIsDroppedEvenWhenItIsNotTheFirstLineOfTheString() {
        let document = documentOfStephanusPages(count: 8) { "Sophist \($0 + 200)" }
        let dropped = PDFTextCleaner.droppedIndices(pages: document.pages, layouts: document.layouts)

        for (pageIndex, lines) in document.pages.enumerated() {
            let head = lines.firstIndex { $0.text.hasPrefix("Sophist") }
            XCTAssertNotNil(head)
            XCTAssertGreaterThan(head!, 1, "the fixture must put the head outside the first/last-2 zone")
            XCTAssertTrue(dropped[pageIndex].contains(head!),
                          "page \(pageIndex): the running head survived")
        }
    }

    /// A head that appears on three pages of an eight-page document is not a
    /// running head — 3% of an anthology is, which is why the geometric
    /// threshold is a count and not a share.
    func testATitleOnTooFewPagesIsNotTreatedAsFurniture() {
        var pages: [[PDFRawLine]] = []
        var layouts: [PDFPageLayout?] = []
        for index in 0..<20 {
            let built = stephanusPage(number: index,
                                      head: index < 3 ? "Rare Heading" : "Common Head \(index)",
                                      body: (0..<20).map { prose(page: index, row: $0) },
                                      margins: ["b", "c"])
            pages.append(built.lines)
            layouts.append(built.layout)
        }
        let dropped = PDFTextCleaner.droppedIndices(pages: pages, layouts: layouts)
        for pageIndex in 0..<3 {
            let head = pages[pageIndex].firstIndex { $0.text == "Rare Heading" }!
            XCTAssertFalse(dropped[pageIndex].contains(head),
                           "page \(pageIndex): a heading on three pages is content, not furniture")
        }
        for pageIndex in 3..<20 {
            let head = pages[pageIndex].firstIndex { $0.text.hasPrefix("Common Head") }!
            XCTAssertTrue(dropped[pageIndex].contains(head),
                          "page \(pageIndex): the recurring head survived")
        }
    }

    // MARK: - Two columns

    /// The regression net for arXiv-shaped papers: two body columns must be
    /// read as one body, not as a column plus a very wide margin.
    func testTwoColumnPagesKeepBothColumns() {
        var pages: [[PDFRawLine]] = []
        var layouts: [PDFPageLayout?] = []
        for index in 0..<10 {
            var placed: [Placed] = []
            for row in 0..<18 {
                placed.append(Placed(text: "Left " + prose(page: index, row: row),
                                     x: 40, width: 150, y: 540 - CGFloat(row) * 14))
            }
            for row in 0..<18 {
                placed.append(Placed(text: "Right " + prose(page: index, row: row + 40),
                                     x: 210, width: 150, y: 540 - CGFloat(row) * 14))
            }
            // A short line at the left edge of each column: exactly the shape
            // a naive "outside the column's central 80%" rule eats.
            placed.append(Placed(text: Self.words[index], x: 40, width: 22, y: 540 - 18 * 14))
            placed.append(Placed(text: Self.words[index + 10], x: 210, width: 22, y: 540 - 18 * 14))
            let built = page(placed, cropBox: CGRect(x: 0, y: 0, width: 400, height: 600))
            pages.append(built.lines)
            layouts.append(built.layout)
        }
        let dropped = PDFTextCleaner.droppedIndices(pages: pages, layouts: layouts)
        for pageIndex in pages.indices {
            XCTAssertTrue(dropped[pageIndex].isEmpty,
                          "page \(pageIndex): a two-column page has no furniture, dropped \(dropped[pageIndex])")
        }
    }

    func testBodySpanUnionsTwoColumnsAndExcludesTheMargin() {
        var rects: [CGRect] = []
        for page in 0..<10 {
            for row in 0..<18 {
                rects.append(CGRect(x: 40, y: CGFloat(row * 14), width: 150, height: 10))
                rects.append(CGRect(x: 210, y: CGFloat(row * 14), width: 150, height: 10))
            }
            // Two margin marks a page — far too sparse to be a column.
            rects.append(CGRect(x: 12, y: CGFloat(page), width: 8, height: 9))
            rects.append(CGRect(x: 380, y: CGFloat(page), width: 8, height: 9))
        }
        let span = PDFLayoutModel.bodySpan(of: rects)
        XCTAssertNotNil(span)
        XCTAssertGreaterThan(span!.lowerBound, 20, "the left margin band leaked into the body span")
        XCTAssertLessThan(span!.upperBound, 378, "the right margin band leaked into the body span")
        XCTAssertLessThanOrEqual(span!.lowerBound, 40)
        XCTAssertGreaterThanOrEqual(span!.upperBound, 360, "the right column must be inside the span")
    }

    /// Mirrored margins: the inner margin of a verso page is where the recto
    /// page's body starts, so one union span would hide it.
    func testMirroredMarginsGetSeparateSpans() {
        var pages: [[PDFRawLine]] = []
        var layouts: [PDFPageLayout?] = []
        for index in 0..<40 {
            let left: CGFloat = index % 2 == 0 ? 100 : 80
            var placed: [Placed] = []
            for row in 0..<20 {
                placed.append(Placed(text: prose(page: index, row: row),
                                     x: left, width: 220, y: 520 - CGFloat(row) * 14))
            }
            // Verso marks sit left of the body; recto marks sit right of it.
            placed.append(Placed(text: index % 2 == 0 ? "b" : "c",
                                 x: index % 2 == 0 ? 84 : 306, width: 8, y: 400, height: 9))
            let built = page(placed)
            pages.append(built.lines)
            layouts.append(built.layout)
        }
        let usable = pages.indices.map { layouts[$0]!.isUsable(for: pages[$0]) }
        let model = PDFLayoutModel.build(pages: pages, layouts: layouts, usable: usable)
        XCTAssertNotNil(model)
        XCTAssertNotEqual(model?.evenSpan, model?.oddSpan, "mirrored margins need two spans")

        let dropped = PDFTextCleaner.droppedIndices(pages: pages, layouts: layouts)
        for pageIndex in pages.indices {
            let mark = pages[pageIndex].count - 1
            XCTAssertTrue(dropped[pageIndex].contains(mark),
                          "page \(pageIndex): the margin mark survived (span too wide)")
            XCTAssertEqual(dropped[pageIndex].count, 1,
                           "page \(pageIndex): only the margin mark should go")
        }
    }

    // MARK: - Fallback

    func testNoGeometryFallsBackToTheStringClassifierExactly() {
        let document = documentOfStephanusPages(count: 8) { "Sophist \($0 + 200)" }
        let none = [PDFPageLayout?](repeating: nil, count: document.pages.count)
        XCTAssertEqual(PDFTextCleaner.droppedIndices(pages: document.pages, layouts: none),
                       PDFTextCleaner.droppedIndices(pages: document.pages))
    }

    func testSparseGeometryFallsBackPerPage() {
        var document = documentOfStephanusPages(count: 8) { "Sophist \($0 + 200)" }
        // Page 3 loses most of its rects: below `minimumPlacedFraction` the
        // page must be classified as if there were no geometry at all.
        var holed = document.layouts[3]!
        for index in holed.lineRects.indices where index % 4 != 0 { holed.lineRects[index] = nil }
        document.layouts[3] = holed
        XCTAssertFalse(holed.isUsable(for: document.pages[3]))

        let dropped = PDFTextCleaner.droppedIndices(pages: document.pages, layouts: document.layouts)
        let head = document.pages[3].firstIndex { $0.text.hasPrefix("Sophist") }!
        XCTAssertFalse(dropped[3].contains(head),
                       "a page with unusable geometry must not be classified geometrically")
        // …and its neighbours are unaffected.
        XCTAssertTrue(dropped[4].contains(document.pages[4].firstIndex { $0.text.hasPrefix("Sophist") }!))
    }

    // MARK: - Footnotes

    private func footnotePage(notes: [(String, CGFloat)]) -> (lines: [PDFRawLine], layout: PDFPageLayout) {
        var placed: [Placed] = []
        for row in 0..<20 {
            placed.append(Placed(text: prose(page: 0, row: row),
                                 x: 100, width: 200, y: 520 - CGFloat(row) * 14, height: 10))
        }
        for (index, note) in notes.enumerated() {
            placed.append(Placed(text: note.0, x: 100, width: 180,
                                 y: 200 - CGFloat(index) * 10, height: note.1))
        }
        return page(placed)
    }

    func testFootnoteBlockAtTheFootOfThePageIsDropped() {
        let built = footnotePage(notes: [("18. Accepting the emendation of inserting pantōn.", 8.4),
                                         ("19. Reading iousan at a1–2.", 8.4)])
        let dropped = PDFTextCleaner.footnoteIndices(in: built.lines, layout: built.layout, dropped: [])
        XCTAssertEqual(dropped, [20, 21])
    }

    func testFootnoteRuleKeepsTheTextWhenTheLeadIsNotAMarker() {
        let built = footnotePage(notes: [("Accepting the emendation of inserting pantōn.", 8.4),
                                         ("Reading iousan at a1–2.", 8.4)])
        XCTAssertTrue(PDFTextCleaner.footnoteIndices(in: built.lines, layout: built.layout, dropped: []).isEmpty,
                      "without a footnote marker the small type is just small type")
    }

    func testFootnoteRuleKeepsTheTextWhenItIsNotSetSmaller() {
        let built = footnotePage(notes: [("18. Accepting the emendation of inserting pantōn.", 9.6),
                                         ("19. Reading iousan at a1–2.", 9.6)])
        XCTAssertTrue(PDFTextCleaner.footnoteIndices(in: built.lines, layout: built.layout, dropped: []).isEmpty,
                      "0.96 of the body height is not a footnote")
    }

    func testAPageSetEntirelyInSmallTypeIsNotAllFootnote() {
        var placed: [(String, CGFloat)] = []
        for row in 0..<24 { placed.append(("\(row + 1). A numbered line of small type.", 8)) }
        var lines: [PDFRawLine] = []
        var rects: [CGRect?] = []
        var location = 0
        for (index, item) in placed.enumerated() {
            let length = (item.0 as NSString).length
            lines.append(PDFRawLine(range: NSRange(location: location, length: length), text: item.0))
            rects.append(CGRect(x: 100, y: 520 - CGFloat(index) * 12, width: 200, height: item.1))
            location += length + 1
        }
        let layout = PDFPageLayout(cropBox: CGRect(x: 0, y: 0, width: 400, height: 600), lineRects: rects)
        XCTAssertTrue(PDFTextCleaner.footnoteIndices(in: lines, layout: layout, dropped: []).isEmpty,
                      "a page of uniformly small type has no body to be smaller than")
    }

    // MARK: - Vertical zone

    func testVerticalZoneFindsTheGapUnderARunningHead() {
        let built = stephanusPage(number: 0,
                                  head: "Sophist 271",
                                  body: (0..<20).map { prose(page: 0, row: $0) },
                                  margins: [])
        let zone = PDFLayoutModel.verticalZone(lines: built.lines, layout: built.layout)
        XCTAssertEqual(zone, [0], "only the head sits above the gap")
    }

    func testVerticalZoneIsEmptyWhenTheLinesAreEvenlySpaced() {
        var placed: [Placed] = []
        for row in 0..<24 {
            placed.append(Placed(text: prose(page: 3, row: row),
                                 x: 100, width: 200, y: 540 - CGFloat(row) * 14))
        }
        let built = page(placed)
        XCTAssertTrue(PDFLayoutModel.verticalZone(lines: built.lines, layout: built.layout).isEmpty)
    }

    // MARK: - End to end, through PDFKit

    /// Draws text runs at exact page coordinates, so the test controls the
    /// geometry it then asserts on.
    @discardableResult
    private func makePositionedPDF(named name: String,
                                   size: CGSize,
                                   pages: [[(text: String, x: CGFloat, y: CGFloat, size: CGFloat)]]) throws -> URL {
        let url = workDirectory.appendingPathComponent(name)
        var mediaBox = CGRect(origin: .zero, size: size)
        guard let context = CGContext(url as CFURL, mediaBox: &mediaBox, nil) else {
            throw XCTSkip("Unable to create a PDF context on this platform")
        }
        for page in pages {
            context.beginPDFPage(nil)
            for run in page {
                let font = CTFontCreateWithName("Helvetica" as CFString, run.size, nil)
                let attributed = NSAttributedString(string: run.text, attributes: [.font: font as Any])
                let line = CTLineCreateWithAttributedString(attributed)
                context.textPosition = CGPoint(x: run.x, y: run.y)
                CTLineDraw(line, context)
            }
            context.endPDFPage()
        }
        context.closePDF()
        return url
    }

    /// The whole point, end to end: a book laid out like Plato parses without
    /// its marginalia, its running heads or its footnotes, and with every word
    /// of its body.
    func testAStephanusStyleBookParsesWithoutItsFurniture() throws {
        var pages: [[(text: String, x: CGFloat, y: CGFloat, size: CGFloat)]] = []
        for index in 0..<10 {
            var runs: [(text: String, x: CGFloat, y: CGFloat, size: CGFloat)] = []
            // Marginalia first in the content stream, as in the real book.
            for (mark, offset) in zip(["b", "c", "d", "e"], [0, 1, 2, 3]) {
                runs.append((mark, 40, 460 - CGFloat(offset) * 100, 8))
            }
            runs.append(("\(index + 30)", 38, 90, 8))
            runs.append((index % 2 == 0 ? "\(index + 200) Sophist" : "Sophist \(index + 200)", 70, 560, 10))
            for row in 0..<18 {
                runs.append(("\(tag(row)) VISITOR: But for heaven's sake.",
                             70, 520 - CGFloat(row) * 16, 10))
            }
            runs.append(("\(index + 1). Accepting the emendation of inserting panton.", 70, 60, 8))
            pages.append(runs)
        }
        let url = try makePositionedPDF(named: "stephanus.pdf",
                                        size: CGSize(width: 380, height: 600),
                                        pages: pages)

        let text = try PDFParser().parse(url: url).content.fullText
        XCTAssertTrue(text.contains("VISITOR: But for heaven's sake"), "the body must survive verbatim")
        XCTAssertFalse(text.contains("Sophist"), "a running head reached fullText: \(text.prefix(400))")
        XCTAssertFalse(text.contains("b c d e"), "margin letters reached fullText: \(text.prefix(400))")
        XCTAssertFalse(text.contains("Accepting the emendation"), "a footnote reached fullText")
    }

    /// And the file that must *not* change: two columns of prose, nothing
    /// dropped.
    func testATwoColumnPaperKeepsEveryLine() throws {
        var pages: [[(text: String, x: CGFloat, y: CGFloat, size: CGFloat)]] = []
        for index in 0..<8 {
            var runs: [(text: String, x: CGFloat, y: CGFloat, size: CGFloat)] = []
            for row in 0..<20 {
                runs.append(("L \(tag(page: index, row: row))", 40, 540 - CGFloat(row) * 16, 9))
            }
            for row in 0..<20 {
                runs.append(("R \(tag(page: index, row: row))", 210, 540 - CGFloat(row) * 16, 9))
            }
            pages.append(runs)
        }
        let url = try makePositionedPDF(named: "twocolumn.pdf",
                                        size: CGSize(width: 400, height: 600),
                                        pages: pages)
        let text = try PDFParser().parse(url: url).content.fullText
        for index in 0..<8 {
            XCTAssertTrue(text.contains("L \(tag(page: index, row: 19))"),
                          "the left column lost a line on page \(index)")
            XCTAssertTrue(text.contains("R \(tag(page: index, row: 19))"),
                          "the right column lost a line on page \(index)")
        }
    }
}
