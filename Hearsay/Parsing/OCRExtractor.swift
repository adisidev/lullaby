import CoreGraphics
import Foundation
import os
import PDFKit
import Vision

/// One page's worth of recognition output.
///
/// `text` is the **synthetic raw page text**: the recognised lines, in reading
/// order, joined with newlines. It stands in for `PDFPage.string` for the rest
/// of the parsing pipeline, so header/footer stripping, de-hyphenation,
/// dot-leader collapsing, paragraph splitting and the `PDFPositionMap` all work
/// on an image-only PDF without knowing OCR happened at all.
struct OCRPage {
    var pageIndex: Int
    var text: String
    /// Word geometry, in PDF page space, indexed into `text`.
    var words: [PDFOCRGeometry.Word]

    var isEmpty: Bool { text.isEmpty }
}

/// Vision text recognition for PDFs with no text layer.
///
/// Everything here is `nonisolated` and synchronous: the parse it belongs to
/// already runs in a detached task, and `VNImageRequestHandler.perform` is
/// itself blocking. Callers must not run it on the main actor.
///
/// `recognize` is **cooperatively cancellable** and reads `Task.isCancelled`,
/// which is a property of the task the call is *made from*. It must therefore
/// be called from the task that owns the cancellation — the detached parse task
/// — and not handed off to a queue or a thread of its own, or cancelling the
/// parse will leave Vision grinding through a three-hundred-page scan that
/// nobody is waiting for.
enum OCRExtractor {
    private static let logger = Logger(subsystem: "zip.adi.hearsay", category: "OCR")

    enum Failure: LocalizedError {
        case couldNotRender(Int)

        var errorDescription: String? {
            switch self {
            case .couldNotRender(let page): return "Page \(page + 1) couldn't be rendered for recognition."
            }
        }
    }

    /// A page carrying fewer than this many non-whitespace characters has no
    /// text layer worth the name and is a candidate for recognition.
    static let minimumCharactersPerPage = 40

    /// What share of a document's pages must be text-poor before the whole
    /// document is treated as a scan.
    ///
    /// A share, not an average: an average is dominated by whichever pages have
    /// text, so a book that is nine-tenths scanned photographs and one-tenth
    /// typeset front matter comfortably clears an average of forty characters a
    /// page and loses every scanned page in silence. The measured separation in
    /// the corpus is total — the two image-only files are at 100%, and the next
    /// highest file in the corpus is a 1761 scan at 12% — so a half is a
    /// threshold with a canyon on either side of it.
    static let minimumOCRPageShare = 0.5

    /// Rendering resolution. 300 DPI is the sweet spot for Vision on scanned
    /// book pages; the cap keeps a poster-sized page from allocating a
    /// gigapixel bitmap.
    static let renderDPI: CGFloat = 300
    static let maximumPixelEdge: CGFloat = 4000

    /// How far from a word a tap may land and still count as hitting it.
    static let tapTolerance: CGFloat = 24

    static func progressMessage(page: Int, of total: Int) -> String {
        "Recognizing page \(page) of \(total)…"
    }

    // MARK: - Detection

    /// True when a page's own text layer is too thin to be one.
    static func isTextPoor(_ page: NSString) -> Bool {
        var found = 0
        var index = 0
        while index < page.length {
            if !PDFTextCleaner.isWhitespace(page.character(at: index)) {
                found += 1
                if found >= minimumCharactersPerPage { return false }
            }
            index += 1
        }
        return true
    }

    /// Which pages have no text layer of their own, one flag per page.
    ///
    /// The decision is per page because a document is allowed to be mixed. Once
    /// a document is on the OCR path, a page that *does* carry text keeps it
    /// verbatim: Vision's reading of the same pixels is a strictly worse copy
    /// of a text layer that is already there.
    static func pagesNeedingOCR(rawPages: [NSString]) -> [Bool] {
        rawPages.map(isTextPoor)
    }

    /// True when `rawPages` (one `PDFPage.string` per page) carries so little
    /// text that the document must be a scan.
    static func needsOCR(rawPages: [NSString]) -> Bool {
        guard !rawPages.isEmpty else { return false }
        let poor = pagesNeedingOCR(rawPages: rawPages).count { $0 }
        return Double(poor) >= Double(rawPages.count) * minimumOCRPageShare
    }

    // MARK: - Recognition

