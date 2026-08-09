import Foundation

/// Every position in the app lives in **one** coordinate system: a UTF-16
/// offset into `BookContent.fullText`. That is what `NSRange` uses and what
/// `AVSpeechSynthesizer` reports in `willSpeakRangeOfSpeechString`, so no
/// conversion is ever required between the parser, the reader and the
/// speech engine.

struct Chapter: Codable, Hashable, Identifiable {
    var index: Int
    var title: String
    var location: Int
    var length: Int

    var id: Int { index }
    var range: NSRange { NSRange(location: location, length: length) }
}

/// Inline formatting a source document carried and the reader can show.
///
/// Deliberately a tiny set of *traits*, not a stylesheet: the reader owns its
/// own typography (font, size, colour, spacing) and always will, so the only
/// things worth keeping are the ones that change the meaning of the words —
/// emphasis, strength, code. Nothing here reaches the synthesiser:
/// `AVSpeechUtterance` has no SSML and no emphasis, so this is a visual
/// feature and is documented as one.
struct TextStyle: OptionSet, Codable, Hashable, Sendable {
    let rawValue: Int
    init(rawValue: Int) { self.rawValue = rawValue }

    static let bold = TextStyle(rawValue: 1 << 0)
    static let italic = TextStyle(rawValue: 1 << 1)
    static let monospaced = TextStyle(rawValue: 1 << 2)
    static let underline = TextStyle(rawValue: 1 << 3)
}

/// A styled span, in **paragraph-local** UTF-16 offsets.
///
/// Paragraph-local rather than global on purpose: the reader hands one
/// paragraph at a time to `ParagraphText`, which is the only thing that reads
/// these, and a run that is relative to its paragraph survives any change to
/// the text around it.
struct StyleRun: Codable, Hashable, Sendable {
    var location: Int
    var length: Int
    var style: TextStyle

    var range: NSRange { NSRange(location: location, length: length) }
    var upperBoundExclusive: Int { location + length }
}

struct Paragraph: Codable, Hashable, Identifiable {
    var index: Int
    var location: Int
    var length: Int
    var isHeading: Bool
    /// Inline formatting inside this paragraph. Empty for PDFs, and empty for
    /// EPUBs whose markup carried none.
    var styles: [StyleRun] = []

    var id: Int { index }
    var range: NSRange { NSRange(location: location, length: length) }

    /// Hand-written so a cache written before styles existed still decodes.
    /// `ContentCache.version` would discard it anyway; this keeps that a
    /// version decision rather than a decoding failure.
    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        index = try container.decode(Int.self, forKey: .index)
        location = try container.decode(Int.self, forKey: .location)
        length = try container.decode(Int.self, forKey: .length)
        isHeading = try container.decode(Bool.self, forKey: .isHeading)
        styles = try container.decodeIfPresent([StyleRun].self, forKey: .styles) ?? []
    }

    init(index: Int, location: Int, length: Int, isHeading: Bool, styles: [StyleRun] = []) {
        self.index = index
        self.location = location
        self.length = length
        self.isHeading = isHeading
        self.styles = styles
    }
}

struct BookContent: Codable, Hashable {
    var fullText: String
    var chapters: [Chapter]
    var paragraphs: [Paragraph]
    /// PDFs only: translation table between the offsets above and the raw
    /// per-page text, so the spoken word can be highlighted on the page
    /// itself. Nil for EPUBs.
    var pdfMap: PDFPositionMap?
    /// Image-only PDFs only: where each OCR'd word is drawn on its page. When
    /// this is present the "raw" offsets in `pdfMap` index the *synthetic* page
    /// text `OCRExtractor` produced rather than `PDFPage.string` (which is
    /// empty), and the reader must take its highlight rects and its
    /// tap-to-jump hit-testing from here instead of from `PDFSelection`.
    var ocrGeometry: PDFOCRGeometry?

    init(fullText: String = "",
         chapters: [Chapter] = [],
         paragraphs: [Paragraph] = [],
         pdfMap: PDFPositionMap? = nil,
         ocrGeometry: PDFOCRGeometry? = nil) {
        self.fullText = fullText
        self.chapters = chapters
        self.paragraphs = paragraphs
        self.pdfMap = pdfMap
        self.ocrGeometry = ocrGeometry
    }

    var utf16Length: Int { (fullText as NSString).length }

    var isEmpty: Bool { fullText.isBlank }

    func text(in range: NSRange) -> String {
        let ns = fullText as NSString
        let clamped = NSRange(location: min(max(0, range.location), ns.length),
                              length: max(0, min(range.length, ns.length - min(max(0, range.location), ns.length))))
        return ns.substring(with: clamped)
    }

