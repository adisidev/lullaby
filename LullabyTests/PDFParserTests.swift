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

    // MARK: - Text shaping helpers

    func testDehyphenationJoinsLineBreakHyphens() {
        XCTAssertEqual(PDFParser.dehyphenate("exam-\nple"), "example")
        XCTAssertEqual(PDFParser.dehyphenate("exam-  \n  ple"), "example")
        XCTAssertEqual(PDFParser.dehyphenate("well-known"), "well-known")
        XCTAssertEqual(PDFParser.dehyphenate("1990-\n1995"), "1990-\n1995",
                       "digit ranges must survive")
    }

    func testBlankLineSeparatedBlocksBecomeParagraphs() {
        let blocks = PDFParser.blocks(in: "One line\nsame paragraph\n\nSecond paragraph\n\n\nThird")
        XCTAssertEqual(blocks, ["One line same paragraph", "Second paragraph", "Third"])
    }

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
