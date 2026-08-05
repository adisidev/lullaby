import CoreGraphics
import CoreText
import PDFKit
import XCTest
@testable import Lullaby

/// Page breaks and outline collisions (v1.4).
///
/// A page is not a paragraph. Pages have to be parsed independently — recurring
/// furniture can only be found by looking at all of them at once — and the
/// price used to be that every single page break became a paragraph break, so a
/// word hyphenated across one was read aloud as two fragments with a pause in
/// the middle of it.
final class PDFPageJoinTests: XCTestCase {

    private var workDirectory: URL!

    override func setUpWithError() throws {
        workDirectory = FileManager.default.temporaryDirectory
            .appendingPathComponent("LullabyJoinTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: workDirectory, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        if let workDirectory { try? FileManager.default.removeItem(at: workDirectory) }
    }

    // MARK: - The rule

    func testAHyphenatedWordAcrossThePageBreakIsOneWord() {
        XCTAssertEqual(PDFParser.pageJoin(tail: "and then the exam-", head: "ple continues"), .hyphen)
        XCTAssertEqual(PDFParser.pageJoin(tail: "and then the exam\u{2010}", head: "ple continues"), .hyphen)
        XCTAssertEqual(PDFParser.pageJoin(tail: "and then the exam\u{00AD}", head: "ple continues"), .hyphen)
    }

    func testASentenceRunningOffTheFootOfThePageIsOneSentence() {
        XCTAssertEqual(PDFParser.pageJoin(tail: "the argument continues", head: "into the next page."),
                       .sentence)
        XCTAssertEqual(PDFParser.pageJoin(tail: "a list of things,", head: "and one more."), .sentence)
    }

    func testAFinishedSentenceIsLeftAlone() {
        XCTAssertNil(PDFParser.pageJoin(tail: "The argument is over.", head: "another paragraph"))
        XCTAssertNil(PDFParser.pageJoin(tail: "Is it over?", head: "another paragraph"))
        XCTAssertNil(PDFParser.pageJoin(tail: "It is over!", head: "another paragraph"))
        XCTAssertNil(PDFParser.pageJoin(tail: "It trails off\u{2026}", head: "another paragraph"))
        XCTAssertNil(PDFParser.pageJoin(tail: "as follows:", head: "another paragraph"))
        XCTAssertNil(PDFParser.pageJoin(tail: "\u{201C}It is over.\u{201D}", head: "another paragraph"),
                     "a closing quote does not un-end a sentence")
    }

    func testAPageStartingSomethingIsNeverJoined() {
        XCTAssertNil(PDFParser.pageJoin(tail: "the argument continues", head: "Chapter Two"),
                     "a capital opens something new")
        XCTAssertNil(PDFParser.pageJoin(tail: "the exam-", head: "Ple"))
        XCTAssertNil(PDFParser.pageJoin(tail: "the exam-", head: "12 tables follow"))
        XCTAssertNil(PDFParser.pageJoin(tail: "the argument continues", head: nil))
        XCTAssertNil(PDFParser.pageJoin(tail: nil, head: "and so on"))
        XCTAssertNil(PDFParser.pageJoin(tail: "1990-", head: "1995 was the year"),
                     "a digit before the hyphen is a range, not a broken word")
    }

    // MARK: - The builder

    func testAContinuationExtendsTheParagraphInsteadOfStartingOne() {
        let builder = BookContentBuilder()
        builder.append(cleaned: "The word is exam")
        builder.append(continuation: "ple.", joiner: "")
        builder.append(cleaned: "A new paragraph.")

        let content = builder.build()
        XCTAssertEqual(content.paragraphs.count, 2)
        XCTAssertEqual(content.paragraphText(content.paragraphs[0]), "The word is example.")
        XCTAssertEqual(content.paragraphText(content.paragraphs[1]), "A new paragraph.")
        // The invariant the corpus test checks on every file: paragraphs tile
        // the text, joined by exactly one separator.
        let separator = (BookContentBuilder.paragraphSeparator as NSString).length
        XCTAssertEqual(content.paragraphs[1].location,
                       content.paragraphs[0].range.upperBoundExclusive + separator)
        XCTAssertEqual(content.paragraphs[1].range.upperBoundExclusive, content.utf16Length)
    }

    func testAContinuationWithNothingToContinueIsRefused() {
        let builder = BookContentBuilder()
        XCTAssertNil(builder.append(continuation: "orphan", joiner: " "))
        XCTAssertTrue(builder.isEmpty)
    }

    // MARK: - End to end

    /// Draws each page's text as one block, so the last line of a page really
    /// is the last thing on it.
    private func makePDF(named name: String, pages: [String]) throws -> URL {
        let url = workDirectory.appendingPathComponent(name)
        var mediaBox = CGRect(x: 0, y: 0, width: 612, height: 792)
        guard let context = CGContext(url as CFURL, mediaBox: &mediaBox, nil) else {
            throw XCTSkip("Unable to create a PDF context on this platform")
        }
        let font = CTFontCreateWithName("Helvetica" as CFString, 16, nil)
        for page in pages {
            context.beginPDFPage(nil)
            let attributed = NSAttributedString(string: page, attributes: [.font: font as Any])
            let framesetter = CTFramesetterCreateWithAttributedString(attributed)
            let path = CGPath(rect: CGRect(x: 54, y: 54, width: 504, height: 684), transform: nil)
            CTFrameDraw(CTFramesetterCreateFrame(framesetter, CFRange(location: 0, length: 0), path, nil),
                        context)
            context.endPDFPage()
        }
        context.closePDF()
        return url
    }

    func testAWordBrokenAcrossThePageBreakIsRejoined() throws {
        let url = try makePDF(named: "broken.pdf", pages: [
            "The witness described a most unusual circum-",
            "stance, and the room fell silent."
        ])
        let content = try PDFParser().parse(url: url).content
        XCTAssertTrue(content.fullText.contains("unusual circumstance, and the room fell silent"),
                      "got: \(content.fullText)")
        XCTAssertFalse(content.fullText.contains("circum-"), "the hyphen survived: \(content.fullText)")
        XCTAssertEqual(content.paragraphs.count, 1, "one sentence is one paragraph")
    }

    func testASentenceRunningOverThePageBreakIsOneParagraph() throws {
        let url = try makePDF(named: "running.pdf", pages: [
            "The argument of the first witness ran on",
            "past the foot of the page and ended here."
        ])
        let content = try PDFParser().parse(url: url).content
        XCTAssertTrue(content.fullText.contains("ran on past the foot"), "got: \(content.fullText)")
        XCTAssertEqual(content.paragraphs.count, 1)
    }

    func testAPageThatStartsAParagraphStaysSeparate() throws {
        let url = try makePDF(named: "separate.pdf", pages: [
            "The argument of the first witness ended here.",
            "Another matter entirely opens the second page."
        ])
        let content = try PDFParser().parse(url: url).content
        XCTAssertEqual(content.paragraphs.count, 2)
    }

    /// The position map is the thing a join could most easily break: the two
    /// halves of the joined paragraph sit on *different pages*, so the map has
    /// to close page N at the join rather than at the paragraph.
    func testTheMapStillFindsBothHalvesOfAJoinedParagraph() throws {
        let url = try makePDF(named: "mapped.pdf", pages: [
            "The witness described a most unusual circum-",
            "stance, and the room fell silent."
        ])
        let parsed = try PDFParser().parse(url: url)
        let content = parsed.content
        let map = try XCTUnwrap(content.pdfMap)
        let ns = content.fullText as NSString
        XCTAssertEqual(map.pages.count, 2)

        let first = ns.range(of: "witness")
        let second = ns.range(of: "silent")
        XCTAssertNotEqual(first.location, NSNotFound)
        XCTAssertNotEqual(second.location, NSNotFound)
        XCTAssertEqual(try XCTUnwrap(map.rawRange(forCleanRange: first)).pageIndex, 0)
        XCTAssertEqual(try XCTUnwrap(map.rawRange(forCleanRange: second)).pageIndex, 1,
                       "the second half of the paragraph still belongs to page 2")

        // Segments stay monotonic on both sides, which is what the corpus test
        // asserts for every file.
        for page in map.pages {
            var previousClean = 0
            var previousRaw = 0
            for segment in page.segments {
                XCTAssertGreaterThanOrEqual(segment.cleanStart, previousClean)
                XCTAssertGreaterThanOrEqual(segment.rawStart, previousRaw)
                previousClean = segment.cleanEnd
                previousRaw = segment.rawEnd
            }
        }
    }

    // MARK: - Outline collisions

    /// Several outline entries can land on the same offset — a part title and
    /// its first chapter, or a run of entries pointing at plates that have no
    /// text of their own and all fall through to the same later page. Which one
    /// survives must not be up to `sort`.
    func testOutlineEntriesAtTheSameOffsetResolveDeterministically() throws {
        let source = try makePDF(named: "outline-source.pdf", pages: [
            "The first page carries some ordinary prose about alpha.",
            "The second page carries some ordinary prose about bravo.",
            "The third page carries some ordinary prose about charlie."
        ])
        let document = try XCTUnwrap(PDFDocument(url: source))
        let root = PDFOutline()
        // Three entries, all pointing at page 2, in outline order.
        for (slot, title) in ["Part Two", "Chapter Three", "Section Four"].enumerated() {
            let page = try XCTUnwrap(document.page(at: 2))
            let child = PDFOutline()
            child.label = title
            let bounds = page.bounds(for: .mediaBox)
            child.destination = PDFDestination(page: page,
                                               at: CGPoint(x: bounds.minX + 1, y: bounds.maxY - 1))
            root.insertChild(child, at: slot)
        }
        document.outlineRoot = root
        let url = workDirectory.appendingPathComponent("outline-collision.pdf")
        XCTAssertTrue(document.write(to: url))

        let reloaded = try XCTUnwrap(PDFDocument(url: url))
        try XCTSkipIf(reloaded.outlineRoot?.numberOfChildren ?? 0 < 3,
                      "PDFKit did not round-trip the outline on this OS")

        // Run it several times: an unstable sort is allowed to give a different
        // answer each time, and once would not prove anything.
        var titles: [[String]] = []
        for _ in 0..<5 {
            titles.append(try PDFParser().parse(url: url).content.chapters.map(\.title))
        }
        XCTAssertEqual(Set(titles.map { $0.joined(separator: "|") }).count, 1,
                       "the chapter list changed between identical parses: \(titles)")
        XCTAssertEqual(titles[0], ["Beginning", "Part Two"],
                       "the first entry in outline order wins its offset")
    }
}