    /// Recognises every page of `document`, reporting `(page, pageCount)` as it
    /// goes. Always returns one entry per page of the document — a page that
    /// fails or recognises nothing contributes an empty one — so the result
    /// stays index-aligned with `document.pageCount`.
    ///
    /// - Parameter pages: one flag per page, from `pagesNeedingOCR`; a page
    ///   flagged false is skipped and comes back empty, for the caller to fill
    ///   from its own text layer. Nil recognises everything.
    /// - Parameter pageLimit: recognise only the first N pages. Exists for the
    ///   tests, which have no reason to OCR a whole book.
    /// - Throws: `CancellationError` when the calling task is cancelled, which
    ///   is checked before each page.
    static func recognize(document: PDFDocument,
                          pages needed: [Bool]? = nil,
                          pageLimit: Int? = nil,
                          progress: (@Sendable (Int, Int) -> Void)? = nil) throws -> [OCRPage] {
        let pageCount = document.pageCount
        guard pageCount > 0 else { return [] }
        let limit = pageLimit.map { max(0, min($0, pageCount)) } ?? pageCount

        var pages: [OCRPage] = []
        pages.reserveCapacity(pageCount)
        for index in 0..<pageCount {
            // Closing the reader must stop the work, not merely stop waiting
            // for it: a 300-page scan reopened twice is otherwise two Vision
            // passes running against each other.
            try Task.checkCancellation()
            let wanted = needed.map { index < $0.count && $0[index] } ?? true
            guard wanted, index < limit, let page = document.page(at: index) else {
                pages.append(OCRPage(pageIndex: index, text: "", words: []))
                continue
            }
            progress?(index + 1, limit)
            // Each pass renders a 300-DPI bitmap and hands it to Vision, which
            // leaves a good deal behind it. Without a pool of its own, peak
            // memory grows with the page count instead of staying at one page's
            // worth.
            pages.append(autoreleasepool { () -> OCRPage in
                do {
                    return try recognize(page: page, index: index)
                } catch {
                    // One bad page must never cost the reader the other 339.
                    logger.error("""
                        Recognition failed on page \(index + 1, privacy: .public): \
                        \(error.localizedDescription, privacy: .public)
                        """)
                    return OCRPage(pageIndex: index, text: "", words: [])
                }
            })
        }
        return pages
    }

    static func recognize(page: PDFPage, index: Int) throws -> OCRPage {
        let crop = page.bounds(for: .cropBox)
        guard crop.width > 1, crop.height > 1 else {
            return OCRPage(pageIndex: index, text: "", words: [])
        }
        let rotation = normalizedRotation(page.rotation)

        guard let cgImage = render(page: page, crop: crop, rotation: rotation) else {
            throw Failure.couldNotRender(index)
        }

        let request = VNRecognizeTextRequest()
        request.recognitionLevel = .accurate
        request.usesLanguageCorrection = true
        // The newest revision this OS actually ships, rather than a hard-coded
        // `VNRecognizeTextRequestRevision3` that would pin the app to an old
        // model on a newer system.
        if let latest = VNRecognizeTextRequest.supportedRevisions.max() {
            request.revision = latest
        }
        // Left to itself the request recognises English, so a German or Greek
        // scan comes back as English's best guess at German or Greek words.
        if !preferredRecognitionLanguages.isEmpty {
            request.recognitionLanguages = preferredRecognitionLanguages
        }
        request.automaticallyDetectsLanguage = true
        try VNImageRequestHandler(cgImage: cgImage, options: [:]).perform([request])

        let results = request.results ?? []
        let observations = readingOrder(of: results.map(\.boundingBox)).map { results[$0] }

        let text = NSMutableString()
        var words: [PDFOCRGeometry.Word] = []
        var lineIndex = 0
        for observation in observations {
            guard let candidate = observation.topCandidates(1).first else { continue }
            let line = candidate.string
            // Whitespace only is *not* a line: emitting it would advance
            // `lineIndex` while contributing a blank raw line, and
            // `PDFPageLayout.extract(ocr:…)` counts the two together. Every
            // rect on the page after it would then belong to the line before.
            guard !isAllWhitespace(line) else { continue }
            if text.length > 0 { text.append("\n") }
            let lineOffset = text.length
            text.append(line)

            for token in tokenRanges(in: line) {
                guard let box = try? candidate.boundingBox(for: token) else { continue }
                let tokenRange = NSRange(token, in: line)
                let rect = pageRect(normalized: box.boundingBox, crop: crop, rotation: rotation)
                guard rect.width > 0, rect.height > 0 else { continue }
                words.append(PDFOCRGeometry.Word(
                    rawRange: NSRange(location: lineOffset + tokenRange.location, length: tokenRange.length),
                    line: lineIndex,
                    rect: rect))
            }
            lineIndex += 1
        }

        return OCRPage(pageIndex: index, text: text as String, words: words)
    }

    // MARK: - Reading order

