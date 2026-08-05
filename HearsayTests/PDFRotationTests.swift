import CoreGraphics
import XCTest
@testable import Hearsay

/// Rotated pages (v1.4).
///
/// `PDFSelection.bounds(for:)` and `PDFPage.bounds(for: .cropBox)` both answer
/// in *unrotated* page space, which is not the space anybody reads a page in.
/// Every geometric rule in the classifier — "above the body", "outside the
/// body's horizontal span", "the foot of the page" — is about reading
/// orientation, so the rects are turned once, on the way in.
///
/// The mapping is hand-derived rather than borrowed from `PDFPage.transform`,
/// precisely so it can be checked here without a `PDFPage`: against the
/// arithmetic, and against `OCRExtractor.pageRect`, which travels the same road
/// in the opposite direction and must therefore be its exact inverse.
final class PDFRotationTests: XCTestCase {

    private let crop = CGRect(x: 0, y: 0, width: 400, height: 800)

    // MARK: - The box

    func testDisplayBoxTurnsAQuarterTurnedPageAndLeavesTheOthers() {
        XCTAssertEqual(PDFPageLayout.displayBox(crop, rotation: 0), crop)
        XCTAssertEqual(PDFPageLayout.displayBox(crop, rotation: 90),
                       CGRect(x: 0, y: 0, width: 800, height: 400))
        XCTAssertEqual(PDFPageLayout.displayBox(crop, rotation: 180),
                       CGRect(x: 0, y: 0, width: 400, height: 800))
        XCTAssertEqual(PDFPageLayout.displayBox(crop, rotation: 270),
                       CGRect(x: 0, y: 0, width: 800, height: 400))
    }

    /// The real shape of the USGS file: a landscape crop box carrying
    /// `/Rotate 270`, which the reader sees as a portrait page — and which the
    /// portrait pages' body span can therefore be compared with.
    func testALandscapeBoxTurnedThreeQuartersReadsAsPortrait() {
        let landscape = CGRect(x: 0, y: 0, width: 639, height: 391.68)
        let display = PDFPageLayout.displayBox(landscape, rotation: 270)
        XCTAssertEqual(display, CGRect(x: 0, y: 0, width: 391.68, height: 639))
        XCTAssertFalse(PDFPageLayout(cropBox: display, lineRects: []).isLandscape)
        XCTAssertTrue(PDFPageLayout(cropBox: landscape, lineRects: []).isLandscape)
    }

    // MARK: - The rects

    func testRotationZeroIsTheIdentity() {
        let rect = CGRect(x: 100, y: 700, width: 50, height: 20)
        XCTAssertEqual(PDFPageLayout.displayRect(rect, cropBox: crop, rotation: 0), rect)
        XCTAssertEqual(PDFPageLayout.displayRect(rect, cropBox: crop, rotation: 37), rect,
                       "a rotation PDF does not define falls back to upright")
    }

    func testDisplayRectMatchesTheArithmeticByHand() {
        let rect = CGRect(x: 100, y: 700, width: 50, height: 20)
        // 90° clockwise: the top-left of the page becomes the top-right, so a
        // rect near the top-left lands near the right edge of a wider display.
        XCTAssertEqual(PDFPageLayout.displayRect(rect, cropBox: crop, rotation: 90),
                       CGRect(x: 700, y: 250, width: 20, height: 50))
        XCTAssertEqual(PDFPageLayout.displayRect(rect, cropBox: crop, rotation: 180),
                       CGRect(x: 250, y: 80, width: 50, height: 20))
        XCTAssertEqual(PDFPageLayout.displayRect(rect, cropBox: crop, rotation: 270),
                       CGRect(x: 80, y: 100, width: 20, height: 50))
    }

    /// Whatever the turn, a rect on the page stays on the page — and the whole
    /// crop box maps onto the whole display box, which is the only way the two
    /// halves of the mapping can agree about scale.
    func testEveryRotationKeepsRectsInsideTheDisplayBox() {
        let rects = [CGRect(x: 0, y: 0, width: 400, height: 800),
                     CGRect(x: 12, y: 780, width: 8, height: 9),
                     CGRect(x: 380, y: 4, width: 18, height: 12),
                     CGRect(x: 180, y: 400, width: 40, height: 10)]
        for rotation in [0, 90, 180, 270] {
            let box = PDFPageLayout.displayBox(crop, rotation: rotation)
            for rect in rects {
                let mapped = PDFPageLayout.displayRect(rect, cropBox: crop, rotation: rotation)
                XCTAssertTrue(box.insetBy(dx: -0.001, dy: -0.001).contains(mapped),
                              "rotation \(rotation): \(rect) → \(mapped), off a \(box) page")
                XCTAssertEqual(mapped.width * mapped.height, rect.width * rect.height, accuracy: 0.001,
                               "rotation \(rotation) changed the area of \(rect)")
            }
            XCTAssertEqual(PDFPageLayout.displayRect(crop, cropBox: crop, rotation: rotation), box,
                           "rotation \(rotation): the crop box must map onto the display box")
        }
    }

    /// A crop box that does not start at the origin: only the offset from its
    /// own corner can matter, or a page with a shifted crop box would map its
    /// text off the sheet.
    func testAnOffsetCropBoxIsRebasedNotIgnored() {
        let offset = CGRect(x: 36, y: 54, width: 400, height: 800)
        let rect = CGRect(x: 136, y: 754, width: 50, height: 20)   // (100, 700) inside the box
        XCTAssertEqual(PDFPageLayout.displayRect(rect, cropBox: offset, rotation: 90),
                       CGRect(x: 700, y: 250, width: 20, height: 50))
        XCTAssertEqual(PDFPageLayout.displayRect(rect, cropBox: offset, rotation: 270),
                       CGRect(x: 80, y: 100, width: 20, height: 50))
    }

