import Foundation
import os
import SwiftSoup
import ZIPFoundation

/// Unzips an EPUB, walks `META-INF/container.xml` -> OPF -> spine, and turns
/// each spine document into paragraphs via SwiftSoup.
///
/// The XHTML -> text conversion walks *every* text node in `<body>` and uses
/// the block-level tags only as paragraph *separators*, so text in a
/// `<section>`, a `<figure>`, a custom tag or bare in the body survives. It
/// used to keep the contents of nine whitelisted tags and silently drop
/// everything else.
///
/// Three subtrees are not prose and are not walked as if they were: `<br/>`
/// (`pieces(from:)`), `<math>` (`spokenMath(_:)`) and `<svg>`
/// (`svgText(_:)`).
struct EPUBParser: BookParser {
    /// Elements whose boundaries end a paragraph. Everything not in here is
    /// inline: its text is folded into the surrounding paragraph rather than
    /// dropped, which is what makes unknown/custom tags safe.
    static let blockTags: Set<String> = [
        "address", "article", "aside", "blockquote", "body", "caption", "center",
        "dd", "details", "div", "dl", "dt", "fieldset", "figcaption", "figure",
        "footer", "form", "h1", "h2", "h3", "h4", "h5", "h6", "header", "hgroup",
        "hr", "li", "main", "nav", "ol", "p", "pre", "section", "summary",
        "table", "tbody", "td", "tfoot", "th", "thead", "tr", "ul"
    ]
    static let headingTags: Set<String> = ["h1", "h2", "h3", "h4", "h5", "h6"]
    /// Never contributes spoken text. `annotation` and `annotation-xml` are
    /// MathML's fallback encodings — usually TeX, which is unreadable aloud —
    /// and `mphantom` is math that is deliberately invisible.
    static let skippedTags: Set<String> = ["script", "style", "head", "title", "noscript",
                                           "annotation", "annotation-xml", "mphantom"]

    /// MathML that lays its arguments out in two dimensions. Read in document
    /// order its text nodes lie: a fraction one-half says "1 2", a radical
    /// drops the radical. Without an `alttext` these are dropped rather than
    /// spoken wrong. Scripts (`msup` and friends) are *not* here — "x 2" for
    /// x² and "H 2 O" for H₂O are close enough to how they are read aloud.
    static let twoDimensionalMathTags: Set<String> = [
        "mfrac", "msqrt", "mroot", "mtable", "mtr", "mtd", "mlabeledtr",
        "mmultiscripts", "mstack", "mlongdiv", "msgroup", "msrow", "mscarries",
        "menclose", "mstyle-matrix"
    ]

    /// Zero-width operators MathML uses for structure — invisible times,
    /// function application. They are not silence to a tokenizer.
    static let invisibleMathOperators: Set<Character> = [
        "\u{2061}", "\u{2062}", "\u{2063}", "\u{2064}", "\u{200B}"
    ]

    /// Marks a `<br/>` in the walker's buffer. It is not a newline yet: a lone
    /// one is a line inside a paragraph, and a run of two or more is how a
    /// great many converted books write a paragraph break.
    static let lineBreakSentinel: Character = "\u{2028}"

    /// Inline tags worth keeping as `TextStyle` (v1.6 §4). Everything else
    /// about the source's presentation — fonts, sizes, colours, CSS — stays
    /// discarded: the reader owns its typography.
    static let styleTags: [String: TextStyle] = [
        "b": .bold, "strong": .bold,
        "i": .italic, "em": .italic, "cite": .italic, "dfn": .italic, "var": .italic,
        "code": .monospaced, "kbd": .monospaced, "samp": .monospaced,
        "tt": .monospaced, "pre": .monospaced,
        "u": .underline, "ins": .underline
    ]

    /// Font-obfuscation algorithms. A book whose *fonts* are obfuscated is
    /// perfectly readable — only the glyphs are scrambled — so these must not
    /// be mistaken for DRM.
    static let fontObfuscationAlgorithms: Set<String> = [
        "http://www.idpf.org/2008/embedding",
        "http://ns.adobe.com/pdf/enc#rc"
    ]

    fileprivate static let logger = Logger(subsystem: "zip.adi.hearsay", category: "EPUBParser")

