import Foundation
import PDFKit

/// Extracts reflowed text from a PDF using PDFKit.
///
/// Since v1.1 the cleaning pipeline is a **segment-emitting char-run copier**
/// (`PDFTextCleaner`) rather than a set of regex rewrites, so every cleaned
/// character keeps a link back to the raw page character it came from. Those
/// links are published as a `PDFPositionMap` on the resulting `BookContent`
/// and are what lets the reader highlight the spoken word on the PDF page
/// itself.
///
/// - Recurring headers/footers and page numbers are stripped before assembly
///   and therefore never enter `fullText` (never spoken, never counted).
/// - Runs of whitespace are collapsed.
/// - Line-break hyphens (`exam-\nple`) are re-joined.
/// - Dot leaders in tables of contents (`Introduction ....... ix`) collapse to
///   a single space.
/// - Blank-line separated blocks become paragraphs; very long blocks are
///   split at sentence boundaries so the reader has usable scroll anchors.
/// - Chapters come from the PDF outline when one exists, mapped through the
///   position map so a stripped header can't shift a chapter start.
///
/// A PDF with (almost) no text layer at all is not rejected: `OCRExtractor`
/// recognises its pages with Vision and hands back a *synthetic* raw page text
/// which is fed into exactly the same pipeline. Everything below this line is
/// unaware of the difference; the only extra output is
/// `BookContent.ocrGeometry`, which tells the reader where the words are drawn.
struct PDFParser: BookParser {
    /// Blocks longer than this are sub-divided at sentence boundaries.
    static let maxBlockLength = 1200
    static let targetSplitLength = 700

    /// Reports `(page, pageCount)` while recognising an image-only PDF. Called
    /// from whatever queue the parse runs on — never the main actor — so it
    /// must hop itself if it touches UI.
    var onOCRProgress: (@Sendable (Int, Int) -> Void)?
    /// Recognise only the first N pages. A test hook; nil means the whole book.
    var ocrPageLimit: Int?