    /// Two boxes are on the same line of type when their centres are closer
    /// together than this much of the shorter one's height.
    static let rowOverlapFraction: CGFloat = 0.5
    /// More vertical bands than this is a table, not a set of columns, and a
    /// table is read across rather than down.
    static let maximumColumnBands = 4
    /// A band holding less than this share of the page's boxes is a stray, not
    /// a column, and its presence means the page has not been read as columns.
    static let minimumColumnShare = 0.15

    /// The order the recognised boxes should be read in, as a permutation of
    /// their indices. Vision's own order is not it.
    ///
    /// Sorting on `midY` alone cannot work, and the equality tiebreak that was
    /// meant to rescue it is dead code: two `CGFloat` centres are never exactly
    /// equal, so the fragments of a single line of type sort by a hundredth of
    /// a point of jitter and a two-column page comes back interleaved —
    /// left 1, right 1, left 2, right 2 — which is gibberish read aloud.
    ///
    /// So: find the columns first (a page read down its columns must not have
    /// its rows woven together), then group each column's boxes into rows by
    /// how much they overlap vertically, rows down the page and boxes left to
    /// right within one.
    static func readingOrder(of boxes: [CGRect]) -> [Int] {
        let indices = Array(boxes.indices)
        guard indices.count > 1 else { return indices }
        guard let bands = columnBands(of: boxes) else { return rowOrder(of: indices, in: boxes) }

        var order: [Int] = []
        order.reserveCapacity(indices.count)
        for band in bands {
            let members = indices.filter { band.contains(boxes[$0].midX) }
            order.append(contentsOf: rowOrder(of: members, in: boxes))
        }
        // Anything the bands somehow missed still has to be read.
        let placed = Set(order)
        order.append(contentsOf: indices.filter { !placed.contains($0) })
        return order
    }

    /// `indices` grouped into rows, rows top to bottom, members left to right.
    static func rowOrder(of indices: [Int], in boxes: [CGRect]) -> [Int] {
        let sorted = indices.sorted { boxes[$0].midY > boxes[$1].midY }
        var order: [Int] = []
        order.reserveCapacity(sorted.count)
        var row: [Int] = []

        func flush() {
            order.append(contentsOf: row.sorted { boxes[$0].minX < boxes[$1].minX })
            row.removeAll(keepingCapacity: true)
        }

        for index in sorted {
            if let previous = row.last {
                let gap = abs(boxes[previous].midY - boxes[index].midY)
                let reach = min(boxes[previous].height, boxes[index].height) * rowOverlapFraction
                if gap >= reach { flush() }
            }
            row.append(index)
        }
        flush()
        return order
    }

    /// The page's vertical text bands, left to right, or nil when it does not
    /// clearly have several — which is the common case and the safe one, since
    /// reading a *table* column by column would be as wrong as reading a
    /// two-column page row by row. A heading spanning the gutter bridges the
    /// bands into one and the page falls back, deliberately.
    static func columnBands(of boxes: [CGRect]) -> [ClosedRange<CGFloat>]? {
        let spans = boxes.filter { $0.width > 0 }.map { $0.minX...$0.maxX }.sorted { $0.lowerBound < $1.lowerBound }
        guard spans.count > 1 else { return nil }

        var bands: [ClosedRange<CGFloat>] = []
        for span in spans {
            if let last = bands.last, span.lowerBound <= last.upperBound {
                bands[bands.count - 1] = last.lowerBound...max(last.upperBound, span.upperBound)
            } else {
                bands.append(span)
            }
        }
        guard bands.count >= 2, bands.count <= maximumColumnBands else { return nil }

        let floor = Double(boxes.count) * minimumColumnShare
        for band in bands {
            let members = boxes.count { band.contains($0.midX) }
            guard Double(members) >= floor else { return nil }
        }
        return bands
    }

    // MARK: - Languages

    /// The recognition languages this device should use, computed once.
    static let preferredRecognitionLanguages: [String] = {
        let request = VNRecognizeTextRequest()
        if let latest = VNRecognizeTextRequest.supportedRevisions.max() {
            request.revision = latest
        }
        let supported = (try? request.supportedRecognitionLanguages()) ?? []
        return recognitionLanguages(preferred: Locale.preferredLanguages, supported: supported)
    }()

