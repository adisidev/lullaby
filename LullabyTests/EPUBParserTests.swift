import XCTest
import ZIPFoundation
@testable import Lullaby

/// Builds a minimal but valid EPUB in a temp directory and parses it.
final class EPUBParserTests: XCTestCase {

    private var workDirectory: URL!

    override func setUpWithError() throws {
        workDirectory = FileManager.default.temporaryDirectory
            .appendingPathComponent("LullabyEPUBTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: workDirectory, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        if let workDirectory { try? FileManager.default.removeItem(at: workDirectory) }
    }

    // MARK: - Fixture

    private func makeEPUB(named name: String = "fixture.epub") throws -> URL {
        let fm = FileManager.default
        let root = workDirectory.appendingPathComponent("payload", isDirectory: true)
        let metaInf = root.appendingPathComponent("META-INF", isDirectory: true)
        let oebps = root.appendingPathComponent("OEBPS", isDirectory: true)
        try fm.createDirectory(at: metaInf, withIntermediateDirectories: true)
        try fm.createDirectory(at: oebps, withIntermediateDirectories: true)

        try "application/epub+zip".write(to: root.appendingPathComponent("mimetype"),
                                         atomically: true, encoding: .utf8)

        try """
        <?xml version="1.0" encoding="UTF-8"?>
        <container version="1.0" xmlns="urn:oasis:names:tc:opendocument:xmlns:container">
          <rootfiles>
            <rootfile full-path="OEBPS/content.opf" media-type="application/oebps-package+xml"/>
          </rootfiles>
        </container>
        """.write(to: metaInf.appendingPathComponent("container.xml"), atomically: true, encoding: .utf8)

        try """
        <?xml version="1.0" encoding="UTF-8"?>
        <package xmlns="http://www.idpf.org/2007/opf" version="3.0" unique-identifier="bookid">
          <metadata xmlns:dc="http://purl.org/dc/elements/1.1/">
            <dc:title>The Very Small Book</dc:title>
            <dc:creator>Ada Testwright</dc:creator>
            <dc:identifier id="bookid">urn:uuid:11111111-2222-3333-4444-555555555555</dc:identifier>
            <dc:language>en</dc:language>
          </metadata>
          <manifest>
            <item id="ch1" href="chapter1.xhtml" media-type="application/xhtml+xml"/>
            <item id="ch2" href="chapter2.xhtml" media-type="application/xhtml+xml"/>
          </manifest>
          <spine>
            <itemref idref="ch1"/>
            <itemref idref="ch2"/>
          </spine>
        </package>
        """.write(to: oebps.appendingPathComponent("content.opf"), atomically: true, encoding: .utf8)

        try """
        <?xml version="1.0" encoding="UTF-8"?>
        <!DOCTYPE html>
        <html xmlns="http://www.w3.org/1999/xhtml">
          <head><title>Chapter One</title></head>
          <body>
            <h1>The Opening</h1>
            <p>Alpha paragraph in the first chapter.</p>
            <p>Beta paragraph   with   sloppy    spacing.</p>
            <blockquote><p>Quoted line that must not be duplicated.</p></blockquote>
          </body>
        </html>
        """.write(to: oebps.appendingPathComponent("chapter1.xhtml"), atomically: true, encoding: .utf8)

        try """
        <?xml version="1.0" encoding="UTF-8"?>
        <!DOCTYPE html>
        <html xmlns="http://www.w3.org/1999/xhtml">
          <head><title>Chapter Two</title></head>
          <body>
            <h2>The Closing</h2>
            <p>Gamma paragraph in the second chapter.</p>
            <ul><li>First list item.</li><li>Second list item.</li></ul>
          </body>
        </html>
        """.write(to: oebps.appendingPathComponent("chapter2.xhtml"), atomically: true, encoding: .utf8)

        let destination = workDirectory.appendingPathComponent(name)
        try fm.zipItem(at: root, to: destination, shouldKeepParent: false)
        return destination
    }

    // MARK: - Tests

    func testParsesMetadata() throws {
        let url = try makeEPUB()
        let parsed = try EPUBParser().parse(url: url)
        XCTAssertEqual(parsed.title, "The Very Small Book")
        XCTAssertEqual(parsed.author, "Ada Testwright")
    }

    func testChapterCountTitlesAndOrder() throws {
        let url = try makeEPUB()
        let content = try EPUBParser().parse(url: url).content

        XCTAssertEqual(content.chapters.count, 2)
        XCTAssertEqual(content.chapters[0].title, "The Opening")
        XCTAssertEqual(content.chapters[1].title, "The Closing")
        XCTAssertLessThan(content.chapters[0].location, content.chapters[1].location)
        XCTAssertEqual(content.chapters[0].index, 0)
        XCTAssertEqual(content.chapters[1].index, 1)

        // Chapter ranges must stay inside the text and not overlap.
        XCTAssertLessThanOrEqual(content.chapters[0].range.upperBoundExclusive,
                                 content.chapters[1].location)
        XCTAssertLessThanOrEqual(content.chapters[1].range.upperBoundExclusive,
                                 content.utf16Length)
    }

    func testParagraphTextAndOrder() throws {
        let url = try makeEPUB()
        let content = try EPUBParser().parse(url: url).content
        let texts = content.paragraphs.map { content.paragraphText($0) }

        XCTAssertEqual(texts, [
            "The Opening",
            "Alpha paragraph in the first chapter.",
            "Beta paragraph with sloppy spacing.",
            "Quoted line that must not be duplicated.",
            "The Closing",
            "Gamma paragraph in the second chapter.",
            "First list item.",
            "Second list item."
        ])

        XCTAssertTrue(content.paragraphs[0].isHeading)
        XCTAssertFalse(content.paragraphs[1].isHeading)
        XCTAssertTrue(content.paragraphs[4].isHeading)
    }

    func testNestedBlockElementsAreNotDuplicated() throws {
        let url = try makeEPUB()
        let content = try EPUBParser().parse(url: url).content
        let occurrences = content.fullText.components(separatedBy: "Quoted line that must not be duplicated.").count - 1
        XCTAssertEqual(occurrences, 1)
    }

    func testParagraphRangesRoundTripThroughFullText() throws {
        let url = try makeEPUB()
        let content = try EPUBParser().parse(url: url).content
        let ns = content.fullText as NSString
        for paragraph in content.paragraphs {
            XCTAssertGreaterThanOrEqual(paragraph.location, 0)
            XCTAssertLessThanOrEqual(paragraph.range.upperBoundExclusive, ns.length)
            XCTAssertEqual(ns.substring(with: paragraph.range), content.paragraphText(paragraph))
        }
        // Paragraphs appear in strictly increasing order.
        for i in 1..<content.paragraphs.count {
            XCTAssertGreaterThan(content.paragraphs[i].location, content.paragraphs[i - 1].location)
        }
    }

    func testMalformedArchiveThrows() throws {
        let bogus = workDirectory.appendingPathComponent("broken.epub")
        try Data("this is definitely not a zip file".utf8).write(to: bogus)
        XCTAssertThrowsError(try EPUBParser().parse(url: bogus)) { error in
            guard case ParseError.malformedEPUB = error else {
                return XCTFail("expected malformedEPUB, got \(error)")
            }
        }
    }
}