    func parse(url: URL) throws -> ParsedBook {
        guard let document = PDFDocument(url: url) else {
            throw ParseError.unreadableFile(url.lastPathComponent)
        }
        if document.isEncrypted && document.isLocked {
            throw ParseError.encryptedPDF
        }

        // Pass 1: raw lines per page, so recurring furniture can be spotted
        // across the whole document before any text is assembled.
        var rawPages: [NSString] = []
        for pageIndex in 0..<document.pageCount {
            rawPages.append((document.page(at: pageIndex)?.string ?? "") as NSString)
        }

        // Pass 1a: no usable text layer -> recognise the pages instead. The
        // synthetic text replaces `rawPages` wholesale, so "raw offset" keeps
        // meaning "offset into this page's raw text" throughout.
        var ocrGeometry: PDFOCRGeometry?
        var isOCR = false
        if OCRExtractor.needsOCR(rawPages: rawPages) {
            isOCR = true
            // Per page, not per document: a scan with a handful of typeset
            // pages bound into it keeps their text layer verbatim rather than
            // having Vision's guess at the same pixels put over the top.
            let recognizable = OCRExtractor.pagesNeedingOCR(rawPages: rawPages)
            let recognized = try OCRExtractor.recognize(document: document,
                                                        pages: recognizable,
                                                        pageLimit: ocrPageLimit,
                                                        progress: onOCRProgress)
            if recognized.contains(where: { !$0.isEmpty }) {
                ocrGeometry = PDFOCRGeometry(pages: recognized.enumerated().map { index, page in
                    // A page that kept its text layer keeps its own raw text,
                    // and contributes no word geometry: "raw offset" still
                    // means "offset into this page's raw text" either way.
                    let raw = page.isEmpty && !recognizable[index] ? rawPages[index] : (page.text as NSString)
                    return PDFOCRGeometry.Page(pageIndex: page.pageIndex,
                                               rawLength: raw.length,
                                               words: page.words)
                })
                rawPages = recognized.enumerated().map { index, page in
                    page.isEmpty && !recognizable[index] ? rawPages[index] : (page.text as NSString)
                }
            }
            // Recognising nothing leaves `rawPages` as it was, so the parse
            // still ends in `.noReadableText` — the honest answer for a book
            // of blank scans.
        }

        let linesPerPage = rawPages.map { PDFTextCleaner.lines(in: $0) }
        // Pass 1b: where every line sits on its page. Since v1.3 §1 that, not
        // its position in `page.string`, is what says whether a line is a
        // Stephanus letter, a running head, a footnote, or the book.
        let layouts = Self.layouts(document: document,
                                   lines: linesPerPage,
                                   ocrGeometry: isOCR ? ocrGeometry : nil)
        let dropped = PDFTextCleaner.droppedIndices(pages: linesPerPage, layouts: layouts)

        // Pass 2: clean, assemble, and record provenance.
        //
        // One page of lookahead, because whether a page's *last* paragraph is
        // finished is a question only the next page can answer: `exam-` at the
        // foot of page 40 is half a word, and a page ending mid-sentence is
        // half a sentence. Buffering one page's pieces is all it costs, and it
        // keeps the peak memory of a 2,900-page parse where it was.
        let builder = BookContentBuilder()
        let mapBuilder = PDFPositionMapBuilder()
        var previous: (pageIndex: Int, pieces: [CleanedRun])?

        func emit(_ page: (pageIndex: Int, pieces: [CleanedRun]),
                  joiningPrevious join: PageJoin?,
                  trimmingHyphen: Bool) {
            mapBuilder.beginPage(index: page.pageIndex, cleanStart: builder.currentLocation)
            let last = page.pieces.count - 1
            for (index, piece) in page.pieces.enumerated() {
                var piece = piece
                if index == last, trimmingHyphen {
                    piece = PDFTextCleaner.subrun(piece,
                                                  range: NSRange(location: 0,
                                                                 length: max(0, piece.utf16Length - 1)))
                    guard !piece.isEmpty else { continue }
                }
                var landed: Int?
                if index == 0, let join {
                    landed = builder.append(continuation: piece.text, joiner: join.joiner)
                }
                // No paragraph to continue: a plain append, never a lost block.
                if landed == nil { landed = builder.append(cleaned: piece.text) }
                guard let location = landed else { continue }
                mapBuilder.append(segments: piece.segments.map {
                    PDFPositionMap.Segment(cleanStart: location + $0.cleanStart,
                                           rawStart: $0.rawStart,
                                           length: $0.length)
                })
            }
        }

        var pendingJoin: PageJoin?
        for pageIndex in 0..<rawPages.count {
            let raw = rawPages[pageIndex]
            var pieces: [CleanedRun] = []
            for blockRange in PDFTextCleaner.blockRanges(lines: linesPerPage[pageIndex],
                                                         dropped: dropped[pageIndex]) {
                pieces.append(contentsOf: Self.split(run: PDFTextCleaner.clean(range: blockRange, in: raw)))
            }
            if let open = previous {
                let join = Self.pageJoin(tail: open.pieces.last?.text, head: pieces.first?.text)
                emit(open, joiningPrevious: pendingJoin, trimmingHyphen: join == .hyphen)
                // A sentence that keeps running over page after page must not
                // become one paragraph the length of a chapter — the reader
                // highlights a paragraph at a time. A broken word always wins;
                // there are at most as many of those as there are pages.
                pendingJoin = (join == .sentence && builder.openParagraphLength > Self.maxJoinedLength)
                    ? nil
                    : join
            }
            previous = (pageIndex, pieces)
        }
        if let open = previous {
            emit(open, joiningPrevious: pendingJoin, trimmingHyphen: false)
        }

        var content = builder.build()
        guard !content.isEmpty else { throw ParseError.noReadableText }

        let map = mapBuilder.build(cleanEnd: content.utf16Length)
        content.pdfMap = map
        content.ocrGeometry = ocrGeometry
        content.chapters = Self.chapters(from: document,
                                         map: map,
                                         totalLength: content.utf16Length)

        let attributes = document.documentAttributes ?? [:]
        let title = (attributes[PDFDocumentAttribute.titleAttribute] as? String)?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let author = (attributes[PDFDocumentAttribute.authorAttribute] as? String)?
            .trimmingCharacters(in: .whitespacesAndNewlines)

        return ParsedBook(content: content,
                          title: (title?.isEmpty == false) ? title : url.deletingPathExtension().lastPathComponent,
                          author: (author?.isEmpty == false) ? author : nil,
                          coverData: Self.cover(from: document))
    }

    // MARK: - Geometry