    func parse(url: URL) throws -> ParsedBook {
        let workDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("HearsayEPUB-\(UUID().uuidString)", isDirectory: true)
        do {
            try FileManager.default.createDirectory(at: workDir, withIntermediateDirectories: true)
        } catch {
            // `unzipItem` below turns this into a `malformedEPUB`, which is
            // the wrong message, so say what really happened.
            Self.logger.error("Couldn't create a work directory for \(url.lastPathComponent, privacy: .public): \(error.localizedDescription, privacy: .public)")
        }
        defer { try? FileManager.default.removeItem(at: workDir) }

        do {
            try FileManager.default.unzipItem(at: url, to: workDir)
        } catch {
            throw ParseError.malformedEPUB("not a readable zip archive")
        }

        // Root of the unzipped payload — some archives nest everything in a
        // single top-level directory.
        let root = try Self.payloadRoot(in: workDir)

        let opfURL = try Self.opfURL(root: root)
        let opfDirectory = opfURL.deletingLastPathComponent()
        guard let opfData = try? Data(contentsOf: opfURL),
              let opfText = Self.decodeText(opfData) else {
            throw ParseError.malformedEPUB("unreadable package document")
        }
        let opf = try Self.parseXML(opfText, context: "package document")
        let elements = (try? opf.getAllElements().array()) ?? []

        var manifest: [String: ManifestItem] = [:]
        for element in elements where Self.localName(element.tagName()) == "item" {
            guard let parent = element.parent(),
                  Self.localName(parent.tagName()) == "manifest" else { continue }
            let id = Self.attribute(element, "id") ?? ""
            let href = Self.attribute(element, "href") ?? ""
            guard !id.isEmpty, !href.isEmpty else { continue }
            manifest[id] = ManifestItem(id: id,
                                        href: href,
                                        mediaType: (Self.attribute(element, "media-type") ?? "").lowercased(),
                                        properties: (Self.attribute(element, "properties") ?? "").lowercased())
        }

        // Spine order
        var spine: [ManifestItem] = []
        var ncxID: String?
        for element in elements {
            let tag = Self.localName(element.tagName())
            if tag == "spine" {
                ncxID = ncxID ?? Self.attribute(element, "toc")
            } else if tag == "itemref" {
                let idref = Self.attribute(element, "idref") ?? ""
                guard let item = manifest[idref] else { continue }
                let linear = (Self.attribute(element, "linear") ?? "").lowercased()
                guard linear != "no" else { continue }
                spine.append(item)
            }
        }
        guard !spine.isEmpty else { throw ParseError.malformedEPUB("empty spine") }

        // Spine documents on disk, in order. Needed both for the content walk
        // and for the encryption check.
        var spineURLs: [Int: URL] = [:]
        for (index, item) in spine.enumerated() {
            spineURLs[index] = Self.resolve(href: item.href, relativeTo: opfDirectory)
        }
        var protectedPaths = Set(spineURLs.values.map(\.path))
        protectedPaths.insert(opfURL.path)
        if let encrypted = Self.encryptedContentDocument(root: root, contentPaths: protectedPaths) {
            throw ParseError.malformedEPUB("DRM-protected: \(encrypted)")
        }

        // Metadata
        var title: String?
        var author: String?
        var coverMetaID: String?
        for element in elements {
            switch Self.localName(element.tagName()) {
            case "title":
                if let parent = element.parent(),
                   Self.localName(parent.tagName()) == "metadata",
                   title == nil {
                    title = ((try? element.text()) ?? "").collapsingWhitespace
                }
            case "creator":
                if author == nil {
                    author = ((try? element.text()) ?? "").collapsingWhitespace
                }
            case "meta":
                if (Self.attribute(element, "name") ?? "").lowercased() == "cover" {
                    coverMetaID = Self.attribute(element, "content")
                }
            default:
                break
            }
        }

        // Content. `documentStarts` / `anchorOffsets` are what the table of
        // contents is later resolved against.
        let builder = BookContentBuilder()
        var documentStarts: [Int: Int] = [:]
        var anchorOffsets: [AnchorKey: Int] = [:]
        for (index, item) in spine.enumerated() {
            guard let fileURL = spineURLs[index] else {
                Self.logger.error("EPUB spine item \(index) points at a missing file (\(item.href, privacy: .public))")
                continue
            }
            guard let data = try? Data(contentsOf: fileURL) else {
                // A whole chapter silently disappearing is worth a line in the
                // log; the rest of the book still imports.
                Self.logger.error("Couldn't read EPUB spine item \(index) at \(item.href, privacy: .public)")
                continue
            }
            guard let html = Self.decodeText(data), !html.isEmpty else { continue }
            let blocks = (try? Self.blocks(inXHTML: html)) ?? []
            guard !blocks.isEmpty else { continue }

            let chapterTitle = blocks.first(where: { $0.isHeading })?.text
                ?? "Chapter \(index + 1)"
            builder.beginChapter(title: chapterTitle)
            for block in blocks {
                guard let location = builder.append(cleaned: block.text,
                                                    isHeading: block.isHeading,
                                                    styles: block.styles) else { continue }
                if documentStarts[index] == nil { documentStarts[index] = location }
                for anchor in block.anchors {
                    let key = AnchorKey(document: index, id: anchor)
                    if anchorOffsets[key] == nil { anchorOffsets[key] = location }
                }
            }
            builder.closeChapter()
        }

        var content = builder.build()
        guard !content.isEmpty else { throw ParseError.noReadableText }

        // A real table of contents beats one chapter per spine file.
        let tocChapters = Self.tableOfContentsChapters(manifest: manifest,
                                                       ncxID: ncxID,
                                                       opfDirectory: opfDirectory,
                                                       spineURLs: spineURLs,
                                                       documentStarts: documentStarts,
                                                       anchorOffsets: anchorOffsets,
                                                       totalLength: content.utf16Length)
        if !tocChapters.isEmpty { content.chapters = tocChapters }

        // Cover image
        var coverData: Data?
        let coverItem = manifest.values.first(where: { $0.properties.contains("cover-image") })
            ?? coverMetaID.flatMap { manifest[$0] }
            ?? manifest.values.first(where: { $0.mediaType.hasPrefix("image/") && $0.href.lowercased().contains("cover") })
        if let coverItem,
           let coverURL = Self.resolve(href: coverItem.href, relativeTo: opfDirectory),
           let raw = try? Data(contentsOf: coverURL) {
            coverData = CoverImage.normalizedCover(from: raw)
        }

        let resolvedTitle = (title?.isBlank == false) ? title : url.deletingPathExtension().lastPathComponent
        return ParsedBook(content: content,
                          title: resolvedTitle,
                          author: (author?.isBlank == false) ? author : nil,
                          coverData: coverData)
    }