    /// The user's languages, kept to those the recogniser actually has a model
    /// for, in the user's own order, with English left at the end as a fallback
    /// — a scanned book is very often not in the reader's first language, and
    /// dropping English entirely would make an English book worse to serve a
    /// preference that was only ever about the interface.
    static func recognitionLanguages(preferred: [String], supported: [String]) -> [String] {
        guard !supported.isEmpty else { return [] }

        func code(_ identifier: String) -> String {
            identifier.split(separator: "-").first.map(String.init)?.lowercased() ?? identifier.lowercased()
        }

        var result: [String] = []
        for wanted in preferred {
            for candidate in supported where !result.contains(candidate) {
                if candidate.caseInsensitiveCompare(wanted) == .orderedSame || code(candidate) == code(wanted) {
                    result.append(candidate)
                }
            }
        }
        if let english = supported.first(where: { code($0) == "en" }), !result.contains(english) {
            result.append(english)
        }
        return result
    }

    // MARK: - Rendering

    static func normalizedRotation(_ rotation: Int) -> Int {
        let wrapped = ((rotation % 360) + 360) % 360
        switch wrapped {
        case 90, 180, 270: return wrapped
        default: return 0
        }
    }

    /// Pixel size to render `crop` at, honouring the DPI target and the cap.
    /// A 90°/270° page displays with its axes swapped, so the *displayed* size
    /// is what gets scaled.
    static func pixelSize(crop: CGRect, rotation: Int) -> CGSize {
        let display = (rotation == 90 || rotation == 270)
            ? CGSize(width: crop.height, height: crop.width)
            : crop.size
        let longest = max(display.width, display.height)
        guard longest > 0 else { return CGSize(width: 1, height: 1) }
        let scale = min(renderDPI / 72.0, maximumPixelEdge / longest)
        return CGSize(width: max(1, (display.width * scale).rounded()),
                      height: max(1, (display.height * scale).rounded()))
    }

    private static func render(page: PDFPage, crop: CGRect, rotation: Int) -> CGImage? {
        let size = pixelSize(crop: crop, rotation: rotation)
        return page.thumbnail(of: size, for: .cropBox).cgImageForRecognition
    }

    // MARK: - Coordinates

    /// Vision's normalised box (origin bottom-left of the *rendered* image) →
    /// a rect in PDF page space (origin bottom-left of the crop box, points).
    ///
    /// `thumbnail(of:for:)` draws the page as displayed, i.e. with `/Rotate`
    /// already applied, so a rotated page needs the rotation undone before the
    /// rect means anything to `PDFAnnotation`. The 90/180/270 branches are
    /// derived rather than measured — no rotated scan exists in the corpus —
    /// but they are exact inverses of a clockwise display rotation, and the
    /// unrotated case (every real-world scan seen so far) is the plain one.
    static func pageRect(normalized box: CGRect, crop: CGRect, rotation: Int) -> CGRect {
        let width = crop.width
        let height = crop.height
        switch rotation {
        case 90:
            // Displayed size is (height × width); page x comes from display y.
            let dx = box.minX * height, dy = box.minY * width
            let dw = box.width * height, dh = box.height * width
            return CGRect(x: crop.minX + (width - dy - dh), y: crop.minY + dx,
                          width: dh, height: dw)
        case 180:
            let dx = box.minX * width, dy = box.minY * height
            let dw = box.width * width, dh = box.height * height
            return CGRect(x: crop.minX + (width - dx - dw), y: crop.minY + (height - dy - dh),
                          width: dw, height: dh)
        case 270:
            let dx = box.minX * height, dy = box.minY * width
            let dw = box.width * height, dh = box.height * width
            return CGRect(x: crop.minX + dy, y: crop.minY + (height - dx - dw),
                          width: dh, height: dw)
        default:
            return CGRect(x: crop.minX + box.minX * width, y: crop.minY + box.minY * height,
                          width: box.width * width, height: box.height * height)
        }
    }

    // MARK: - Tokens

    /// True for a recognised line that is nothing but whitespace, by exactly
    /// the definition the cleaner uses when it decides a raw line is blank.
    static func isAllWhitespace(_ line: String) -> Bool {
        let ns = line as NSString
        for index in 0..<ns.length where !PDFTextCleaner.isWhitespace(ns.character(at: index)) {
            return false
        }
        return true
    }

    /// Whitespace-delimited tokens of a recognised line.
    /// `VNRecognizedText.boundingBox(for:)` wants `Range<String.Index>`, so the
    /// split has to happen in `String` space; the caller converts to UTF-16 via
    /// `NSRange(_:in:)`.
    static func tokenRanges(in line: String) -> [Range<String.Index>] {
        var result: [Range<String.Index>] = []
        var start: String.Index?
        var index = line.startIndex
        while index < line.endIndex {
            if line[index].isWhitespace {
                if let open = start { result.append(open..<index) }
                start = nil
            } else if start == nil {
                start = index
            }
            index = line.index(after: index)
        }
        if let open = start { result.append(open..<line.endIndex) }
        return result
    }
}
