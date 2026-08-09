import XCTest
import ZIPFoundation
@testable import Hearsay

/// Builds a minimal but valid EPUB in a temp directory and parses it.
final class EPUBParserTests: XCTestCase {

    private var workDirectory: URL!

    override func setUpWithError() throws {
        workDirectory = FileManager.default.temporaryDirectory
            .appendingPathComponent("HearsayEPUBTests-\(UUID().uuidString)", isDirectory: true)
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

    /// Free-form fixture: every entry is a container-relative path and its
    /// bytes. Used by the tests that need a shape the standard fixture can't
    /// express (namespaced OPF, UTF-16 documents, an encryption manifest…).
    private func makeEPUB(files: [String: Data], named name: String = "custom.epub") throws -> URL {
        let fm = FileManager.default
        let root = workDirectory.appendingPathComponent("payload-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: root, withIntermediateDirectories: true)
        for (path, data) in files {
            let url = root.appendingPathComponent(path)
            try fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try data.write(to: url)
        }
        let destination = workDirectory.appendingPathComponent(name)
        try fm.zipItem(at: root, to: destination, shouldKeepParent: false)
        return destination
    }

    private static let container = Data("""
    <?xml version="1.0" encoding="UTF-8"?>
    <container version="1.0" xmlns="urn:oasis:names:tc:opendocument:xmlns:container">
      <rootfiles>
        <rootfile full-path="OEBPS/content.opf" media-type="application/oebps-package+xml"/>
      </rootfiles>
    </container>
    """.utf8)

    /// A package document listing `items` in the manifest and `spine` in the
    /// spine, with optional extra attributes on `<spine>`.
    private static func opf(manifest: String, spine: String, spineAttributes: String = "") -> Data {
        Data("""
        <?xml version="1.0" encoding="UTF-8"?>
        <package xmlns="http://www.idpf.org/2007/opf" version="3.0" unique-identifier="bookid">
          <metadata xmlns:dc="http://purl.org/dc/elements/1.1/">
            <dc:title>Fixture</dc:title>
            <dc:identifier id="bookid">urn:uuid:1</dc:identifier>
            <dc:language>en</dc:language>
          </metadata>
          <manifest>
        \(manifest)
          </manifest>
          <spine \(spineAttributes)>
        \(spine)
          </spine>
        </package>
        """.utf8)
    }

    private static func xhtml(_ body: String) -> Data {
        Data("""
        <?xml version="1.0" encoding="UTF-8"?>
        <!DOCTYPE html>
        <html xmlns="http://www.w3.org/1999/xhtml" xmlns:epub="http://www.idpf.org/2007/ops">
          <head><title>Doc</title></head>
          <body>
        \(body)
          </body>
        </html>
        """.utf8)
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

    /// A chapter must start *on* its first paragraph, not on the blank line
    /// before it: an offset inside the paragraph separator snaps backwards to
    /// the previous chapter's last word when the engine seeks to it, so
    /// "next chapter" would land one word short of the chapter.
    func testChaptersStartOnAParagraphBoundary() throws {
        let url = try makeEPUB()
        let content = try EPUBParser().parse(url: url).content
        let paragraphStarts = Set(content.paragraphs.map(\.location))

        for chapter in content.chapters {
            XCTAssertTrue(paragraphStarts.contains(chapter.location),
                          "chapter “\(chapter.title)” starts at \(chapter.location), which is not a paragraph start")
            XCTAssertEqual(content.chapterIndex(for: chapter.location), chapter.index)
        }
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

    // MARK: - E1: no text outside the whitelisted block tags is lost

    func testTextOutsideKnownBlockTagsSurvives() throws {
        let body = """
        Bare body text.
        <section><h2>Section Heading</h2>Loose section text.</section>
        <figure><figcaption>A caption under a picture.</figcaption></figure>
        <aside>An aside worth hearing.</aside>
        <mycustomtag>Custom tag text.</mycustomtag>
        <div>Div text.</div>
        """
        let url = try makeEPUB(files: [
            "mimetype": Data("application/epub+zip".utf8),
            "META-INF/container.xml": Self.container,
            "OEBPS/content.opf": Self.opf(manifest: #"    <item id="c1" href="c1.xhtml" media-type="application/xhtml+xml"/>"#,
                                          spine: #"    <itemref idref="c1"/>"#),
            "OEBPS/c1.xhtml": Self.xhtml(body)
        ])
        let content = try EPUBParser().parse(url: url).content
        for expected in ["Bare body text.", "Section Heading", "Loose section text.",
                         "A caption under a picture.", "An aside worth hearing.",
                         "Custom tag text.", "Div text."] {
            XCTAssertTrue(content.fullText.contains(expected), "lost “\(expected)”")
        }
        // The heading is still recognisable as one.
        XCTAssertTrue(content.paragraphs.contains { content.paragraphText($0) == "Section Heading" && $0.isHeading })
    }

    // MARK: - E2: encryption.xml is not automatically DRM

    func testObfuscatedFontsDoNotBlockImport() throws {
        let encryption = """
        <?xml version="1.0" encoding="UTF-8"?>
        <encryption xmlns="urn:oasis:names:tc:opendocument:xmlns:container"
                    xmlns:enc="http://www.w3.org/2001/04/xmlenc#">
          <enc:EncryptedData>
            <enc:EncryptionMethod Algorithm="http://www.idpf.org/2008/embedding"/>
            <enc:CipherData><enc:CipherReference URI="OEBPS/fonts/body.otf"/></enc:CipherData>
          </enc:EncryptedData>
        </encryption>
        """
        let url = try makeEPUB(files: [
            "META-INF/container.xml": Self.container,
            "META-INF/encryption.xml": Data(encryption.utf8),
            "OEBPS/fonts/body.otf": Data([0x00, 0x01]),
            "OEBPS/content.opf": Self.opf(manifest: #"    <item id="c1" href="c1.xhtml" media-type="application/xhtml+xml"/>"#,
                                          spine: #"    <itemref idref="c1"/>"#),
            "OEBPS/c1.xhtml": Self.xhtml("<p>Readable despite the scrambled font.</p>")
        ])
        let content = try EPUBParser().parse(url: url).content
        XCTAssertTrue(content.fullText.contains("Readable despite the scrambled font."))
    }

    func testEncryptedSpineDocumentIsRejected() throws {
        let encryption = """
        <?xml version="1.0" encoding="UTF-8"?>
        <encryption xmlns="urn:oasis:names:tc:opendocument:xmlns:container"
                    xmlns:enc="http://www.w3.org/2001/04/xmlenc#">
          <enc:EncryptedData>
            <enc:EncryptionMethod Algorithm="http://www.w3.org/2001/04/xmlenc#aes256-cbc"/>
            <enc:CipherData><enc:CipherReference URI="OEBPS/c1.xhtml"/></enc:CipherData>
          </enc:EncryptedData>
        </encryption>
        """
        let url = try makeEPUB(files: [
            "META-INF/container.xml": Self.container,
            "META-INF/encryption.xml": Data(encryption.utf8),
            "OEBPS/content.opf": Self.opf(manifest: #"    <item id="c1" href="c1.xhtml" media-type="application/xhtml+xml"/>"#,
                                          spine: #"    <itemref idref="c1"/>"#),
            "OEBPS/c1.xhtml": Self.xhtml("<p>Never reached.</p>")
        ])
        XCTAssertThrowsError(try EPUBParser().parse(url: url)) { error in
            guard case ParseError.malformedEPUB(let detail) = error else {
                return XCTFail("expected malformedEPUB, got \(error)")
            }
            XCTAssertTrue(detail.contains("DRM"), detail)
        }
    }

    // MARK: - E3: namespace-prefixed package documents

    func testNamespacePrefixedOPFParses() throws {
        let opf = """
        <?xml version="1.0" encoding="UTF-8"?>
        <opf:package xmlns:opf="http://www.idpf.org/2007/opf" version="2.0" unique-identifier="bookid">
          <opf:metadata xmlns:dc="http://purl.org/dc/elements/1.1/">
            <dc:title>Prefixed</dc:title>
            <dc:creator>P. Refix</dc:creator>
            <dc:identifier id="bookid">urn:uuid:2</dc:identifier>
          </opf:metadata>
          <opf:manifest>
            <opf:item opf:id="c1" opf:href="c1.xhtml" opf:media-type="application/xhtml+xml"/>
          </opf:manifest>
          <opf:spine>
            <opf:itemref opf:idref="c1"/>
          </opf:spine>
        </opf:package>
        """
        let url = try makeEPUB(files: [
            "META-INF/container.xml": Self.container,
            "OEBPS/content.opf": Data(opf.utf8),
            "OEBPS/c1.xhtml": Self.xhtml("<h1>Prefixed Heading</h1><p>Prefixed body text.</p>")
        ])
        let parsed = try EPUBParser().parse(url: url)
        XCTAssertEqual(parsed.title, "Prefixed")
        XCTAssertEqual(parsed.author, "P. Refix")
        XCTAssertTrue(parsed.content.fullText.contains("Prefixed body text."))
        XCTAssertEqual(parsed.content.chapters.count, 1)
    }

    // MARK: - E4: per-document text encoding

    func testUTF16SpineDocumentDecodes() throws {
        let text = """
        <?xml version="1.0" encoding="UTF-16"?>
        <html xmlns="http://www.w3.org/1999/xhtml"><body><p>Grüße aus München — ünïcode.</p></body></html>
        """
        var utf16 = Data([0xFF, 0xFE])
        utf16.append(text.data(using: .utf16LittleEndian)!)
        let url = try makeEPUB(files: [
            "META-INF/container.xml": Self.container,
            "OEBPS/content.opf": Self.opf(manifest: #"    <item id="c1" href="c1.xhtml" media-type="application/xhtml+xml"/>"#,
                                          spine: #"    <itemref idref="c1"/>"#),
            "OEBPS/c1.xhtml": utf16
        ])
        let content = try EPUBParser().parse(url: url).content
        XCTAssertTrue(content.fullText.contains("Grüße aus München — ünïcode."), content.fullText)
    }

    func testDecodeTextHonoursBOMsAndDeclarations() {
        var be = Data([0xFE, 0xFF])
        be.append("<p>big endian</p>".data(using: .utf16BigEndian)!)
        XCTAssertEqual(EPUBParser.decodeText(be), "<p>big endian</p>")

        var bom = Data([0xEF, 0xBB, 0xBF])
        bom.append(Data("<p>utf8</p>".utf8))
        XCTAssertEqual(EPUBParser.decodeText(bom), "<p>utf8</p>")

        // Latin-1 payload that is not valid UTF-8, announced in the
        // declaration: it used to come back nil or as replacement characters.
        let declared = "<?xml version=\"1.0\" encoding=\"ISO-8859-1\"?><p>café</p>"
        let latin1 = declared.data(using: .isoLatin1)!
        XCTAssertEqual(EPUBParser.decodeText(latin1), declared)
    }

    // MARK: - E5: chapters from the table of contents

    func testNavDocumentDrivesChapters() throws {
        let nav = """
        <?xml version="1.0" encoding="UTF-8"?>
        <html xmlns="http://www.w3.org/1999/xhtml" xmlns:epub="http://www.idpf.org/2007/ops">
          <body>
            <nav epub:type="toc">
              <ol>
                <li><a href="c1.xhtml">Opening</a></li>
                <li><a href="c1.xhtml#middle">Interlude</a></li>
                <li><a href="c2.xhtml">Closing</a></li>
              </ol>
            </nav>
          </body>
        </html>
        """
        let manifest = """
            <item id="nav" href="nav.xhtml" media-type="application/xhtml+xml" properties="nav"/>
            <item id="c1" href="c1.xhtml" media-type="application/xhtml+xml"/>
            <item id="c2" href="c2.xhtml" media-type="application/xhtml+xml"/>
        """
        let spine = """
            <itemref idref="c1"/>
            <itemref idref="c2"/>
        """
        let url = try makeEPUB(files: [
            "META-INF/container.xml": Self.container,
            "OEBPS/content.opf": Self.opf(manifest: manifest, spine: spine),
            "OEBPS/nav.xhtml": Data(nav.utf8),
            "OEBPS/c1.xhtml": Self.xhtml("<p>First half.</p><p id=\"middle\">Second half.</p>"),
            "OEBPS/c2.xhtml": Self.xhtml("<p>The end.</p>")
        ])
        let content = try EPUBParser().parse(url: url).content

        XCTAssertEqual(content.chapters.map(\.title), ["Opening", "Interlude", "Closing"])
        XCTAssertEqual(content.chapters.map(\.index), [0, 1, 2])
        // Two chapters share one spine file, and the fragment resolves to the
        // paragraph it names.
        let paragraphStarts = Dictionary(uniqueKeysWithValues: content.paragraphs.map { (content.paragraphText($0), $0.location) })
        XCTAssertEqual(content.chapters[0].location, paragraphStarts["First half."])
        XCTAssertEqual(content.chapters[1].location, paragraphStarts["Second half."])
        XCTAssertEqual(content.chapters[2].location, paragraphStarts["The end."])
        XCTAssertEqual(content.chapters.last?.range.upperBoundExclusive, content.utf16Length)
        for chapter in content.chapters {
            XCTAssertEqual(content.chapterIndex(for: chapter.location), chapter.index)
        }
    }

    func testNCXDrivesChaptersWhenThereIsNoNavDocument() throws {
        let ncx = """
        <?xml version="1.0" encoding="UTF-8"?>
        <ncx xmlns="http://www.daisy.org/z3986/2005/ncx/" version="2005-1">
          <navMap>
            <navPoint id="n1" playOrder="1">
              <navLabel><text>Part the First</text></navLabel>
              <content src="c1.xhtml"/>
            </navPoint>
            <navPoint id="n2" playOrder="2">
              <navLabel><text>Part the Second</text></navLabel>
              <content src="c2.xhtml"/>
            </navPoint>
          </navMap>
        </ncx>
        """
        let manifest = """
            <item id="ncx" href="toc.ncx" media-type="application/x-dtbncx+xml"/>
            <item id="c1" href="c1.xhtml" media-type="application/xhtml+xml"/>
            <item id="c2" href="c2.xhtml" media-type="application/xhtml+xml"/>
        """
        let spine = """
            <itemref idref="c1"/>
            <itemref idref="c2"/>
        """
        let url = try makeEPUB(files: [
            "META-INF/container.xml": Self.container,
            "OEBPS/content.opf": Self.opf(manifest: manifest, spine: spine, spineAttributes: #"toc="ncx""#),
            "OEBPS/toc.ncx": Data(ncx.utf8),
            "OEBPS/c1.xhtml": Self.xhtml("<h1>Ignored Heading</h1><p>One.</p>"),
            "OEBPS/c2.xhtml": Self.xhtml("<p>Two.</p>")
        ])
        let content = try EPUBParser().parse(url: url).content
        XCTAssertEqual(content.chapters.map(\.title), ["Part the First", "Part the Second"])
    }

    /// No nav, no NCX: the per-spine-file chapters of the original parser.
    func testChaptersFallBackToSpineFilesWithoutATableOfContents() throws {
        let url = try makeEPUB()
        let content = try EPUBParser().parse(url: url).content
        XCTAssertEqual(content.chapters.map(\.title), ["The Opening", "The Closing"])
    }

    // MARK: - E6: ruby readings and footnote markers are not spoken

    func testRubyAndFootnoteMarkersAreDropped() throws {
        let body = """
        <p>The <ruby>漢<rp>(</rp><rt>kan</rt><rp>)</rp></ruby> word.</p>
        <p>A claim<sup>12</sup> and another<a epub:type="noteref" href="notes.xhtml#n2">[2]</a> claim.</p>
        <p>Water is H<sub>2</sub>O and e = mc<sup>power</sup> here.</p>
        """
        let url = try makeEPUB(files: [
            "META-INF/container.xml": Self.container,
            "OEBPS/content.opf": Self.opf(manifest: #"    <item id="c1" href="c1.xhtml" media-type="application/xhtml+xml"/>"#,
                                          spine: #"    <itemref idref="c1"/>"#),
            "OEBPS/c1.xhtml": Self.xhtml(body)
        ])
        let text = try EPUBParser().parse(url: url).content.fullText

        XCTAssertTrue(text.contains("The 漢 word."), text)
        XCTAssertFalse(text.contains("kan"), text)
        XCTAssertFalse(text.contains("("), text)
        XCTAssertTrue(text.contains("A claim and another claim."), text)
        XCTAssertFalse(text.contains("12"), text)
        XCTAssertFalse(text.contains("[2]"), text)
        // An ordinary superscript is content, not a marker.
        XCTAssertTrue(text.contains("mcpower"), text)
        XCTAssertTrue(text.contains("H2O"), text)
    }

    func testFootnoteMarkerRecognition() {
        for marker in ["1", "[1]", "(23)", "*", "†", "[*]", " 4 "] {
            XCTAssertTrue(EPUBParser.isFootnoteMarker(marker), marker)
        }
        for prose in ["", "note", "1a", "2nd", "a very long superscript", "x"] {
            XCTAssertFalse(EPUBParser.isFootnoteMarker(prose), prose)
        }
    }

    // MARK: - E7: line breaks, MathML and SVG

    /// A stanza is one paragraph whose lines survive as lines, and the blank
    /// line between stanzas is a paragraph break. Reading verse as one long
    /// run-on was the visible half of this; the other half is that a book
    /// converted from hard-wrapped plain text writes its paragraph breaks the
    /// same way, so a lone break must *not* split.
    func testVerseKeepsItsLinesAndDoubleBreaksSplitParagraphs() throws {
        let body = """
        <p>In the desert<br/>I saw a creature, naked, bestial,<br/>Who squatted upon the ground.<br/><br/>I said: "Is it good, friend?"<br/>"It is bitter — bitter," he answered.</p>
        """
        let url = try makeEPUB(files: [
            "META-INF/container.xml": Self.container,
            "OEBPS/content.opf": Self.opf(manifest: #"    <item id="c1" href="c1.xhtml" media-type="application/xhtml+xml"/>"#,
                                          spine: #"    <itemref idref="c1"/>"#),
            "OEBPS/c1.xhtml": Self.xhtml(body)
        ])
        let content = try EPUBParser().parse(url: url).content
        let texts = content.paragraphs.map { content.paragraphText($0) }

        XCTAssertEqual(texts.count, 2, "\(texts)")
        XCTAssertEqual(texts[0], """
        In the desert
        I saw a creature, naked, bestial,
        Who squatted upon the ground.
        """)
        XCTAssertEqual(texts[1].components(separatedBy: "\n").count, 2, texts[1])
        // The lines are inside the paragraph, not paragraphs of their own.
        XCTAssertFalse(content.fullText.contains("\n\n\n"), content.fullText.debugDescription)
    }

    func testPiecesRules() {
        let sentinel = String(EPUBParser.lineBreakSentinel)
        func texts(_ raw: String) -> [String] { EPUBParser.pieces(from: raw).map(\.text) }
        XCTAssertEqual(texts("one line"), ["one line"])
        XCTAssertEqual(texts("  padded   and   sloppy "), ["padded and sloppy"])
        XCTAssertEqual(texts("a\(sentinel)b"), ["a\nb"])
        XCTAssertEqual(texts("a \(sentinel) b"), ["a\nb"])
        XCTAssertEqual(texts("a\(sentinel)\(sentinel)b"), ["a", "b"])
        XCTAssertEqual(texts("\(sentinel)a\(sentinel)"), ["a"])
        XCTAssertEqual(texts("\(sentinel)\(sentinel)"), [])
        XCTAssertEqual(texts("   "), [])
    }

    /// `alttext` wins; a flat expression is folded into the sentence; a
    /// two-dimensional one is dropped rather than read in the wrong order —
    /// and its TeX fallback is never spoken either way.
    func testMathMLIsSpokenOrDroppedButNeverGarbled() throws {
        let body = """
        <p>Einstein wrote <math alttext="e equals m c squared"><mi>E</mi><mo>=</mo><mi>m</mi><msup><mi>c</mi><mn>2</mn></msup></math> in 1905.</p>
        <p>Let <math><mi>x</mi><mo>=</mo><mn>2</mn></math> and stop.</p>
        <p>A half is <math><mfrac><mn>1</mn><mn>2</mn></mfrac></math> exactly.</p>
        <p>TeX lives <math><semantics><mrow><mi>y</mi></mrow><annotation encoding="application/x-tex">\\frac{1}{2}</annotation></semantics></math> here.</p>
        <p>Water is <math><msub><mi>H</mi><mn>2</mn></msub><mi>O</mi></math> still.</p>
        """
        let url = try makeEPUB(files: [
            "META-INF/container.xml": Self.container,
            "OEBPS/content.opf": Self.opf(manifest: #"    <item id="c1" href="c1.xhtml" media-type="application/xhtml+xml"/>"#,
                                          spine: #"    <itemref idref="c1"/>"#),
            "OEBPS/c1.xhtml": Self.xhtml(body)
        ])
        let content = try EPUBParser().parse(url: url).content
        let texts = content.paragraphs.map { content.paragraphText($0) }

        XCTAssertEqual(texts[0], "Einstein wrote e equals m c squared in 1905.")
        XCTAssertEqual(texts[1], "Let x = 2 and stop.")
        // The fraction would have said "1 2"; saying nothing is the lesser lie.
        XCTAssertEqual(texts[2], "A half is exactly.")
        XCTAssertEqual(texts[3], "TeX lives y here.")
        XCTAssertFalse(content.fullText.contains("frac"), content.fullText)
        // A subscript is close enough to how it is read aloud to keep.
        XCTAssertEqual(texts[4], "Water is H 2 O still.")
    }

    func testInvisibleMathOperatorsAreStripped() throws {
        let body = "<p>Then <math><mi>f</mi><mo>\u{2061}</mo><mi>x</mi></math> follows.</p>"
        let url = try makeEPUB(files: [
            "META-INF/container.xml": Self.container,
            "OEBPS/content.opf": Self.opf(manifest: #"    <item id="c1" href="c1.xhtml" media-type="application/xhtml+xml"/>"#,
                                          spine: #"    <itemref idref="c1"/>"#),
            "OEBPS/c1.xhtml": Self.xhtml(body)
        ])
        let text = try EPUBParser().parse(url: url).content.fullText
        XCTAssertEqual(text, "Then f x follows.")
    }

    /// A fixed-layout page — the whole thing inside one `<svg>` — used to
    /// import as nothing at all, because SVG was skipped wholesale.
    func testSVGTextIsReadAndAnSVGOnlyPageIsNotEmpty() throws {
        let body = """
        <div>
          <svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 100 100">
            <title>Page four</title>
            <image href="page4.jpg"/>
            <text x="10" y="20">The first line of the page.</text>
            <text x="10" y="40">And <tspan>the second</tspan> line.</text>
            <rect x="0" y="0" width="10" height="10"/>
          </svg>
        </div>
        """
        let url = try makeEPUB(files: [
            "META-INF/container.xml": Self.container,
            "OEBPS/content.opf": Self.opf(manifest: #"    <item id="c1" href="c1.xhtml" media-type="application/xhtml+xml"/>"#,
                                          spine: #"    <itemref idref="c1"/>"#),
            "OEBPS/c1.xhtml": Self.xhtml(body)
        ])
        let content = try EPUBParser().parse(url: url).content

        XCTAssertTrue(content.fullText.contains("The first line of the page."), content.fullText)
        XCTAssertTrue(content.fullText.contains("And the second line."), content.fullText)
        XCTAssertTrue(content.fullText.contains("Page four"), content.fullText)
        // Each run is a line, and the geometry contributes nothing.
        XCTAssertEqual(content.paragraphs.count, 1)
        XCTAssertFalse(content.fullText.contains("page4.jpg"), content.fullText)
    }

    /// A book with no text layer at all still fails, and with the error that
    /// says why.
    func testImageOnlyBookStillThrowsNoReadableText() throws {
        let body = """
        <div><svg xmlns="http://www.w3.org/2000/svg"><image href="page1.jpg"/></svg></div>
        """
        let url = try makeEPUB(files: [
            "META-INF/container.xml": Self.container,
            "OEBPS/content.opf": Self.opf(manifest: #"    <item id="c1" href="c1.xhtml" media-type="application/xhtml+xml"/>"#,
                                          spine: #"    <itemref idref="c1"/>"#),
            "OEBPS/c1.xhtml": Self.xhtml(body)
        ])
        XCTAssertThrowsError(try EPUBParser().parse(url: url)) { error in
            XCTAssertEqual(error as? ParseError, .noReadableText)
        }
    }

    // MARK: - v1.6 §4: inline formatting survives as StyleRuns

    /// The offsets are the whole point: a run recorded against the raw markup
    /// would be wrong the moment whitespace collapsed, so `pieces(from:)`
    /// collapses and records in one pass. Every assertion here is "the styled
    /// substring is exactly the word the markup emphasised".
    func testInlineStylesSurviveWithCorrectOffsets() throws {
        let body = """
        <p>The <em>Pequod</em> sailed, and <strong>nothing</strong> was <em>ever</em> the same.</p>
        <p>Type <code>xcodegen generate</code> first.</p>
        <p>A <strong><em>doubly</em></strong> marked word.</p>
        <p>Plain from end to end.</p>
        """
        let url = try makeEPUB(files: [
            "META-INF/container.xml": Self.container,
            "OEBPS/content.opf": Self.opf(manifest: #"    <item id="c1" href="c1.xhtml" media-type="application/xhtml+xml"/>"#,
                                          spine: #"    <itemref idref="c1"/>"#),
            "OEBPS/c1.xhtml": Self.xhtml(body)
        ])
        let content = try EPUBParser().parse(url: url).content

        func styled(_ index: Int) -> [(String, TextStyle)] {
            let paragraph = content.paragraphs[index]
            let ns = content.paragraphText(paragraph) as NSString
            return paragraph.styles.map { (ns.substring(with: $0.range), $0.style) }
        }

        XCTAssertEqual(content.paragraphText(content.paragraphs[0]),
                       "The Pequod sailed, and nothing was ever the same.")
        XCTAssertEqual(styled(0).map(\.0), ["Pequod", "nothing", "ever"])
        XCTAssertEqual(styled(0).map(\.1), [.italic, .bold, .italic])

        // A styled phrase stays one run: the space inside it is not a seam.
        XCTAssertEqual(styled(1).map(\.0), ["xcodegen generate"])
        XCTAssertEqual(styled(1).map(\.1), [.monospaced])

        XCTAssertEqual(styled(2).map(\.0), ["doubly"])
        XCTAssertEqual(styled(2).first?.1, [.bold, .italic])

        XCTAssertTrue(content.paragraphs[3].styles.isEmpty)
    }

    /// Emphasis that spans a verse line break keeps going across the newline,
    /// and every run stays inside its own paragraph.
    func testStylesSpanLineBreaksAndStayInsideTheirParagraph() throws {
        let body = "<p><em>One line<br/>and the next</em> then plain.<br/><br/><em>New</em> paragraph.</p>"
        let url = try makeEPUB(files: [
            "META-INF/container.xml": Self.container,
            "OEBPS/content.opf": Self.opf(manifest: #"    <item id="c1" href="c1.xhtml" media-type="application/xhtml+xml"/>"#,
                                          spine: #"    <itemref idref="c1"/>"#),
            "OEBPS/c1.xhtml": Self.xhtml(body)
        ])
        let content = try EPUBParser().parse(url: url).content

        XCTAssertEqual(content.paragraphs.count, 2)
        let first = content.paragraphs[0]
        let firstText = content.paragraphText(first) as NSString
        XCTAssertEqual(firstText as String, "One line\nand the next then plain.")
        XCTAssertEqual(first.styles.map { firstText.substring(with: $0.range) },
                       ["One line\nand the next"])

        let second = content.paragraphs[1]
        let secondText = content.paragraphText(second) as NSString
        XCTAssertEqual(second.styles.map { secondText.substring(with: $0.range) }, ["New"])

        for paragraph in content.paragraphs {
            for run in paragraph.styles {
                XCTAssertGreaterThanOrEqual(run.location, 0)
                XCTAssertLessThanOrEqual(run.upperBoundExclusive, paragraph.length)
            }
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