    // MARK: - Types

    struct ManifestItem {
        var id: String
        var href: String
        var mediaType: String
        var properties: String
    }

    struct AnchorKey: Hashable {
        var document: Int
        var id: String
    }

    struct Block {
        var text: String
        var isHeading: Bool
        var anchors: [String] = []
        var styles: [StyleRun] = []
    }

    /// A run of text as it came out of the markup, with the inline traits that
    /// were active over it. Whitespace is deliberately *not* collapsed yet:
    /// collapsing moves every style boundary, so `pieces(from:)` has to do
    /// both at once.
    struct Fragment {
        var text: String
        var style: TextStyle
    }

    /// One paragraph's worth of walked text: the text itself, and the styled
    /// spans inside it in paragraph-local UTF-16 offsets.
    struct Piece: Equatable {
        var text: String
        var styles: [StyleRun] = []
    }

    struct TOCEntry {
        var title: String
        var path: String
        var fragment: String?
    }

    // MARK: - XHTML -> paragraphs

    /// Every text node in the document body, cut into paragraphs at
    /// block-element boundaries. Nothing is emitted twice (each text node is
    /// visited once) and nothing is silently dropped except the tags in
    /// `skippedTags` and the annotations `isDroppedAnnotation` recognises.
    static func blocks(inXHTML html: String) throws -> [Block] {
        let document = try SwiftSoup.parse(html)
        let walker = BlockWalker()
        walker.walk(document.body() ?? document, isHeading: false)
        walker.flush(isHeading: false)
        if walker.blocks.isEmpty {
            let bodyText = ((try? document.body()?.text()) ?? "")?.collapsingWhitespace ?? ""
            if !bodyText.isEmpty { walker.blocks.append(Block(text: bodyText, isHeading: false)) }
        }
        return walker.blocks
    }

    /// Depth-first text collector. A class because the recursion mutates it.
    final class BlockWalker {
        var blocks: [Block] = []
        private var buffer: [Fragment] = []
        /// Element ids seen since the last emitted block; they belong to the
        /// next paragraph, which is what a `#fragment` in the ToC points at.
        private var pendingAnchors: [String] = []