    /// Line geometry for every page, from the text layer or — for an OCR'd
    /// book — from Vision's word boxes. Shared with `CorpusTests`, which
    /// recounts the stripped lines it produces.
    static func layouts(document: PDFDocument,
                        lines: [[PDFRawLine]],
                        ocrGeometry: PDFOCRGeometry?) -> [PDFPageLayout?] {
        guard let ocrGeometry else {
            return PDFPageLayout.extract(document: document, lines: lines)
        }
        return lines.indices.map { pageIndex in
            guard let page = document.page(at: pageIndex) else { return nil }
            guard let recognized = ocrGeometry.page(at: pageIndex),
                  !recognized.words.isEmpty else {
                // A page of a mixed document that kept its text layer: its
                // geometry comes from PDFKit exactly as it would anywhere else.
                return PDFPageLayout.extract(page: page, lines: lines[pageIndex])
            }
            return PDFPageLayout.extract(ocr: recognized,
                                         cropBox: page.bounds(for: .cropBox),
                                         rotation: page.rotation,
                                         lines: lines[pageIndex])
        }
    }

    // MARK: - Page boundaries

    /// How the last paragraph of one page and the first of the next belong
    /// together, when they do.
    enum PageJoin {
        /// `exam-` / `ple`: the hyphen goes and the halves close up.
        case hyphen
        /// A sentence that simply ran off the bottom of the page.
        case sentence

        var joiner: String {
            switch self {
            case .hyphen: return ""
            case .sentence: return " "
            }
        }
    }

    /// A paragraph assembled across page breaks stops growing here.
    static let maxJoinedLength = 2 * maxBlockLength

    /// Characters that can end a sentence, and the closing marks that may sit
    /// after one.
    private static let sentenceEnders = CharacterSet(charactersIn: ".!?…:;")
    private static let closingMarks = CharacterSet(charactersIn: "\"'”’)]}»›")

    /// Whether page N's last paragraph and page N+1's first are really one
    /// paragraph.
    ///
    /// Pages are parsed independently — they have to be, since recurring
    /// furniture can only be found by looking at all of them — and the price is
    /// that every page break looks like a paragraph break. Two shapes say
    /// otherwise, and both need the next page to be visible before they can be
    /// recognised:
    ///
    /// - the page ends on a letter and a hyphen and the next starts lower-case:
    ///   one word, broken by the typesetter;
    /// - the page ends on no terminal punctuation at all and the next starts
    ///   lower-case: one sentence, broken by the page.
    ///
    /// A next page that starts with a capital is starting something, so neither
    /// applies; that is what keeps a chapter opening a chapter.
    static func pageJoin(tail: String?, head: String?) -> PageJoin? {
        guard let tail, let head,
              let opener = head.unicodeScalars.first,
              CharacterSet.lowercaseLetters.contains(opener) else { return nil }

        var characters = Substring(tail)
        guard let last = characters.last else { return nil }
        if last == "-" || last == "\u{2010}" || last == "\u{00AD}" {
            characters = characters.dropLast()
            guard let before = characters.last, before.isLetter else { return nil }
            return .hyphen
        }
        // A closing quote or bracket does not end a sentence by itself; what
        // sits under it does.
        while let scalar = characters.last?.unicodeScalars.first,
              characters.last?.unicodeScalars.count == 1,
              closingMarks.contains(scalar) {
            characters = characters.dropLast()
        }
        guard let terminal = characters.last?.unicodeScalars.first else { return nil }
        return sentenceEnders.contains(terminal) ? nil : .sentence
    }

    // MARK: - Text shaping

    /// PDFs frequently give a whole page as one block. This picks the cut
    /// points (at sentence boundaries) so the reader can scroll and highlight
    /// sensibly; the ranges are into `text`.
    static func splitRanges(in text: String) -> [NSRange] {
        let ns = text as NSString
        let whole = [NSRange(location: 0, length: ns.length)]
        guard ns.length > maxBlockLength else { return whole }
        let sentences = Tokenization.sentences(in: text)
        guard sentences.count > 1 else { return whole }

        var pieces: [NSRange] = []
        var start = sentences[0].location
        var end = start
        for sentence in sentences {
            end = sentence.upperBoundExclusive
            if end - start >= targetSplitLength {
                pieces.append(NSRange(location: start, length: end - start))
                start = end
            }
        }
        if end > start {
            pieces.append(NSRange(location: start, length: end - start))
        }
        return pieces.isEmpty ? whole : pieces
    }

    /// Splits a cleaned run, carrying its segments into every piece.
    static func split(run: CleanedRun) -> [CleanedRun] {
        let ranges = splitRanges(in: run.text)
        if ranges.count == 1 { return run.isEmpty ? [] : [run] }
        let pieces = ranges.map { PDFTextCleaner.subrun(run, range: $0) }.filter { !$0.isEmpty }
        return pieces.isEmpty ? (run.isEmpty ? [] : [run]) : pieces
    }

