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

struct Paragraph: Codable, Hashable, Identifiable {
    var index: Int
    var location: Int
    var length: Int
    var isHeading: Bool

    var id: Int { index }
    var range: NSRange { NSRange(location: location, length: length) }
}

struct BookContent: Codable, Hashable {
    var fullText: String
    var chapters: [Chapter]
    var paragraphs: [Paragraph]

    init(fullText: String = "", chapters: [Chapter] = [], paragraphs: [Paragraph] = []) {
        self.fullText = fullText
        self.chapters = chapters
        self.paragraphs = paragraphs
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
    private var openChapter: (title: String, location: Int)?

    static let paragraphSeparator = "\n\n"

    var currentLocation: Int { text.length }

    func beginChapter(title: String) {
        closeChapter()
        openChapter = (title, text.length)
    }

    func append(paragraph raw: String, isHeading: Bool = false) {
        let cleaned = raw.collapsingWhitespace
        guard !cleaned.isEmpty else { return }
        if text.length > 0 {
            text.append(Self.paragraphSeparator)
        }
        let location = text.length
        text.append(cleaned)
        let length = text.length - location
        paragraphs.append(Paragraph(index: paragraphs.count,
                                    location: location,
                                    length: length,
                                    isHeading: isHeading))
    }

    func closeChapter() {
        guard let open = openChapter else { return }
        openChapter = nil
        let length = text.length - open.location
        guard length > 0 else { return }
        chapters.append(Chapter(index: chapters.count,
                                title: open.title,
                                location: open.location,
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
