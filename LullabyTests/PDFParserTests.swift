import CoreGraphics
import CoreText
import PDFKit
import XCTest
@testable import Lullaby

final class PDFParserTests: XCTestCase {

    private var workDirectory: URL!

    override func setUpWithError() throws {
        workDirectory = FileManager.default.temporaryDirectory
            .appendingPathComponent("LullabyPDFTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: workDirectory, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        if let workDirectory { try? FileManager.default.removeItem(at: workDirectory) }
    }

    // MARK: - Fixture

    /// Draws real (selectable) text into a PDF with Core Text so PDFKit can
    /// extract it again.
    @discardableResult
    private func makePDF(named name: String, pages: [String]) throws -> URL {
        let url = workDirectory.appendingPathComponent(name)
        var mediaBox = CGRect(x: 0, y: 0, width: 612, height: 792)
        guard let context = CGContext(url as CFURL, mediaBox: &mediaBox, nil) else {
            throw XCTSkip("Unable to create a PDF context on this platform")
        }
        let font = CTFontCreateWithName("Helvetica" as CFString, 16, nil)
        for page in pages {
            context.beginPDFPage(nil)
            let attributed = NSAttributedString(string: page,
                                                attributes: [.font: font as Any])
            let framesetter = CTFramesetterCreateWithAttributedString(attributed)
            let path = CGPath(rect: CGRect(x: 54, y: 54, width: 504, height: 684), transform: nil)
            let frame = CTFramesetterCreateFrame(framesetter, CFRange(location: 0, length: 0), path, nil)
            CTFrameDraw(frame, context)
            context.endPDFPage()
        }
        context.closePDF()
        return url
    }

    // MARK: - Tests

    func testTextRoundTrips() throws {
        let body = """
        Lullaby reads books aloud.

        The quick brown fox jumps over the lazy dog.
        """
        let url = try makePDF(named: "roundtrip.pdf", pages: [body])

        let parsed = try PDFParser().parse(url: url)
        let text = parsed.content.fullText

        XCTAssertFalse(parsed.content.isEmpty)
        XCTAssertTrue(text.contains("Lullaby"), "got: \(text)")
        XCTAssertTrue(text.contains("quick brown fox"), "got: \(text)")
        XCTAssertTrue(text.contains("lazy dog"), "got: \(text)")
        XCTAssertGreaterThanOrEqual(parsed.content.paragraphs.count, 1)
    }

    func testMetadataFallsBackToFileNameAndProducesACover() throws {
        let url = try makePDF(named: "A Nice Title.pdf", pages: ["Some readable words on a page."])
        let parsed = try PDFParser().parse(url: url)
        XCTAssertEqual(parsed.title, "A Nice Title")
        XCTAssertNotNil(parsed.coverData)
        XCTAssertLessThan(parsed.coverData?.count ?? .max, 200_000, "cover should stay small")
    }

    func testMultiPageTextIsConcatenatedInOrder() throws {
        let url = try makePDF(named: "pages.pdf", pages: [
            "Page one alpha content.",
            "Page two bravo content.",
            "Page three charlie content."
        ])
        let content = try PDFParser().parse(url: url).content
        let ns = content.fullText as NSString
        let alpha = ns.range(of: "alpha")
        let bravo = ns.range(of: "bravo")
        let charlie = ns.range(of: "charlie")
        XCTAssertNotEqual(alpha.location, NSNotFound)
        XCTAssertNotEqual(bravo.location, NSNotFound)
        XCTAssertNotEqual(charlie.location, NSNotFound)
        XCTAssertLessThan(alpha.location, bravo.location)
        XCTAssertLessThan(bravo.location, charlie.location)
    }

    func testSingleChapterWhenThereIsNoOutline() throws {
        let url = try makePDF(named: "nooutline.pdf", pages: ["Just one page of words here."])
        let content = try PDFParser().parse(url: url).content
        XCTAssertEqual(content.chapters.count, 1)
        XCTAssertEqual(content.chapters[0].location, 0)
        XCTAssertEqual(content.chapters[0].length, content.utf16Length)
    }

    func testParagraphRangesAreConsistent() throws {
        let url = try makePDF(named: "ranges.pdf", pages: ["First block of prose.\n\nSecond block of prose."])
        let content = try PDFParser().parse(url: url).content
        let ns = content.fullText as NSString
        for paragraph in content.paragraphs {
            XCTAssertLessThanOrEqual(paragraph.range.upperBoundExclusive, ns.length)
            XCTAssertFalse(ns.substring(with: paragraph.range).isEmpty)
        }
    }

    func testEmptyPDFReportsNoReadableText() throws {
        // A page with no text at all — the "scanned document" case.
        let url = workDirectory.appendingPathComponent("blank.pdf")
        var mediaBox = CGRect(x: 0, y: 0, width: 300, height: 300)
        guard let context = CGContext(url as CFURL, mediaBox: &mediaBox, nil) else {
            throw XCTSkip("Unable to create a PDF context on this platform")
        }
        context.beginPDFPage(nil)
        context.setFillColor(CGColor(gray: 0.5, alpha: 1))
        context.fill(CGRect(x: 20, y: 20, width: 100, height: 100))
        context.endPDFPage()
        context.closePDF()

        XCTAssertThrowsError(try PDFParser().parse(url: url)) { error in
            XCTAssertEqual(error as? ParseError, ParseError.noReadableText)
        }
    }

    func testUnreadableFileThrows() {
        let missing = workDirectory.appendingPathComponent("does-not-exist.pdf")
        XCTAssertThrowsError(try PDFParser().parse(url: missing)) { error in
            guard case ParseError.unreadableFile = error else {
                return XCTFail("expected unreadableFile, got \(error)")
            }
        }
    }

    // MARK: - Structural cleanup (v1.1)

    /// Five pages, each with the same running header and a page number in a
    /// different decoration, plus body text unique to the page.
    private static let bodyMarkers = ["alpha", "bravo", "charlie", "delta", "echo"]
    private static let footers = ["- 1 -", "— 2 —", "[3]", "· 4 ·", "Page 5 of 5"]
    private static let runningHeader = "The Compleat Reader"

    private func makeFurnishedPDF() throws -> URL {
        let pages = Self.bodyMarkers.enumerated().map { index, marker -> String in
            """
            \(Self.runningHeader)
            The \(marker) section opens the discussion.
            It continues with a second line of ordinary prose.
            A third \(marker) line mentions 1984 and 12 other numbers.
            \(Self.footers[index])
            """
        }
        return try makePDF(named: "furnished.pdf", pages: pages)
    }

    func testRunningHeadersAreStripped() throws {
        let content = try PDFParser().parse(url: makeFurnishedPDF()).content
        XCTAssertFalse(content.fullText.contains("Compleat"),
                       "running header survived: \(content.fullText)")
    }

    func testPageNumbersAreStrippedInEveryDecoration() throws {
        let content = try PDFParser().parse(url: makeFurnishedPDF()).content
        let text = content.fullText
        for footer in Self.footers {
            XCTAssertFalse(text.contains(footer), "footer “\(footer)” survived: \(text)")
        }
        XCTAssertFalse(text.contains("Page 5"), "got: \(text)")
    }

    func testBodyTextSurvivesVerbatim() throws {
        let content = try PDFParser().parse(url: makeFurnishedPDF()).content
        let text = content.fullText
        for marker in Self.bodyMarkers {
            XCTAssertTrue(text.contains("The \(marker) section opens the discussion."),
                          "body line for \(marker) was mangled: \(text)")
        }
        // Body lines that merely *contain* numbers are kept, even though they
        // sit inside the header/footer candidate zone.
        for marker in Self.bodyMarkers {
            XCTAssertTrue(text.contains("A third \(marker) line mentions 1984 and 12 other numbers."),
                          "got: \(text)")
        }
    }

    func testCleanToRawRoundTripsLandOnTheRightPageAndOffsets() throws {
        let url = try makeFurnishedPDF()
        let parsed = try PDFParser().parse(url: url)
        let content = parsed.content
        let map = try XCTUnwrap(content.pdfMap)
        let document = try XCTUnwrap(PDFDocument(url: url))
        XCTAssertEqual(map.pages.count, document.pageCount)

        let fullText = content.fullText as NSString
        for (expectedPage, marker) in Self.bodyMarkers.enumerated() {
            let cleanRange = fullText.range(of: marker)
            XCTAssertNotEqual(cleanRange.location, NSNotFound, "\(marker) missing")

            let mapped = try XCTUnwrap(map.rawRange(forCleanRange: cleanRange),
                                       "\(marker) did not map back to a page")
            XCTAssertEqual(mapped.pageIndex, expectedPage, "\(marker) landed on the wrong page")

            let raw = try XCTUnwrap(document.page(at: mapped.pageIndex)?.string) as NSString
            XCTAssertLessThanOrEqual(mapped.range.upperBoundExclusive, raw.length)
            XCTAssertEqual(raw.substring(with: mapped.range), marker,
                           "raw offsets are off for \(marker)")

            // And back again: every raw offset inside the word returns the
            // matching clean offset.
            for step in 0..<mapped.range.length {
                let clean = map.cleanOffset(pageIndex: mapped.pageIndex,
                                            rawOffset: mapped.range.location + step)
                XCTAssertEqual(clean, cleanRange.location + step, "reverse map drifted on \(marker)")
            }
        }
    }

    func testStrippedFurnitureReverseMapsIntoTheNearestBodyText() throws {
        let url = try makeFurnishedPDF()
        let parsed = try PDFParser().parse(url: url)
        let map = try XCTUnwrap(parsed.content.pdfMap)
        let document = try XCTUnwrap(PDFDocument(url: url))

        // Offset 0 of page 2's raw text is inside the stripped running header.
        let raw = try XCTUnwrap(document.page(at: 2)?.string) as NSString
        XCTAssertTrue(raw.hasPrefix(Self.runningHeader), "fixture assumption: got \(raw)")
        let clean = try XCTUnwrap(map.cleanOffset(pageIndex: 2, rawOffset: 0))
        let start = try XCTUnwrap(map.cleanStart(ofPage: 2))
        XCTAssertEqual(clean, start, "a tap on stripped text should snap to the page's first body character")
    }

    func testEveryPageIsRecordedInTheMap() throws {
        let content = try PDFParser().parse(url: makeFurnishedPDF()).content
        let map = try XCTUnwrap(content.pdfMap)
        XCTAssertEqual(map.pages.map(\.pageIndex), Array(0..<5))
        for page in map.pages {
            XCTAssertFalse(page.isEmpty, "page \(page.pageIndex) contributed no text")
            for segment in page.segments {
                XCTAssertLessThanOrEqual(segment.cleanEnd, content.utf16Length)
            }
        }
        // Pages are laid out in reading order in the clean coordinate system.
        let starts = map.pages.map(\.cleanStart)
        XCTAssertEqual(starts, starts.sorted())
    }

    /// Outline destinations have to resolve through the position map, so a
    /// stripped running header can't shift a chapter start.
    func testOutlineChaptersStartAtThePageFirstBodyCharacter() throws {
        let source = try makeFurnishedPDF()
        let document = try XCTUnwrap(PDFDocument(url: source))
        let root = PDFOutline()
        for (slot, pageIndex) in [1, 3].enumerated() {
            let page = try XCTUnwrap(document.page(at: pageIndex))
            let child = PDFOutline()
            child.label = "Part \(slot + 1)"
            let bounds = page.bounds(for: .mediaBox)
            child.destination = PDFDestination(page: page, at: CGPoint(x: bounds.minX + 1,
                                                                       y: bounds.maxY - 1))
            root.insertChild(child, at: slot)
        }
        document.outlineRoot = root
        let url = workDirectory.appendingPathComponent("outlined.pdf")
        XCTAssertTrue(document.write(to: url))

        let reloaded = try XCTUnwrap(PDFDocument(url: url))
        try XCTSkipIf(reloaded.outlineRoot?.numberOfChildren ?? 0 < 2,
                      "PDFKit did not round-trip the outline on this OS")

        let content = try PDFParser().parse(url: url).content
        let map = try XCTUnwrap(content.pdfMap)
        XCTAssertEqual(content.chapters.map(\.title), ["Beginning", "Part 1", "Part 2"])
        XCTAssertEqual(content.chapters[0].location, 0)
        XCTAssertEqual(content.chapters[1].location, map.cleanStart(ofPage: 1))
        XCTAssertEqual(content.chapters[2].location, map.cleanStart(ofPage: 3))

        // Chapters tile the text without gaps or overlaps.
        var expected = 0
        for chapter in content.chapters {
            XCTAssertEqual(chapter.location, expected)
            expected = chapter.range.upperBoundExclusive
        }
        XCTAssertEqual(expected, content.utf16Length)

        // And the chapter start is body text, not the stripped header.
        let firstWord = content.text(in: NSRange(location: content.chapters[1].location, length: 3))
        XCTAssertEqual(firstWord, "The")
    }

    // MARK: - Text shaping helpers

    func testLongBlocksAreSplitAtSentenceBoundaries() {
        let sentence = "This is a reasonably long sentence used to pad the block out. "
        let block = String(repeating: sentence, count: 40)
        let pieces = PDFParser.split(block: block)
        XCTAssertGreaterThan(pieces.count, 1)
        for piece in pieces {
            XCTAssertFalse(piece.isEmpty)
        }
        // No text is lost: the concatenation still contains every sentence.
        let rejoined = pieces.joined(separator: " ")
        XCTAssertEqual(rejoined.components(separatedBy: "reasonably long sentence").count - 1, 40)
    }

    func testShortBlocksAreLeftAlone() {
        XCTAssertEqual(PDFParser.split(block: "Short enough."), ["Short enough."])
    }
}