        func walk(_ node: Node, isHeading: Bool, style: TextStyle = []) {
            for child in node.getChildNodes() {
                if let text = child as? TextNode {
                    buffer.append(Fragment(text: text.getWholeText(), style: style))
                    continue
                }
                guard let element = child as? Element else { continue }
                let tag = EPUBParser.localName(element.tagName())
                if EPUBParser.skippedTags.contains(tag) { continue }
                if EPUBParser.isDroppedAnnotation(element, tag: tag) { continue }
                if tag == "br" {
                    buffer.append(Fragment(text: String(EPUBParser.lineBreakSentinel), style: []))
                    continue
                }
                // Two subtrees whose text is not prose and must not be walked
                // as if it were.
                if tag == "math" {
                    record(element)
                    buffer.append(Fragment(text: EPUBParser.spokenMath(element), style: style))
                    continue
                }
                if tag == "svg" {
                    record(element)
                    buffer.append(Fragment(text: EPUBParser.svgText(element), style: style))
                    continue
                }
                // Inline traits accumulate down the tree: `<em><strong>` is
                // both, and a `<pre><code>` is monospaced once.
                let inner = style.union(EPUBParser.styleTags[tag] ?? [])
                if EPUBParser.blockTags.contains(tag) {
                    // The boundary ends whatever paragraph was being built…
                    flush(isHeading: isHeading)
                    record(element)
                    let heading = EPUBParser.headingTags.contains(tag)
                    walk(element, isHeading: heading, style: inner)
                    // …and so does the closing tag.
                    flush(isHeading: heading)
                } else {
                    record(element)
                    walk(element, isHeading: isHeading, style: inner)
                }
            }
        }

        func flush(isHeading: Bool) {
            let pieces = EPUBParser.pieces(from: buffer)
            buffer = []
            // Anchors survive an empty flush: `<div id="c2"><p>…` must attach
            // "c2" to the paragraph inside the div.
            guard !pieces.isEmpty else { return }
            for piece in pieces {
                blocks.append(Block(text: piece.text,
                                    isHeading: isHeading,
                                    anchors: pendingAnchors,
                                    styles: piece.styles))
                pendingAnchors = []
            }
        }

        private func record(_ element: Element) {
            if let id = EPUBParser.attribute(element, "id"), !id.isEmpty {
                pendingAnchors.append(id)
            }
            // Pre-EPUB3 books anchor with `<a name="…">`.
            if EPUBParser.localName(element.tagName()) == "a",
               let name = EPUBParser.attribute(element, "name"), !name.isEmpty {
                pendingAnchors.append(name)
            }
        }
    }

    /// Cuts a walker buffer into paragraph-sized pieces.
    ///
    /// A `<br/>` is ambiguous in the wild: in verse it ends a line, and in the
    /// countless books converted from hard-wrapped plain text it ends nothing
    /// at all. So a lone break becomes a real newline *inside* the paragraph —
    /// the reader shows the line, the synthesiser reads straight through it,
    /// and a stanza is still one paragraph rather than five — while a run of
    /// two or more, which is how those same books write a paragraph break,
    /// starts a new piece. Leading and trailing breaks contribute nothing.
    static func pieces(from raw: String) -> [Piece] {
        pieces(from: [Fragment(text: raw, style: [])])
    }

    /// Collapses whitespace and cuts the buffer into pieces in one pass,
    /// carrying the style spans with it. One pass because it has to be one:
    /// collapsing a run of spaces moves every boundary after it, so styles
    /// recorded against the raw text would all be wrong by the time it is
    /// clean.
    static func pieces(from fragments: [Fragment]) -> [Piece] {
        var pieces: [Piece] = []
        var text = ""
        var styles: [StyleRun] = []
        var pendingSpace = false
        var pendingBreaks = 0
        var lastStyle: TextStyle = []

        func append(_ character: String, _ style: TextStyle) {
            let start = (text as NSString).length
            text += character
            guard !style.isEmpty else { return }
            let length = (text as NSString).length - start
            if var last = styles.last, last.style == style, last.upperBoundExclusive == start {
                last.length += length
                styles[styles.count - 1] = last
            } else {
                styles.append(StyleRun(location: start, length: length, style: style))
            }
        }

        func closePiece() {
            if !text.isEmpty { pieces.append(Piece(text: text, styles: styles)) }
            text = ""
            styles = []
            pendingSpace = false
            pendingBreaks = 0
            lastStyle = []
        }

        for fragment in fragments {
            for character in fragment.text {
                if character == lineBreakSentinel {
                    pendingBreaks += 1
                    pendingSpace = false
                    continue
                }
                if character.isWhitespace {
                    pendingSpace = true
                    continue
                }
                // A real character decides what the pending whitespace meant.
                if pendingBreaks >= 2 {
                    closePiece()
                } else if pendingBreaks == 1 {
                    if !text.isEmpty { append("\n", lastStyle.intersection(fragment.style)) }
                } else if pendingSpace, !text.isEmpty {
                    // The joining space belongs to both sides or neither, so
                    // it takes what they have in common: a bold phrase stays
                    // one run, and an underline never leaks past its word.
                    append(" ", lastStyle.intersection(fragment.style))
                }
                pendingBreaks = 0
                pendingSpace = false
                append(String(character), fragment.style)
                lastStyle = fragment.style
            }
        }
        closePiece()
        return pieces
    }

