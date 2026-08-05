import CoreGraphics
import Foundation

/// Where the recognised words of an OCR'd PDF sit **on the page**.
///
/// An image-only PDF has no text layer, so `PDFPage.string` is empty and
/// `PDFPage.selection(for:)` can never produce a highlight. `OCRExtractor`
/// invents a *synthetic* raw page text (the recognised lines joined with
/// newlines) which flows through the ordinary `PDFTextCleaner` pipeline and
/// produces an ordinary `PDFPositionMap`; this structure is the missing half —
/// it says where each word of that synthetic text is drawn.
///
/// Together they close the same two loops the text-layer path closes:
///
/// - highlight: clean range → (`PDFPositionMap`) → raw range → (here) → page
///   rects → `PDFHighlightLayer`.
/// - tap-to-jump: page point → (here) → nearest word's raw offset →
///   (`PDFPositionMap`) → clean offset.
///
/// Rects are in **PDF page space** (origin bottom-left, points, unrotated),
/// which is the coordinate system `PDFAnnotation` bounds and
/// `PDFView.convert(_:to:)` use.
struct PDFOCRGeometry: Codable, Hashable {

    /// One whitespace-delimited token of a recognised line.
    ///
    /// Stored as loose Doubles rather than an `NSRange`/`CGRect` pair because
    /// this ends up in the JSON content cache, where a scanned book can hold
    /// hundreds of thousands of words; the coding keys are short for the same
    /// reason.
    struct Word: Codable, Hashable {
        /// UTF-16 offset into the page's synthetic raw text.
        var rawLocation: Int
        var rawLength: Int
        /// Index of the recognised line this word came from. Words sharing a
        /// line are unioned into a single highlight rect, which is what makes
        /// a multi-word selection look like a highlighter stroke rather than a
        /// row of separate boxes.
        var line: Int
        var x: Double
        var y: Double
        var width: Double
        var height: Double

        enum CodingKeys: String, CodingKey {
            case rawLocation = "r"
            case rawLength = "n"
            case line = "l"
            case x
            case y
            case width = "w"
            case height = "h"
        }

        init(rawRange: NSRange, line: Int, rect: CGRect) {
            self.rawLocation = rawRange.location
            self.rawLength = rawRange.length
            self.line = line
            self.x = Double(rect.origin.x)
            self.y = Double(rect.origin.y)
            self.width = Double(rect.size.width)
            self.height = Double(rect.size.height)
        }

        var rawRange: NSRange { NSRange(location: rawLocation, length: rawLength) }
        var rawEnd: Int { rawLocation + rawLength }
        var rect: CGRect { CGRect(x: x, y: y, width: width, height: height) }
    }

    /// One entry per page of the document, in page order, including pages that
    /// recognised nothing (an empty plate, a page Vision failed on), so
    /// `pages[i].pageIndex == i`.
    struct Page: Codable, Hashable {
        var pageIndex: Int
        /// UTF-16 length of the synthetic raw text these words index into.
        /// Kept so the map can be validated without re-running OCR.
        var rawLength: Int
        /// Sorted by `rawLocation`.
        var words: [Word]

        enum CodingKeys: String, CodingKey {
            case pageIndex = "p"
            case rawLength = "n"
            case words = "w"
        }

        var isEmpty: Bool { words.isEmpty }
    }

    var pages: [Page]

    init(pages: [Page] = []) {
        self.pages = pages
    }

    var isEmpty: Bool { pages.allSatisfy(\.isEmpty) }

    func page(at index: Int) -> Page? {
        if pages.indices.contains(index), pages[index].pageIndex == index {
            return pages[index]
        }
        return pages.first { $0.pageIndex == index }
    }

    // MARK: - raw range -> rects

    /// Words on `pageIndex` whose raw range overlaps `range`. A zero-length
    /// range still matches the word it sits inside.
    func words(onPage pageIndex: Int, intersecting range: NSRange) -> [Word] {
        guard let page = page(at: pageIndex), !page.isEmpty else { return [] }
        let lower = range.location
        let upper = max(range.location + 1, range.upperBoundExclusive)
        return page.words.filter { $0.rawLocation < upper && $0.rawEnd > lower }
    }

    /// One rect per recognised line touched by `range`: the union of that
    /// line's matching word rects. A word broken across two lines therefore
    /// produces two rects, exactly as `PDFSelection.selectionsByLine()` does on
    /// the text-layer path.
    func lineRects(onPage pageIndex: Int, intersecting range: NSRange) -> [CGRect] {
        let matches = words(onPage: pageIndex, intersecting: range)
        guard !matches.isEmpty else { return [] }
        var order: [Int] = []
        var byLine: [Int: CGRect] = [:]
        for word in matches {
            let rect = word.rect
            guard rect.width > 0, rect.height > 0 else { continue }
            if let existing = byLine[word.line] {
                byLine[word.line] = existing.union(rect)
            } else {
                byLine[word.line] = rect
                order.append(word.line)
            }
        }
        return order.compactMap { byLine[$0] }
    }

    // MARK: - page point -> raw offset

    /// The word nearest `point` (PDF page space) on `pageIndex`, or nil when
    /// nothing is within `tolerance` points. Words the point falls inside win
    /// outright (distance zero).
    func word(onPage pageIndex: Int, nearest point: CGPoint, tolerance: CGFloat) -> Word? {
        guard let page = page(at: pageIndex), !page.isEmpty else { return nil }
        var best: Word?
        var bestDistance = CGFloat.greatestFiniteMagnitude
        for word in page.words {
            let distance = Self.distance(from: point, to: word.rect)
            if distance < bestDistance {
                bestDistance = distance
                best = word
                if distance == 0 { break }
            }
        }
        return bestDistance <= tolerance ? best : nil
    }

    /// Euclidean distance from a point to a rect; zero inside it.
    static func distance(from point: CGPoint, to rect: CGRect) -> CGFloat {
        let dx = max(rect.minX - point.x, 0, point.x - rect.maxX)
        let dy = max(rect.minY - point.y, 0, point.y - rect.maxY)
        return (dx * dx + dy * dy).squareRoot()
    }
}
