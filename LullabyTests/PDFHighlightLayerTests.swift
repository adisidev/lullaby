import CoreGraphics
import CoreText
import PDFKit
import XCTest
@testable import Lullaby

/// The v1.2 §1 fix for the "dual cursor": at most one set of highlight
/// annotations exists, and each one is removed from the page it was added to.
final class PDFHighlightLayerTests: XCTestCase {

    private var workDirectory: URL!
    private var document: PDFDocument!

    override func setUpWithError() throws {
        workDirectory = FileManager.default.temporaryDirectory
            .appendingPathComponent("LullabyHighlightTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: workDirectory, withIntermediateDirectories: true)

        let url = workDirectory.appendingPathComponent("pages.pdf")
        var mediaBox = CGRect(x: 0, y: 0, width: 612, height: 792)
        guard let context = CGContext(url as CFURL, mediaBox: &mediaBox, nil) else {
            throw XCTSkip("Unable to create a PDF context on this platform")
        }
        let font = CTFontCreateWithName("Helvetica" as CFString, 16, nil)
        for page in ["Page one has some words on it.", "Page two has some other words."] {
            context.beginPDFPage(nil)
            let attributed = NSAttributedString(string: page, attributes: [.font: font as Any])
            let framesetter = CTFramesetterCreateWithAttributedString(attributed)
            let path = CGPath(rect: CGRect(x: 54, y: 54, width: 504, height: 684), transform: nil)
            CTFrameDraw(CTFramesetterCreateFrame(framesetter, CFRange(location: 0, length: 0), path, nil), context)
            context.endPDFPage()
        }
        context.closePDF()

        document = try XCTUnwrap(PDFDocument(url: url))
        XCTAssertEqual(document.pageCount, 2)
    }

    override func tearDownWithError() throws {
        document = nil
        if let workDirectory { try? FileManager.default.removeItem(at: workDirectory) }
    }

    private func annotationCounts() -> [Int] {
        (0..<document.pageCount).map { document.page(at: $0)?.annotations.count ?? 0 }
    }

    func testShowAddsOneAnnotationPerRect() throws {
        let page = try XCTUnwrap(document.page(at: 0))
        let layer = PDFHighlightLayer()
        XCTAssertTrue(layer.isEmpty)

        layer.show([(page, CGRect(x: 60, y: 700, width: 40, height: 18)),
                    (page, CGRect(x: 60, y: 680, width: 30, height: 18))])
        XCTAssertFalse(layer.isEmpty)
        XCTAssertEqual(annotationCounts(), [2, 0])
    }

    /// The bug: the previous highlight has to come off *its own* page, not
    /// whichever page happens to be current when the next word arrives.
    func testMovingToAnotherPageLeavesNothingBehind() throws {
        let first = try XCTUnwrap(document.page(at: 0))
        let second = try XCTUnwrap(document.page(at: 1))
        let layer = PDFHighlightLayer()

        layer.show([(first, CGRect(x: 60, y: 700, width: 40, height: 18))])
        XCTAssertEqual(annotationCounts(), [1, 0])

        layer.show([(second, CGRect(x: 60, y: 700, width: 40, height: 18))])
        XCTAssertEqual(annotationCounts(), [0, 1], "the old highlight must leave page 1")

        layer.removeAll()
        XCTAssertEqual(annotationCounts(), [0, 0])
        XCTAssertTrue(layer.isEmpty)
    }

    func testShowingNothingClearsEverything() throws {
        let page = try XCTUnwrap(document.page(at: 0))
        let layer = PDFHighlightLayer()
        layer.show([(page, CGRect(x: 60, y: 700, width: 40, height: 18))])
        layer.show([])
        XCTAssertEqual(annotationCounts(), [0, 0])
        XCTAssertTrue(layer.isEmpty)
    }

    func testDegenerateRectsAreIgnored() throws {
        let page = try XCTUnwrap(document.page(at: 0))
        let layer = PDFHighlightLayer()
        layer.show([(page, .zero),
                    (page, CGRect(x: 0, y: 0, width: CGFloat.nan, height: 10))])
        XCTAssertEqual(annotationCounts(), [0, 0])
    }

    /// A word split across a line-break hyphen occupies two line rects, which
    /// is the reason the layer takes a list rather than a single rect.
    func testSelectionRectsAreOnePerLine() throws {
        let page = try XCTUnwrap(document.page(at: 0))
        let selection = try XCTUnwrap(page.selection(for: NSRange(location: 0, length: 8)))
        let rects = PDFHighlightLayer.rects(for: selection, on: page)
        XCTAssertFalse(rects.isEmpty)
        for entry in rects {
            XCTAssertTrue(entry.page === page)
            XCTAssertGreaterThan(entry.rect.width, 0)
            XCTAssertGreaterThan(entry.rect.height, 0)
        }
    }

    /// Dropping the layer must not leave annotations on the document.
    func testDeinitRemovesAnnotations() throws {
        let page = try XCTUnwrap(document.page(at: 0))
        do {
            let layer = PDFHighlightLayer()
            layer.show([(page, CGRect(x: 60, y: 700, width: 40, height: 18))])
            XCTAssertEqual(annotationCounts(), [1, 0])
        }
        XCTAssertEqual(annotationCounts(), [0, 0])
    }
}