    /// MathML, read aloud.
    ///
    /// `alttext` is what the author wrote for exactly this purpose, so it
    /// wins. Failing that, a *flat* expression — symbols, numbers and
    /// operators in a row — is folded into the sentence, which is how it would
    /// be read anyway. A two-dimensional one is dropped rather than spoken
    /// wrong (`twoDimensionalMathTags`), and its TeX `<annotation>` fallback
    /// goes with it. Before this, every `<math>` was walked as prose and the
    /// TeX came out as glyph soup.
    static func spokenMath(_ element: Element) -> String {
        if let alt = attribute(element, "alttext")?.collapsingWhitespace, !alt.isEmpty {
            return " \(alt) "
        }
        let descendants = (try? element.getAllElements().array()) ?? []
        for descendant in descendants where twoDimensionalMathTags.contains(localName(descendant.tagName())) {
            return " "
        }
        let text = mathText(element)
        return text.isEmpty ? " " : " \(text) "
    }

    /// Text nodes of a flat MathML expression, one space between elements so
    /// `<mi>x</mi><mo>=</mo><mn>2</mn>` reads "x = 2" and not "x=2", with the
    /// invisible structural operators removed.
    private static func mathText(_ element: Element) -> String {
        var out = ""
        func walk(_ node: Node) {
            for child in node.getChildNodes() {
                if let text = child as? TextNode {
                    out += text.getWholeText()
                    continue
                }
                guard let element = child as? Element else { continue }
                guard !skippedTags.contains(localName(element.tagName())) else { continue }
                out += " "
                walk(element)
            }
        }
        walk(element)
        return out.filter { !invisibleMathOperators.contains($0) }.collapsingWhitespace
    }

    /// The words inside an `<svg>`: its `<title>`, `<desc>` and `<text>` runs,
    /// in document order and one line each. Everything else in there is
    /// geometry.
    ///
    /// SVG used to be skipped whole. That is right for a decorative drawing
    /// and wrong for a fixed-layout book — a comic, or a scan typeset as SVG
    /// text — where the entire page lives inside the element and skipping it
    /// meant importing the book as "no readable text".
    static func svgText(_ element: Element) -> String {
        let carriers: Set<String> = ["title", "desc", "text"]
        var runs: [String] = []
        for descendant in ((try? element.getAllElements().array()) ?? []) {
            let tag = localName(descendant.tagName())
            guard carriers.contains(tag) else { continue }
            // `text()` walks the `<tspan>`s a `<text>` is made of.
            let text = ((try? descendant.text()) ?? "").collapsingWhitespace
            guard !text.isEmpty else { continue }
            runs.append(text)
        }
        guard !runs.isEmpty else { return "" }
        return " " + runs.joined(separator: String(lineBreakSentinel)) + " "
    }

    /// Ruby readings and footnote-reference markers: visible, but nonsense
    /// when spoken ("The cat[1] sat" -> "The cat one sat").
    static func isDroppedAnnotation(_ element: Element, tag: String) -> Bool {
        // Ruby annotation text and its parenthesis fallbacks; the base text
        // (`<rb>` or the bare text) stays.
        if tag == "rt" || tag == "rp" { return true }
        // `text()` walks the subtree, so only ask for it for the two tags that
        // can possibly be markers.
        if tag == "sup" {
            return isFootnoteMarker(((try? element.text()) ?? "").collapsingWhitespace)
        }
        if tag == "a" {
            let epubType = (attribute(element, "type") ?? "").lowercased()
            if epubType.contains("noteref") { return true }
            let href = attribute(element, "href") ?? ""
            guard href.contains("#") else { return false }
            return isFootnoteMarker(((try? element.text()) ?? "").collapsingWhitespace)
        }
        return false
    }

    /// "[1]", "(12)", "3", "*", "†" — a reference marker, not prose.
    static func isFootnoteMarker(_ raw: String) -> Bool {
        var text = raw.collapsingWhitespace
        guard !text.isEmpty, text.count <= 8 else { return false }
        if let first = text.first, "[({".contains(first) { text.removeFirst() }
        if let last = text.last, "])}".contains(last) { text.removeLast() }
        text = text.trimmingCharacters(in: .whitespaces)
        guard !text.isEmpty else { return false }
        if text.allSatisfy(\.isNumber) { return true }
        return text.allSatisfy { "*†‡§¶#".contains($0) }
    }

    // MARK: - Table of contents

