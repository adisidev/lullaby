import Foundation
import UniformTypeIdentifiers

enum BookFormat: String, Codable, CaseIterable, Sendable {
    case pdf
    case epub

    var displayName: String {
        switch self {
        case .pdf: return "PDF"
        case .epub: return "EPUB"
        }
    }

    static func from(url: URL) -> BookFormat? {
        BookFormat(rawValue: url.pathExtension.lowercased())
    }

    static var importableContentTypes: [UTType] {
        var types: [UTType] = [.pdf]
        if let epub = UTType(filenameExtension: "epub") { types.append(epub) }
        return types
    }
}

/// Result of a parse: the reflowed content plus whatever metadata the file
/// format could supply.
struct ParsedBook: Sendable {
    var content: BookContent
    var title: String?
    var author: String?
    var coverData: Data?
}

enum ParseError: LocalizedError, Equatable {
    case unsupportedFormat(String)
    case unreadableFile(String)
    case encryptedPDF
    case noReadableText
    case malformedEPUB(String)

    var errorDescription: String? {
        switch self {
        case .unsupportedFormat(let ext):
            return "“\(ext)” files aren't supported. Import a PDF or EPUB."
        case .unreadableFile(let name):
            return "Couldn't open “\(name)”."
        case .encryptedPDF:
            return "This PDF is password-protected, so its text can't be read."
        case .noReadableText:
            return "No readable text found — this looks like a scanned or image-only document."
        case .malformedEPUB(let detail):
            return "This EPUB is malformed (\(detail))."
        }
    }
}

protocol BookParser: Sendable {
    func parse(url: URL) throws -> ParsedBook
}

enum BookParsers {
    /// `onOCRProgress` reports `(page, pageCount)` while an image-only PDF is
    /// being recognised, so the importer and the reader's loading view can say
    /// "Recognizing page 12 of 340…". It is only ever called for PDFs, only
    /// when there is no text layer, and never on the main actor.
    static func parser(for format: BookFormat,
                       onOCRProgress: (@Sendable (Int, Int) -> Void)? = nil) -> BookParser {
        switch format {
        case .pdf:
            var parser = PDFParser()
            parser.onOCRProgress = onOCRProgress
            return parser
        case .epub:
            return EPUBParser()
        }
    }

    /// Throws a `ParseError` for everything the file itself can be wrong about,
    /// and — since v1.4 — a plain `CancellationError` when the calling task is
    /// cancelled part-way through recognising a scan. That is deliberately not
    /// a `ParseError`: nothing is wrong with the book, and a caller that
    /// cancelled the parse is not waiting to be told about it. Call this from
    /// the task that owns the cancellation, or `OCRExtractor` will never see it.
    static func parse(url: URL,
                      format: BookFormat,
                      onOCRProgress: (@Sendable (Int, Int) -> Void)? = nil) throws -> ParsedBook {
        let parsed = try parser(for: format, onOCRProgress: onOCRProgress).parse(url: url)
        guard !parsed.content.isEmpty else { throw ParseError.noReadableText }
        return parsed
    }

    static func parse(url: URL) throws -> ParsedBook {
        guard let format = BookFormat.from(url: url) else {
            throw ParseError.unsupportedFormat(url.pathExtension)
        }
        return try parse(url: url, format: format)
    }
}