    /// The two halves of the app's rotation handling meet here.
    /// `OCRExtractor.pageRect` takes Vision's normalised box on the *displayed*
    /// image back to unrotated page space; `displayRect` takes it forward
    /// again. Composing them has to be the identity, up to the display box's
    /// scale — if it ever is not, the OCR highlight and the OCR classifier are
    /// disagreeing about where a word is.
    func testDisplayRectIsTheExactInverseOfTheOCRMapping() {
        let boxes = [CGRect(x: 0.25, y: 0.5, width: 0.5, height: 0.1),
                     CGRect(x: 0, y: 0, width: 1, height: 1),
                     CGRect(x: 0.8, y: 0.05, width: 0.15, height: 0.04)]
        for rotation in [0, 90, 180, 270] {
            let display = PDFPageLayout.displayBox(crop, rotation: rotation)
            for box in boxes {
                let inPageSpace = OCRExtractor.pageRect(normalized: box, crop: crop, rotation: rotation)
                let back = PDFPageLayout.displayRect(inPageSpace, cropBox: crop, rotation: rotation)
                let expected = CGRect(x: box.minX * display.width,
                                      y: box.minY * display.height,
                                      width: box.width * display.width,
                                      height: box.height * display.height)
                XCTAssertEqual(back.minX, expected.minX, accuracy: 0.001, "rotation \(rotation)")
                XCTAssertEqual(back.minY, expected.minY, accuracy: 0.001, "rotation \(rotation)")
                XCTAssertEqual(back.width, expected.width, accuracy: 0.001, "rotation \(rotation)")
                XCTAssertEqual(back.height, expected.height, accuracy: 0.001, "rotation \(rotation)")
            }
        }
    }

    // MARK: - One span per orientation

    /// Lines on a page of the majority orientation, as `(lines, layout)`.
    private func page(width: CGFloat, height: CGFloat, left: CGFloat, right: CGFloat)
        -> (lines: [PDFRawLine], layout: PDFPageLayout) {
        var lines: [PDFRawLine] = []
        var rects: [CGRect?] = []
        var location = 0
        for row in 0..<24 {
            let text = "Row \(row) of a page that is \(Int(width)) points across."
            let length = (text as NSString).length
            lines.append(PDFRawLine(range: NSRange(location: location, length: length), text: text))
            rects.append(CGRect(x: left, y: height - 40 - CGFloat(row) * 14, width: right - left, height: 10))
            location += length + 1
        }
        return (lines, PDFPageLayout(cropBox: CGRect(x: 0, y: 0, width: width, height: height),
                                     lineRects: rects))
    }

    func testTheSpanIsFittedToTheMajorityOrientationOnly() {
        var pages: [[PDFRawLine]] = []
        var layouts: [PDFPageLayout?] = []
        // Sixteen portrait pages whose body sits between 60 and 340…
        for _ in 0..<16 {
            let built = page(width: 400, height: 800, left: 60, right: 340)
            pages.append(built.lines)
            layouts.append(built.layout)
        }
        // …and four landscape ones whose body runs the whole 700 points across.
        for _ in 0..<4 {
            let built = page(width: 800, height: 400, left: 50, right: 750)
            pages.append(built.lines)
            layouts.append(built.layout)
        }
        let usable = pages.indices.map { layouts[$0]!.isUsable(for: pages[$0]) }
        let model = try? XCTUnwrap(PDFLayoutModel.build(pages: pages, layouts: layouts, usable: usable))
        let built = try? XCTUnwrap(model)
        guard let built else { return XCTFail("no model") }

        XCTAssertFalse(built.majorityIsLandscape)
        // The fitted span must not have been stretched by the landscape pages.
        let span = try? XCTUnwrap(built.span(forPage: 0, layout: layouts[0]))
        guard let span else { return XCTFail("no span for a majority page") }
        XCTAssertLessThan(span.upperBound, 420, "the landscape pages widened the body span")

        // And a landscape page is not judged against it at all.
        XCTAssertNil(built.span(forPage: 16, layout: layouts[16]),
                     "a minority-orientation page must get no span")
        XCTAssertNil(built.span(forPage: 17, layout: nil))
    }

    /// The consequence that matters: without a span there is no marginalia
    /// rule, so a turned page's wide table is not deleted for lying outside a
    /// span fitted to somebody else's shape.
    func testAMinorityOrientationPageKeepsItsWideLines() {
        var pages: [[PDFRawLine]] = []
        var layouts: [PDFPageLayout?] = []
        for _ in 0..<16 {
            let built = page(width: 400, height: 800, left: 60, right: 340)
            pages.append(built.lines)
            layouts.append(built.layout)
        }
        // A landscape page of short, wide-spread table cells: exactly the shape
        // `isMarginalia` eats when it is handed a portrait span.
        var cells: [PDFRawLine] = []
        var rects: [CGRect?] = []
        var location = 0
        for row in 0..<24 {
            for column in 0..<5 {
                let text = "\(row * 5 + column)00"
                let length = (text as NSString).length
                cells.append(PDFRawLine(range: NSRange(location: location, length: length), text: text))
                rects.append(CGRect(x: 40 + CGFloat(column) * 150, y: 360 - CGFloat(row) * 14,
                                    width: 30, height: 10))
                location += length + 1
            }
        }
        pages.append(cells)
        layouts.append(PDFPageLayout(cropBox: CGRect(x: 0, y: 0, width: 800, height: 400),
                                     lineRects: rects))

        let dropped = PDFTextCleaner.droppedIndices(pages: pages, layouts: layouts)
        XCTAssertLessThanOrEqual(dropped[16].count, 4,
                                 "the turned page lost \(dropped[16].count) of its \(cells.count) cells")
    }
}
