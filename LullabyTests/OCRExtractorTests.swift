import CoreGraphics
import CoreText
import PDFKit
import XCTest
@testable import Lullaby

/// The OCR path, end to end, on a PDF that genuinely has no text layer.
///
/// The fixture is drawn as *pixels*: known text is rendered into a bitmap and
/// the bitmap is the only thing on the PDF page, so `PDFPage.string` is empty
/// and the parser has no choice but to recognise it. That exercises the real
/// contract — detection, Vision, synthetic page text, furniture stripping over
/// OCR'd lines, the position map, and the word geometry the reader draws with.
///
/// Vision's exact output varies by OS build, so every assertion about *text* is
/// fuzzy (case-insensitive substrings) and the whole suite skips rather than
/// fails if recognition comes back empty.
final class OCRExtractorTests: XCTestCase {

    private var workDirectory: URL!

    override func setUpWithError() throws {
        workDirectory = FileManager.default.temporaryDirectory
            .appendingPathComponent("LullabyOCRTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: workDirectory, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        if let workDirectory { try? FileManager.default.removeItem(at: workDirectory) }
    }

    // MARK: - Fixture

    private static let pageSize = CGSize(width: 612, height: 792)
    /// The bitmap is drawn at 2× the page size, which is roughly what a real
    /// 150 DPI scan looks like once PDFKit re-renders it for Vision.
    private static let bitmapScale: CGFloat = 2

    private static let firstPageLines = ["The quick brown fox",
                                         "jumps over the lazy dog",
                                         "Lullaby reads books aloud"]
    private static let secondPageLines = ["Recognition produces synthetic text",
                                          "which the cleaner treats normally"]

    /// The page number is drawn in the `- 7 -` decoration rather than as a bare
    /// `7`: Vision's line detector ignores a single isolated glyph, and a page
    /// number nobody recognises would make the "furniture is stripped"
    /// assertion below pass for the wrong reason. `PDFTextCleaner` undecorates
    /// it back to `7` before matching, so the rule under test is the same one.
    private static let pageNumbers = ["- 7 -", "- 8 -"]

    /// Renders `lines` plus a bottom-of-page page number into a bitmap and
    /// wraps that bitmap — and nothing else — in a PDF page.
    private func makeImageOnlyPDF(named name: String, pages: [(lines: [String], number: String)]) throws -> URL {
        let url = workDirectory.appendingPathComponent(name)
        var mediaBox = CGRect(origin: .zero, size: Self.pageSize)
        guard let pdf = CGContext(url as CFURL, mediaBox: &mediaBox, nil) else {
            throw XCTSkip("Unable to create a PDF context on this platform")
        }
        for page in pages {
            guard let image = Self.render(lines: page.lines, number: page.number) else {
                throw XCTSkip("Unable to create a bitmap context on this platform")
            }
            pdf.beginPDFPage(nil)
            pdf.draw(image, in: mediaBox)
            pdf.endPDFPage()
        }
        pdf.closePDF()
        return url
    }

    private static func render(lines: [String], number: String) -> CGImage? {
        let width = Int(pageSize.width * bitmapScale)
        let height = Int(pageSize.height * bitmapScale)
        guard let context = CGContext(data: nil,
                                      width: width,
                                      height: height,
                                      bitsPerComponent: 8,
                                      bytesPerRow: 0,
                                      space: CGColorSpaceCreateDeviceRGB(),
                                      bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) else {
            return nil
        }
        context.setFillColor(CGColor(red: 1, green: 1, blue: 1, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))

        let font = CTFontCreateWithName("Helvetica" as CFString, 48, nil)
        func draw(_ text: String, atY y: CGFloat) {
            let attributed = NSAttributedString(string: text, attributes: [
                .font: font as Any,
                .foregroundColor: CGColor(red: 0, green: 0, blue: 0, alpha: 1)
            ])
            let line = CTLineCreateWithAttributedString(attributed)
            context.textPosition = CGPoint(x: 120, y: y)
            CTLineDraw(line, context)
        }

        // Bitmap coordinates are bottom-left origin, so the body sits high and
        // the page number sits low, well clear of it.
        var y = CGFloat(height) - 180
        for text in lines {
            draw(text, atY: y)
            y -= 90
        }
        draw(number, atY: 120)

        return context.makeImage()
    }

    // MARK: - Pure helpers

    func testDetectionFiresOnlyWhenThereIsNoTextLayer() {
        let empty: [NSString] = ["", "", ""]
        XCTAssertTrue(OCRExtractor.needsOCR(rawPages: empty))

        let sparse: [NSString] = ["12", "  \n ", "iv"]
        XCTAssertTrue(OCRExtractor.needsOCR(rawPages: sparse),
                      "page numbers alone are still an image-only scan")

        let prose = String(repeating: "readable words here ", count: 20) as NSString
        XCTAssertFalse(OCRExtractor.needsOCR(rawPages: [prose, prose]))

        XCTAssertFalse(OCRExtractor.needsOCR(rawPages: []), "a zero-page document can't be OCR'd")
    }

    func testDetectionIsAShareOfPagesNotAnAverage() {
        let prose = String(repeating: "readable words here ", count: 20) as NSString
        let blank: NSString = "  \n "

        // A book that is nine parts scan and one part typeset front matter
        // clears an average of forty characters a page comfortably, and used to
        // lose every scanned page in silence.
        let mixed = [NSString](repeating: blank, count: 9) + [prose]
        XCTAssertTrue(OCRExtractor.needsOCR(rawPages: mixed))
        XCTAssertEqual(OCRExtractor.pagesNeedingOCR(rawPages: mixed).count { $0 }, 9)

        // …and a typeset book with a few plates in it is not a scan.
        let plated = [NSString](repeating: prose, count: 18) + [blank, blank]
        XCTAssertFalse(OCRExtractor.needsOCR(rawPages: plated))
        XCTAssertEqual(OCRExtractor.pagesNeedingOCR(rawPages: plated).count { $0 }, 2)
    }

    // MARK: - Reading order

    /// Vision returns its observations in no order worth relying on, and
    /// sorting them by `midY` cannot fix it: two `CGFloat` centres are never
    /// exactly equal, so the fragments of one line of type sort by a hundredth
    /// of a point of jitter.
    func testFragmentsOfOneLineAreReadLeftToRight() {
        // Three pieces of the same line, jittered by far less than their
        // height, handed over in the wrong order.
        let boxes = [CGRect(x: 0.60, y: 0.7003, width: 0.2, height: 0.02),
                     CGRect(x: 0.10, y: 0.7000, width: 0.2, height: 0.02),
                     CGRect(x: 0.35, y: 0.7008, width: 0.2, height: 0.02)]
        XCTAssertEqual(OCRExtractor.readingOrder(of: boxes), [1, 2, 0])
    }

    func testRowsAreReadDownThePage() {
        let boxes = [CGRect(x: 0.1, y: 0.30, width: 0.5, height: 0.02),
                     CGRect(x: 0.1, y: 0.70, width: 0.5, height: 0.02),
                     CGRect(x: 0.1, y: 0.50, width: 0.5, height: 0.02)]
        XCTAssertEqual(OCRExtractor.readingOrder(of: boxes), [1, 2, 0])
    }

    /// The two-column scan: read by rows it comes back as
    /// left 1, right 1, left 2, right 2 — gibberish read aloud.
    func testATwoColumnPageIsReadColumnByColumn() {
        var boxes: [CGRect] = []
        for row in 0..<6 {
            let y = 0.9 - Double(row) * 0.1
            boxes.append(CGRect(x: 0.08, y: y, width: 0.36, height: 0.02))   // left
            boxes.append(CGRect(x: 0.56, y: y, width: 0.36, height: 0.02))   // right
        }
        let order = OCRExtractor.readingOrder(of: boxes)
        XCTAssertEqual(order, [0, 2, 4, 6, 8, 10, 1, 3, 5, 7, 9, 11],
                       "the left column must be read out whole before the right one")
    }

    func testAPageWithNoGutterIsReadAsOneColumn() {
        var boxes: [CGRect] = []
        for row in 0..<8 {
            boxes.append(CGRect(x: 0.1, y: 0.9 - Double(row) * 0.1, width: 0.8, height: 0.02))
        }
        XCTAssertNil(OCRExtractor.columnBands(of: boxes))
        XCTAssertEqual(OCRExtractor.readingOrder(of: boxes), Array(0..<8))
    }

    /// A heading spanning the gutter bridges the bands into one, and the page
    /// falls back to rows — deliberately. Reading a *table* column by column
    /// would be exactly as wrong as reading a two-column page row by row, and
    /// only one of the two mistakes is recoverable by the listener.
    func testAFullWidthHeadingSuppressesColumnReading() {
        var boxes = [CGRect(x: 0.08, y: 0.95, width: 0.84, height: 0.03)]
        for row in 0..<6 {
            let y = 0.85 - Double(row) * 0.1
            boxes.append(CGRect(x: 0.08, y: y, width: 0.36, height: 0.02))
            boxes.append(CGRect(x: 0.56, y: y, width: 0.36, height: 0.02))
        }
        XCTAssertNil(OCRExtractor.columnBands(of: boxes))
    }

    func testAManyColumnTableIsNotReadAsColumns() {
        var boxes: [CGRect] = []
        for row in 0..<6 {
            for column in 0..<6 {
                boxes.append(CGRect(x: 0.02 + Double(column) * 0.16, y: 0.9 - Double(row) * 0.1,
                                    width: 0.12, height: 0.02))
            }
        }
        XCTAssertNil(OCRExtractor.columnBands(of: boxes), "six bands is a table, and a table reads across")
        // …and reading across is what it gets.
        XCTAssertEqual(OCRExtractor.readingOrder(of: boxes).prefix(6).sorted(), [0, 1, 2, 3, 4, 5])
    }

    func testReadingOrderIsAlwaysAPermutation() {
        var boxes: [CGRect] = []
        var seed = UInt64(20_260_805)
        func random() -> Double {
            seed = seed &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
            return Double(seed >> 11) / Double(UInt64(1) << 53)
        }
        for _ in 0..<200 {
            boxes.append(CGRect(x: random() * 0.9, y: random() * 0.95,
                                width: 0.01 + random() * 0.09, height: 0.01 + random() * 0.02))
        }
        XCTAssertEqual(OCRExtractor.readingOrder(of: boxes).sorted(), Array(boxes.indices))
        XCTAssertEqual(OCRExtractor.readingOrder(of: []), [])
        XCTAssertEqual(OCRExtractor.readingOrder(of: [CGRect(x: 0, y: 0, width: 1, height: 1)]), [0])
    }

    // MARK: - Whitespace-only candidates

    /// A recognised candidate that is all whitespace is not a line. Emitting it
    /// would advance the geometry's line index while contributing a blank raw
    /// line — and `PDFPageLayout.extract(ocr:…)` counts the two together, so
    /// every rect on the page after it would belong to the line before it.
    func testWhitespaceOnlyCandidatesAreNotLines() {
        XCTAssertTrue(OCRExtractor.isAllWhitespace(""))
        XCTAssertTrue(OCRExtractor.isAllWhitespace("   \t "))
        XCTAssertTrue(OCRExtractor.isAllWhitespace("\u{00A0}\u{2028}"))
        XCTAssertFalse(OCRExtractor.isAllWhitespace(" . "))
        XCTAssertFalse(OCRExtractor.isAllWhitespace("word"))
    }

    // MARK: - Languages

    func testRecognitionLanguagesKeepTheUsersOrderAndLeaveEnglishAsAFallback() {
        let supported = ["en-US", "fr-FR", "de-DE", "es-ES", "zh-Hans"]
        XCTAssertEqual(OCRExtractor.recognitionLanguages(preferred: ["de-DE", "en-GB"],
                                                         supported: supported),
                       ["de-DE", "en-US"])
        XCTAssertEqual(OCRExtractor.recognitionLanguages(preferred: ["de"], supported: supported),
                       ["de-DE", "en-US"], "a bare language code still matches its region")
        XCTAssertEqual(OCRExtractor.recognitionLanguages(preferred: ["ja-JP"], supported: supported),
                       ["en-US"], "an unsupported language falls back rather than emptying the list")
        XCTAssertEqual(OCRExtractor.recognitionLanguages(preferred: ["en-US", "fr-FR"],
                                                         supported: supported),
                       ["en-US", "fr-FR"], "English already asked for is not asked for twice")
        XCTAssertEqual(OCRExtractor.recognitionLanguages(preferred: ["de-DE"], supported: []), [],
                       "with nothing supported the request is left alone")
    }

    /// Whatever this machine reports, the list has to be usable: no duplicates,
    /// nothing the recogniser has never heard of.
    func testThisDeviceProducesAUsableLanguageList() throws {
        let languages = OCRExtractor.preferredRecognitionLanguages
        try XCTSkipIf(languages.isEmpty, "no text recognition languages in this environment")
        XCTAssertEqual(Set(languages).count, languages.count, "duplicated language: \(languages)")
    }

    func testTokenRangesSplitOnWhitespace() {
        let line = "  two   words "
        let tokens = OCRExtractor.tokenRanges(in: line).map { String(line[$0]) }
        XCTAssertEqual(tokens, ["two", "words"])
        XCTAssertEqual(OCRExtractor.tokenRanges(in: "   ").count, 0)
    }

    /// The unrotated case is what every real scan uses, so it gets pinned
    /// exactly; the rotated branches are checked for staying inside the page.
    func testNormalizedBoxesMapIntoPageSpace() {
        let crop = CGRect(x: 0, y: 0, width: 400, height: 800)
        let box = CGRect(x: 0.25, y: 0.5, width: 0.5, height: 0.1)

        let upright = OCRExtractor.pageRect(normalized: box, crop: crop, rotation: 0)
        XCTAssertEqual(upright, CGRect(x: 100, y: 400, width: 200, height: 80))

        for rotation in [90, 180, 270] {
            let rect = OCRExtractor.pageRect(normalized: box, crop: crop, rotation: rotation)
            XCTAssertTrue(crop.insetBy(dx: -0.5, dy: -0.5).contains(rect),
                          "rotation \(rotation) produced \(rect), which is off the page")
            XCTAssertGreaterThan(rect.width, 0, "rotation \(rotation)")
            XCTAssertGreaterThan(rect.height, 0, "rotation \(rotation)")
        }

        XCTAssertEqual(OCRExtractor.normalizedRotation(-90), 270)
        XCTAssertEqual(OCRExtractor.normalizedRotation(450), 90)
        XCTAssertEqual(OCRExtractor.normalizedRotation(37), 0, "a nonsense angle falls back to upright")
    }

    // MARK: - End to end

    func testImageOnlyPDFIsRecognisedAndMapped() throws {
        let url = try makeImageOnlyPDF(named: "scan.pdf", pages: [
            (Self.firstPageLines, Self.pageNumbers[0]),
            (Self.secondPageLines, Self.pageNumbers[1])
        ])

        // The fixture really has no text layer, or the rest proves nothing.
        let document = try XCTUnwrap(PDFDocument(url: url))
        XCTAssertEqual(document.pageCount, 2)
        for index in 0..<document.pageCount {
            XCTAssertTrue((document.page(at: index)?.string ?? "").isBlank,
                          "page \(index) must have no extractable text")
        }

        let parsed: ParsedBook
        do {
            parsed = try PDFParser().parse(url: url)
        } catch ParseError.noReadableText {
            throw XCTSkip("Vision recognised nothing here — no usable text recognition in this environment")
        }
        let content = parsed.content
        let text = content.fullText
        guard !text.isBlank else {
            throw XCTSkip("Vision returned empty text in this environment")
        }

        // 1. The words come back. Vision is allowed to misread a character, so
        // this asks for distinctive fragments rather than whole lines.
        for fragment in ["quick brown fox", "lazy dog", "Lullaby", "synthetic text"] {
            XCTAssertTrue(text.localizedCaseInsensitiveContains(fragment),
                          "recognised text is missing “\(fragment)”:\n\(text)")
        }

        // 2. The page numbers are furniture and never reach `fullText`, exactly
        // as they would on a PDF with a text layer.
        let ns = text as NSString
        let tokens = Tokenization.words(in: text).map { ns.substring(with: $0) }
        XCTAssertFalse(tokens.contains("7"), "the page number leaked into the text: \(tokens)")
        XCTAssertFalse(tokens.contains("8"), "the page number leaked into the text: \(tokens)")

        // 3. Both halves of the translation machinery exist.
        let map = try XCTUnwrap(content.pdfMap, "an OCR'd PDF still produces a position map")
        let geometry = try XCTUnwrap(content.ocrGeometry, "an OCR'd PDF must publish word geometry")
        XCTAssertEqual(map.pages.count, 2)
        XCTAssertEqual(geometry.pages.count, 2)
        for (slot, page) in geometry.pages.enumerated() {
            XCTAssertEqual(page.pageIndex, slot)
            XCTAssertFalse(page.isEmpty, "page \(slot) recognised no words")
            var previous = -1
            for word in page.words {
                XCTAssertGreaterThan(word.rawLength, 0)
                XCTAssertGreaterThanOrEqual(word.rawLocation, previous,
                                            "words must be in raw order on page \(slot)")
                XCTAssertLessThanOrEqual(word.rawEnd, page.rawLength,
                                         "word runs past the synthetic page text on page \(slot)")
                previous = word.rawLocation
            }
        }

        // 4. Geometry is plausible: on the page, and in the half of it the text
        // was actually drawn in. The body sits at the top, the page number at
        // the bottom (and only the body survived stripping).
        let pageBounds = try XCTUnwrap(document.page(at: 0)).bounds(for: .cropBox)
        let firstPage = try XCTUnwrap(geometry.page(at: 0))
        let firstWord = try XCTUnwrap(firstPage.words.first)
        XCTAssertTrue(pageBounds.insetBy(dx: -1, dy: -1).contains(firstWord.rect),
                      "\(firstWord.rect) is off a \(pageBounds) page")
        XCTAssertGreaterThan(firstWord.rect.midY, pageBounds.midY,
                             "the first line was drawn near the top of the page")
        let lastWord = try XCTUnwrap(firstPage.words.last)
        XCTAssertLessThan(lastWord.rect.midY, pageBounds.midY,
                          "the page number was drawn near the bottom of the page")

        // 5. Highlighting: the clean range of a known word maps forward to at
        // least one rect on the page it was drawn on.
        let foxRange = try XCTUnwrap(Self.range(of: "fox", in: text), "‘fox’ should be in \(text)")
        let mapped = try XCTUnwrap(map.rawRange(forCleanRange: foxRange),
                                   "the spoken word must map back to the page")
        XCTAssertEqual(mapped.pageIndex, 0)
        let rects = geometry.lineRects(onPage: mapped.pageIndex, intersecting: mapped.range)
        XCTAssertFalse(rects.isEmpty, "no highlight rect for ‘fox’")
        for rect in rects {
            XCTAssertTrue(pageBounds.insetBy(dx: -1, dy: -1).contains(rect))
        }

        // 6. Tap-to-jump: the centre of a word's own box reverse-maps to a
        // clean offset inside that same word.
        let target = try XCTUnwrap(firstPage.words.first { word in
            let raw = word.rawRange
            return map.cleanOffset(pageIndex: 0, rawOffset: raw.location) != nil
        })
        let hit = try XCTUnwrap(geometry.word(onPage: 0,
                                              nearest: CGPoint(x: target.rect.midX, y: target.rect.midY),
                                              tolerance: OCRExtractor.tapTolerance),
                                "a click in the middle of a word must hit it")
        XCTAssertEqual(hit.rawLocation, target.rawLocation)
        let clean = try XCTUnwrap(map.cleanOffset(pageIndex: 0, rawOffset: hit.rawLocation))
        XCTAssertGreaterThanOrEqual(clean, 0)
        XCTAssertLessThan(clean, content.utf16Length)

        // A click out in the margin, far from every word, must map nowhere
        // rather than snapping to some arbitrary corner of the page.
        XCTAssertNil(geometry.word(onPage: 0,
                                   nearest: CGPoint(x: pageBounds.maxX + 400, y: pageBounds.midY),
                                   tolerance: OCRExtractor.tapTolerance))
    }

    /// The page limit exists so tests (and, one day, a preview) can OCR a
    /// couple of pages instead of a whole book. Pages past it contribute
    /// nothing at all.
    func testPageLimitStopsRecognitionEarly() throws {
        let url = try makeImageOnlyPDF(named: "limited.pdf", pages: [
            (Self.firstPageLines, Self.pageNumbers[0]),
            (Self.secondPageLines, Self.pageNumbers[1])
        ])

        var parser = PDFParser()
        parser.ocrPageLimit = 1
        let parsed: ParsedBook
        do {
            parsed = try parser.parse(url: url)
        } catch ParseError.noReadableText {
            throw XCTSkip("Vision recognised nothing here — no usable text recognition in this environment")
        }
        let text = parsed.content.fullText
        guard text.localizedCaseInsensitiveContains("quick brown fox") else {
            throw XCTSkip("Vision returned unusable text in this environment")
        }
        XCTAssertFalse(text.localizedCaseInsensitiveContains("synthetic text"),
                       "page 2 was past the limit and must not have been recognised")

        let geometry = try XCTUnwrap(parsed.content.ocrGeometry)
        XCTAssertEqual(geometry.pages.count, 2, "every page keeps a slot, recognised or not")
        XCTAssertFalse(try XCTUnwrap(geometry.page(at: 0)).isEmpty)
        XCTAssertTrue(try XCTUnwrap(geometry.page(at: 1)).isEmpty)
    }

    // MARK: - Helpers

    /// UTF-16 range of the first occurrence of `needle`, case-insensitively.
    private static func range(of needle: String, in text: String) -> NSRange? {
        let found = (text as NSString).range(of: needle, options: [.caseInsensitive])
        return found.location == NSNotFound ? nil : found
    }
}