    func paragraphText(_ paragraph: Paragraph) -> String {
        text(in: paragraph.range)
    }

    /// Index of the paragraph containing `offset` (the last paragraph whose
    /// start is `<= offset`). Returns 0 when there are no paragraphs.
    func paragraphIndex(for offset: Int) -> Int {
        guard !paragraphs.isEmpty else { return 0 }
        var low = 0
        var high = paragraphs.count - 1
        if offset <= paragraphs[0].location { return 0 }
        while low < high {
            let mid = (low + high + 1) / 2
            if paragraphs[mid].location <= offset { low = mid } else { high = mid - 1 }
        }
        return low
    }

    func chapterIndex(for offset: Int) -> Int? {
        guard !chapters.isEmpty else { return nil }
        var low = 0
        var high = chapters.count - 1
        if offset <= chapters[0].location { return 0 }
        while low < high {
            let mid = (low + high + 1) / 2
            if chapters[mid].location <= offset { low = mid } else { high = mid - 1 }
        }
        return low
    }
}

/// Accumulates paragraphs into a single `fullText` while recording exact
/// UTF-16 ranges. Shared by both parsers so the two produce identical
/// coordinate semantics.
final class BookContentBuilder {
    private let text = NSMutableString()
    private var paragraphs: [Paragraph] = []
    private var chapters: [Chapter] = []
    /// `location` stays nil until the chapter's first paragraph is appended:
    /// `text.length` at `beginChapter` time points *before* the paragraph
    /// separator, and an offset inside that separator snaps backwards into the
    /// previous chapter's last word when the engine seeks to it.
    private var openChapter: (title: String, location: Int?)?

    static let paragraphSeparator = "\n\n"

    var currentLocation: Int { text.length }

    func beginChapter(title: String) {
        closeChapter()
        openChapter = (title, nil)
    }

    func append(paragraph raw: String, isHeading: Bool = false) {
        append(cleaned: raw.collapsingWhitespace, isHeading: isHeading)
    }

    /// Appends text that the caller has already cleaned, verbatim. Returns the
    /// UTF-16 location it landed at, which is what the PDF pipeline needs to
    /// rebase its clean↔raw segments into global coordinates.
    @discardableResult
    func append(cleaned: String, isHeading: Bool = false, styles: [StyleRun] = []) -> Int? {
        guard !cleaned.isEmpty else { return nil }
        if text.length > 0 {
            text.append(Self.paragraphSeparator)
        }
        let location = text.length
        text.append(cleaned)
        let length = text.length - location
        paragraphs.append(Paragraph(index: paragraphs.count,
                                    location: location,
                                    length: length,
                                    isHeading: isHeading,
                                    styles: styles.filter { $0.length > 0 && $0.upperBoundExclusive <= length }))
        if openChapter?.location == nil { openChapter?.location = location }
        return location
    }

    /// Extends the paragraph most recently appended with `cleaned`, joined by
    /// `joiner`, instead of starting a new one. Returns the UTF-16 location the
    /// appended text landed at, or nil when there is no paragraph to extend.
    ///
    /// This is what a PDF page break needs. A page is not a paragraph: a word
    /// hyphenated across the break and a sentence that simply runs on both
    /// arrive as two blocks with nothing but the page boundary between them,
    /// and appended as two paragraphs they are read aloud as two fragments with
    /// a pause in the middle of a word.
    @discardableResult
    func append(continuation cleaned: String, joiner: String) -> Int? {
        guard !cleaned.isEmpty, let last = paragraphs.indices.last else { return nil }
        text.append(joiner)
        let location = text.length
        text.append(cleaned)
        paragraphs[last].length = text.length - paragraphs[last].location
        return location
    }

    /// UTF-16 length of the paragraph a continuation would extend.
    var openParagraphLength: Int { paragraphs.last?.length ?? 0 }

    func closeChapter() {
        guard let open = openChapter else { return }
        openChapter = nil
        // No paragraphs were appended: a chapter with nothing in it.
        guard let start = open.location else { return }
        let length = text.length - start
        guard length > 0 else { return }
        chapters.append(Chapter(index: chapters.count,
                                title: open.title,
                                location: start,
                                length: length))
    }

    func build() -> BookContent {
        closeChapter()
        return BookContent(fullText: text as String,
                           chapters: chapters,
                           paragraphs: paragraphs)
    }

    var isEmpty: Bool { text.length == 0 }
}