    /// Chapters from the EPUB3 nav document or the EPUB2 NCX, mapped onto the
    /// offsets the content walk recorded. Empty when there is no usable ToC,
    /// in which case the per-spine-file chapters stand.
    static func tableOfContentsChapters(manifest: [String: ManifestItem],
                                        ncxID: String?,
                                        opfDirectory: URL,
                                        spineURLs: [Int: URL],
                                        documentStarts: [Int: Int],
                                        anchorOffsets: [AnchorKey: Int],
                                        totalLength: Int) -> [Chapter] {
        var entries: [TOCEntry] = []
        if let navItem = manifest.values.first(where: { $0.properties.split(separator: " ").contains("nav") }),
           let navURL = resolve(href: navItem.href, relativeTo: opfDirectory),
           let data = try? Data(contentsOf: navURL),
           let text = decodeText(data) {
            entries = navEntries(inXHTML: text, baseDirectory: navURL.deletingLastPathComponent())
        }
        if entries.isEmpty {
            let ncxItem = ncxID.flatMap { manifest[$0] }
                ?? manifest.values.first(where: { $0.mediaType == "application/x-dtbncx+xml" })
            if let ncxItem,
               let ncxURL = resolve(href: ncxItem.href, relativeTo: opfDirectory),
               let data = try? Data(contentsOf: ncxURL),
               let text = decodeText(data) {
                entries = ncxEntries(inXML: text, baseDirectory: ncxURL.deletingLastPathComponent())
            }
        }
        guard !entries.isEmpty else { return [] }

        var documentIndex: [String: Int] = [:]
        for (index, url) in spineURLs { documentIndex[url.path] = index }

        // ToC order, monotonically increasing, one chapter per distinct
        // offset. Several entries into one spine file are fine; entries that
        // land on a document with no text (or outside the spine) are dropped.
        var located: [(title: String, offset: Int)] = []
        for entry in entries {
            guard let document = documentIndex[entry.path] else { continue }
            let anchored = entry.fragment.flatMap { anchorOffsets[AnchorKey(document: document, id: $0)] }
            guard let offset = anchored ?? documentStarts[document] else { continue }
            guard let last = located.last else {
                located.append((entry.title, offset))
                continue
            }
            guard offset > last.offset else { continue }
            located.append((entry.title, offset))
        }
        guard !located.isEmpty else { return [] }

        return located.enumerated().map { index, entry in
            let end = index + 1 < located.count ? located[index + 1].offset : totalLength
            return Chapter(index: index,
                           title: entry.title.isBlank ? "Chapter \(index + 1)" : entry.title,
                           location: entry.offset,
                           length: max(0, end - entry.offset))
        }
    }

    /// `<nav epub:type="toc">`'s links, in document order.
    static func navEntries(inXHTML html: String, baseDirectory: URL) -> [TOCEntry] {
        guard let document = try? SwiftSoup.parse(html) else { return [] }
        let all = (try? document.getAllElements().array()) ?? []
        let navs = all.filter { localName($0.tagName()) == "nav" }
        let toc = navs.first(where: { (attribute($0, "type") ?? "").lowercased().contains("toc") })
            ?? navs.first
        let scope: Element? = toc ?? document.body()
        guard let scope else { return [] }
        return links(in: scope, baseDirectory: baseDirectory)
    }

    /// The NCX `<navMap>`'s navPoints, in document order.
    static func ncxEntries(inXML xml: String, baseDirectory: URL) -> [TOCEntry] {
        guard let document = try? SwiftSoup.parse(xml, "", Parser.xmlParser()),
              let all = try? document.getAllElements().array() else { return [] }
        var entries: [TOCEntry] = []
        for element in all where localName(element.tagName()) == "navpoint" {
            // navLabel and content are direct children per the NCX schema, and
            // looking only at them keeps a deeply nested navMap linear.
            let children = element.children().array()
            let label = children.first { localName($0.tagName()) == "navlabel" }
            let text = label?.children().array().first { localName($0.tagName()) == "text" }
            let content = children.first { localName($0.tagName()) == "content" }
            guard let src = content.flatMap({ attribute($0, "src") }) else { continue }
            let title = ((try? text?.text()) ?? "")?.collapsingWhitespace ?? ""
            guard let entry = entry(title: title, href: src, baseDirectory: baseDirectory) else { continue }
            entries.append(entry)
        }
        return entries
    }

    private static func links(in scope: Element, baseDirectory: URL) -> [TOCEntry] {
        let all = (try? scope.getAllElements().array()) ?? []
        var entries: [TOCEntry] = []
        for element in all where localName(element.tagName()) == "a" {
            guard let href = attribute(element, "href") else { continue }
            let title = ((try? element.text()) ?? "").collapsingWhitespace
            guard let entry = entry(title: title, href: href, baseDirectory: baseDirectory) else { continue }
            entries.append(entry)
        }
        return entries
    }