    /// String-level convenience over `splitRanges(in:)`.
    static func split(block: String) -> [String] {
        let ns = block as NSString
        let pieces = splitRanges(in: block)
            .map { ns.substring(with: $0).collapsingWhitespace }
            .filter { !$0.isEmpty }
        return pieces.isEmpty ? [block] : pieces
    }

    // MARK: - Outline

    /// Outline entries resolve to a page and a point on it; the chapter starts
    /// at the first clean offset at or after that point, falling back to the
    /// page's own start. Going through the map means stripped headers can't
    /// shift a chapter boundary.
    static func chapters(from document: PDFDocument,
                         map: PDFPositionMap,
                         totalLength: Int) -> [Chapter] {
        guard let root = document.outlineRoot, root.numberOfChildren > 0 else {
            return [Chapter(index: 0, title: "Full text", location: 0, length: totalLength)]
        }

        var marks: [(title: String, location: Int, order: Int, isDirect: Bool)] = []
        for i in 0..<root.numberOfChildren {
            guard let child = root.child(at: i) else { continue }
            let label = (child.label ?? "").collapsingWhitespace
            guard let destination = child.destination,
                  let page = destination.page,
                  let resolved = location(of: destination, page: page, in: document, map: map) else { continue }
            marks.append((label.isEmpty ? "Chapter \(marks.count + 1)" : label,
                          resolved.location, i, resolved.isDirect))
        }

        // Several entries can land on the same offset — a part title and its
        // first chapter, or a run of entries pointing at plates with no text of
        // their own, every one of which falls through to the same later page.
        // Sorting on the offset alone leaves which of them survives to
        // `sort`'s discretion, so the order is spelled out: the entry that
        // actually resolved on its own page beats one that fell through, and
        // the outline's own order breaks the remaining ties.
        marks.sort { left, right in
            if left.location != right.location { return left.location < right.location }
            if left.isDirect != right.isDirect { return left.isDirect }
            return left.order < right.order
        }
        var deduped: [(title: String, location: Int)] = []
        for mark in marks where deduped.last?.location != mark.location {
            deduped.append((mark.title, mark.location))
        }
        guard !deduped.isEmpty else {
            return [Chapter(index: 0, title: "Full text", location: 0, length: totalLength)]
        }
        if deduped[0].location > 0 {
            deduped.insert(("Beginning", 0), at: 0)
        }

        return deduped.enumerated().map { offsetPair in
            let (i, mark) = offsetPair
            let end = i + 1 < deduped.count ? deduped[i + 1].location : totalLength
            return Chapter(index: i, title: mark.title, location: mark.location, length: max(0, end - mark.location))
        }
    }

    /// `isDirect` says the entry resolved on the page it names, rather than
    /// falling through to a later one; the dedupe above prefers it.
    private static func location(of destination: PDFDestination,
                                 page: PDFPage,
                                 in document: PDFDocument,
                                 map: PDFPositionMap) -> (location: Int, isDirect: Bool)? {
        let pageIndex = document.index(for: page)
        guard pageIndex >= 0 else { return nil }

        let point = destination.point
        if point.x.isFinite, point.y.isFinite, page.bounds(for: .mediaBox).contains(point) {
            let rawIndex = page.characterIndex(at: point)
            if rawIndex >= 0,
               let location = map.cleanOffset(onPage: pageIndex, atOrAfterRawOffset: rawIndex) {
                return (location, true)
            }
        }
        if let start = map.cleanStart(ofPage: pageIndex) { return (start, true) }
        // The destination page has no text of its own (a plate, a divider):
        // fall back to the next page that does.
        for next in (pageIndex + 1)..<max(pageIndex + 1, map.pages.count) {
            if let start = map.cleanStart(ofPage: next) { return (start, false) }
        }
        return nil
    }

    // MARK: - Cover

    static func cover(from document: PDFDocument) -> Data? {
        guard let page = document.page(at: 0) else { return nil }
        let bounds = page.bounds(for: .mediaBox)
        guard bounds.width > 0, bounds.height > 0 else { return nil }
        let scale = CoverImage.maxDimension / max(bounds.width, bounds.height)
        let size = CGSize(width: max(1, bounds.width * scale), height: max(1, bounds.height * scale))
        let thumbnail = page.thumbnail(of: size, for: .mediaBox)
        return CoverImage.jpegData(from: thumbnail)
    }
}
