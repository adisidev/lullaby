import Foundation
import PDFKit

/// Extracts reflowed text from a PDF using PDFKit.
///
/// - Runs of whitespace are collapsed.
/// - Line-break hyphens (`exam-\nple`) are re-joined.
/// - Blank-line separated blocks become paragraphs; very long blocks are
///   split at sentence boundaries so the reader has usable scroll anchors.
/// - Chapters come from the PDF outline when one exists (top-level entries
///   mapped to the character offset where their destination page begins),
///   otherwise the whole document is a single chapter.
struct PDFParser: BookParser {
    /// Blocks longer than this are sub-divided at sentence boundaries.
    static let maxBlockLength = 1200
    static let targetSplitLength = 700

    func parse(url: URL) throws -> ParsedBook {
        guard let document = PDFDocument(url: url) else {
            throw ParseError.unreadableFile(url.lastPathComponent)
        }
        if document.isEncrypted && document.isLocked {
            throw ParseError.encryptedPDF
        }

        let builder = BookContentBuilder()
        var pageStartOffsets: [Int] = []

        for pageIndex in 0..<document.pageCount {
            pageStartOffsets.append(builder.currentLocation)
            guard let page = document.page(at: pageIndex),
                  let raw = page.string else { continue }
            let dehyphenated = Self.dehyphenate(raw)
            for block in Self.blocks(in: dehyphenated) {
                for piece in Self.split(block: block) {
                    builder.append(paragraph: piece)
                }
            }
        }

        var content = builder.build()
        guard !content.isEmpty else { throw ParseError.noReadableText }

        content.chapters = Self.chapters(from: document,
                                         pageStartOffsets: pageStartOffsets,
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

    // MARK: - Text shaping

    /// `exam-\nple` -> `example`. Only joins when a word character sits on
    /// both sides of the hyphen, so ranges like "1990-\n1995" survive.
    static func dehyphenate(_ text: String) -> String {
        guard let regex = try? NSRegularExpression(pattern: "(\\p{L})-[ \\t]*\\r?\\n[ \\t]*(\\p{L})") else {
            return text
        }
        let ns = text as NSString
        return regex.stringByReplacingMatches(in: text,
                                              range: NSRange(location: 0, length: ns.length),
                                              withTemplate: "$1$2")
    }

    /// Splits page text into blank-line separated blocks.
    static func blocks(in text: String) -> [String] {
        let normalizedNewlines = text.replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
        let separated = normalizedNewlines.components(separatedBy: "\n")
        var blocks: [String] = []
        var current: [String] = []
        for line in separated {
            if line.trimmingCharacters(in: .whitespaces).isEmpty {
                if !current.isEmpty {
                    blocks.append(current.joined(separator: " "))
                    current = []
                }
            } else {
                current.append(line)
            }
        }
        if !current.isEmpty { blocks.append(current.joined(separator: " ")) }
        return blocks.map { $0.collapsingWhitespace }.filter { !$0.isEmpty }
    }

    /// PDFs frequently give a whole page as one block. Split those at
    /// sentence boundaries so the reader can scroll and highlight sensibly.
    static func split(block: String) -> [String] {
        guard (block as NSString).length > maxBlockLength else { return [block] }
        let ns = block as NSString
        let sentences = Tokenization.sentences(in: block)
        guard sentences.count > 1 else { return [block] }

        var pieces: [String] = []
        var start = sentences[0].location
        var end = start
        for sentence in sentences {
            end = sentence.upperBoundExclusive
            if end - start >= targetSplitLength {
                pieces.append(ns.substring(with: NSRange(location: start, length: end - start)).collapsingWhitespace)
                start = end
            }
        }
        if end > start {
            pieces.append(ns.substring(with: NSRange(location: start, length: end - start)).collapsingWhitespace)
        }
        let nonEmpty = pieces.filter { !$0.isEmpty }
        return nonEmpty.isEmpty ? [block] : nonEmpty
    }

    // MARK: - Outline

    static func chapters(from document: PDFDocument,
                         pageStartOffsets: [Int],
                         totalLength: Int) -> [Chapter] {
        guard let root = document.outlineRoot, root.numberOfChildren > 0 else {
            return [Chapter(index: 0, title: "Full text", location: 0, length: totalLength)]
        }

        var marks: [(title: String, location: Int)] = []
        for i in 0..<root.numberOfChildren {
            guard let child = root.child(at: i) else { continue }
            let label = (child.label ?? "").collapsingWhitespace
            guard let page = child.destination?.page,
                  let pageIndex = document.index(for: page) as Int?,
                  pageIndex >= 0, pageIndex < pageStartOffsets.count else { continue }
            let location = pageStartOffsets[pageIndex]
            marks.append((label.isEmpty ? "Chapter \(marks.count + 1)" : label, location))
        }

        marks.sort { $0.location < $1.location }
        // Merge outline entries that resolve to the same character offset.
        var deduped: [(title: String, location: Int)] = []
        for mark in marks where deduped.last?.location != mark.location {
            deduped.append(mark)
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