    private static func entry(title: String, href: String, baseDirectory: URL) -> TOCEntry? {
        guard !href.isEmpty, !href.hasPrefix("#") else { return nil }
        var path = href
        var fragment: String?
        if let hash = href.firstIndex(of: "#") {
            path = String(href[href.startIndex..<hash])
            let raw = String(href[href.index(after: hash)...])
            fragment = raw.isEmpty ? nil : (raw.removingPercentEncoding ?? raw)
        }
        guard let url = resolve(href: path, relativeTo: baseDirectory) else { return nil }
        return TOCEntry(title: title, path: url.path, fragment: fragment)
    }

    // MARK: - Encryption

    /// The first *content* document encrypted with something other than a
    /// font-obfuscation algorithm, or nil when the book is readable.
    ///
    /// `META-INF/encryption.xml` on its own means nothing: the overwhelmingly
    /// common case is obfuscated embedded fonts, which leaves every word of
    /// the text perfectly readable. Only an encrypted spine document (or the
    /// package document itself) actually stops us.
    static func encryptedContentDocument(root: URL, contentPaths: Set<String>) -> String? {
        let url = root.appendingPathComponent("META-INF/encryption.xml")
        guard FileManager.default.fileExists(atPath: url.path) else { return nil }
        guard let data = try? Data(contentsOf: url),
              let text = decodeText(data),
              let document = try? SwiftSoup.parse(text, "", Parser.xmlParser()),
              let all = try? document.getAllElements().array() else {
            // Present but unreadable: assume the worst rather than hand the
            // user a book of mojibake.
            logger.error("Unreadable META-INF/encryption.xml — treating the book as protected")
            return "unreadable encryption.xml"
        }

        for element in all where localName(element.tagName()) == "encrypteddata" {
            let descendants = (try? element.getAllElements().array()) ?? []
            let method = descendants.first { localName($0.tagName()) == "encryptionmethod" }
            let algorithm = (method.flatMap { attribute($0, "algorithm") } ?? "").lowercased()
            if fontObfuscationAlgorithms.contains(algorithm) { continue }

            let reference = descendants.first { localName($0.tagName()) == "cipherreference" }
            guard let uri = reference.flatMap({ attribute($0, "uri") }) else {
                logger.error("encryption.xml entry with no CipherReference — treating the book as protected")
                return "encrypted resource"
            }
            guard let resolved = resolve(href: uri, relativeTo: root) else { continue }
            if contentPaths.contains(resolved.path) { return uri }
        }
        return nil
    }

    // MARK: - Text decoding

    /// Decodes a spine document / OPF / NCX: BOM first, then the XML
    /// declaration's `encoding=`, then UTF-8 with a Latin-1 backstop. A
    /// UTF-16 document used to come back as Latin-1 mojibake.
    static func decodeText(_ data: Data) -> String? {
        let head = [UInt8](data.prefix(4))
        if head.count >= 3, head[0] == 0xEF, head[1] == 0xBB, head[2] == 0xBF {
            return String(data: data.dropFirst(3), encoding: .utf8)
        }
        if head.count >= 2, head[0] == 0xFF, head[1] == 0xFE {
            return String(data: data.dropFirst(2), encoding: .utf16LittleEndian)
        }
        if head.count >= 2, head[0] == 0xFE, head[1] == 0xFF {
            return String(data: data.dropFirst(2), encoding: .utf16BigEndian)
        }
        // BOM-less UTF-16 still starts with "<" in one byte and 0 in the other.
        if head.count >= 2, head[0] != 0x00, head[1] == 0x00,
           let text = String(data: data, encoding: .utf16LittleEndian) {
            return text
        }
        if head.count >= 2, head[0] == 0x00, head[1] != 0x00,
           let text = String(data: data, encoding: .utf16BigEndian) {
            return text
        }
        if let declared = declaredEncoding(in: data),
           declared != .utf8,
           let text = String(data: data, encoding: declared) {
            return text
        }
        return String(data: data, encoding: .utf8) ?? String(data: data, encoding: .isoLatin1)
    }

    /// `<?xml version="1.0" encoding="ISO-8859-1"?>`, or an HTML `<meta
    /// charset>` in the first few hundred bytes.
    static func declaredEncoding(in data: Data) -> String.Encoding? {
        let prefix = data.prefix(1024)
        guard let ascii = String(data: prefix, encoding: .isoLatin1)?.lowercased() else { return nil }
        guard let range = ascii.range(of: "encoding=") ?? ascii.range(of: "charset=") else { return nil }
        var rest = ascii[range.upperBound...].drop(while: { $0 == " " || $0 == "\"" || $0 == "'" })
        rest = rest.prefix(while: { $0 != "\"" && $0 != "'" && $0 != " " && $0 != "?" && $0 != ">" && $0 != ";" })
        let name = String(rest)
        guard !name.isEmpty else { return nil }
        return encoding(named: name)
    }

    static func encoding(named raw: String) -> String.Encoding? {
        switch raw.lowercased() {
        case "utf-8", "utf8": return .utf8
        case "utf-16", "utf16", "unicode": return .utf16
        case "utf-16le", "utf16le": return .utf16LittleEndian
        case "utf-16be", "utf16be": return .utf16BigEndian
        case "iso-8859-1", "iso8859-1", "latin1", "latin-1": return .isoLatin1
        case "windows-1252", "cp1252": return .windowsCP1252
        case "us-ascii", "ascii": return .ascii
        default:
            let cf = CFStringConvertIANACharSetNameToEncoding(raw as CFString)
            guard cf != kCFStringEncodingInvalidId else { return nil }
            return String.Encoding(rawValue: CFStringConvertEncodingToNSStringEncoding(cf))
        }
    }

    // MARK: - Namespace-agnostic XML helpers

    /// `"opf:itemref"` -> `"itemref"`. EPUBs in the wild prefix the whole
    /// package document, and matching on the raw tag name parsed those as an
    /// empty spine.
    static func localName(_ raw: String) -> String {
        let lower = raw.lowercased()
        guard let colon = lower.lastIndex(of: ":") else { return lower }
        return String(lower[lower.index(after: colon)...])
    }

    /// Attribute lookup by *local* name, so `opf:href` answers to `href`.
    static func attribute(_ element: Element, _ name: String) -> String? {
        let wanted = name.lowercased()
        if let direct = try? element.attr(name), !direct.isEmpty { return direct }
        guard let attributes = element.getAttributes() else { return nil }
        for attribute in attributes where localName(attribute.getKey()) == wanted {
            let value = attribute.getValue()
            if !value.isEmpty { return value }
        }
        return nil
    }

    // MARK: - Structure helpers

    static func parseXML(_ text: String, context: String) throws -> Document {
        do {
            return try SwiftSoup.parse(text, "", Parser.xmlParser())
        } catch {
            throw ParseError.malformedEPUB("invalid \(context)")
        }
    }

    /// Finds the directory that actually contains `META-INF`.
    static func payloadRoot(in directory: URL) throws -> URL {
        let fm = FileManager.default
        if fm.fileExists(atPath: directory.appendingPathComponent("META-INF/container.xml").path) {
            return directory
        }
        let children = (try? fm.contentsOfDirectory(at: directory,
                                                    includingPropertiesForKeys: [.isDirectoryKey],
                                                    options: [.skipsHiddenFiles])) ?? []
        for child in children {
            var isDirectory: ObjCBool = false
            guard fm.fileExists(atPath: child.path, isDirectory: &isDirectory), isDirectory.boolValue else { continue }
            if fm.fileExists(atPath: child.appendingPathComponent("META-INF/container.xml").path) {
                return child
            }
        }
        throw ParseError.malformedEPUB("missing META-INF/container.xml")
    }

    static func opfURL(root: URL) throws -> URL {
        let containerURL = root.appendingPathComponent("META-INF/container.xml")
        guard let data = try? Data(contentsOf: containerURL),
              let text = decodeText(data) else {
            throw ParseError.malformedEPUB("missing META-INF/container.xml")
        }
        let document = try parseXML(text, context: "container.xml")
        var fullPath: String?
        for element in ((try? document.getAllElements().array()) ?? [])
        where localName(element.tagName()) == "rootfile" {
            let path = attribute(element, "full-path") ?? ""
            if !path.isEmpty { fullPath = path; break }
        }
        guard let fullPath, let resolved = resolve(href: fullPath, relativeTo: root) else {
            throw ParseError.malformedEPUB("container.xml has no rootfile")
        }
        guard FileManager.default.fileExists(atPath: resolved.path) else {
            throw ParseError.malformedEPUB("package document missing at \(fullPath)")
        }
        return resolved
    }

    /// Resolves a (possibly percent-encoded, possibly fragment-carrying)
    /// manifest href against a directory URL.
    static func resolve(href: String, relativeTo directory: URL) -> URL? {
        var path = href
        if let hashIndex = path.firstIndex(of: "#") { path = String(path[path.startIndex..<hashIndex]) }
        guard !path.isEmpty else { return nil }
        let decoded = path.removingPercentEncoding ?? path
        return URL(fileURLWithPath: decoded, relativeTo: directory).standardizedFileURL
    }
}
