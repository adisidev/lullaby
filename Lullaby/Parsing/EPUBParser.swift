import Foundation
import SwiftSoup
import ZIPFoundation

/// Unzips an EPUB, walks `META-INF/container.xml` -> OPF -> spine, and turns
/// each spine document's block elements into paragraphs via SwiftSoup.
struct EPUBParser: BookParser {
    /// Block-level elements that become paragraphs. Nested matches are
    /// dropped (a `<p>` inside a `<blockquote>` is covered by the
    /// blockquote) so text is never duplicated.
    static let blockTags: Set<String> = ["p", "h1", "h2", "h3", "h4", "h5", "h6", "li", "blockquote"]
    static let headingTags: Set<String> = ["h1", "h2", "h3", "h4", "h5", "h6"]

    func parse(url: URL) throws -> ParsedBook {
        let workDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("LullabyEPUB-\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: workDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: workDir) }

        do {
            try FileManager.default.unzipItem(at: url, to: workDir)
        } catch {
            throw ParseError.malformedEPUB("not a readable zip archive")
        }

        // Root of the unzipped payload — some archives nest everything in a
        // single top-level directory.
        let root = try Self.payloadRoot(in: workDir)

        if FileManager.default.fileExists(atPath: root.appendingPathComponent("META-INF/encryption.xml").path) {
            throw ParseError.malformedEPUB("DRM-protected")
        }

        let opfURL = try Self.opfURL(root: root)
        let opfDirectory = opfURL.deletingLastPathComponent()
        guard let opfData = try? Data(contentsOf: opfURL),
              let opfText = String(data: opfData, encoding: .utf8) ?? String(data: opfData, encoding: .isoLatin1) else {
            throw ParseError.malformedEPUB("unreadable package document")
        }
        let opf = try Self.parseXML(opfText, context: "package document")
        let elements = (try? opf.getAllElements().array()) ?? []

        // Manifest: id -> item
        struct ManifestItem {
            var id: String
            var href: String
            var mediaType: String
            var properties: String
        }
        var manifest: [String: ManifestItem] = [:]
        for element in elements where element.tagName().lowercased() == "item" {
            guard element.parent()?.tagName().lowercased() == "manifest" else { continue }
            let id = (try? element.attr("id")) ?? ""
            let href = (try? element.attr("href")) ?? ""
            guard !id.isEmpty, !href.isEmpty else { continue }
            manifest[id] = ManifestItem(id: id,
                                        href: href,
                                        mediaType: ((try? element.attr("media-type")) ?? "").lowercased(),
                                        properties: ((try? element.attr("properties")) ?? "").lowercased())
        }

        // Spine order
        var spine: [ManifestItem] = []
        for element in elements where element.tagName().lowercased() == "itemref" {
            let idref = (try? element.attr("idref")) ?? ""
            guard let item = manifest[idref] else { continue }
            let linear = ((try? element.attr("linear")) ?? "").lowercased()
            guard linear != "no" else { continue }
            spine.append(item)
        }
        guard !spine.isEmpty else { throw ParseError.malformedEPUB("empty spine") }

        // Metadata
        var title: String?
        var author: String?
        var coverMetaID: String?
        for element in elements {
            let tag = element.tagName().lowercased()
            if tag == "title" || tag.hasSuffix(":title") {
                if element.parent()?.tagName().lowercased().hasSuffix("metadata") == true,
                   title == nil {
                    title = ((try? element.text()) ?? "").collapsingWhitespace
                }
            } else if tag == "creator" || tag.hasSuffix(":creator") {
                if author == nil {
                    author = ((try? element.text()) ?? "").collapsingWhitespace
                }
            } else if tag == "meta" {
                let name = ((try? element.attr("name")) ?? "").lowercased()
                if name == "cover" {
                    coverMetaID = (try? element.attr("content")) ?? nil
                }
            }
        }

        // Content
        let builder = BookContentBuilder()
        for (index, item) in spine.enumerated() {
            guard let fileURL = Self.resolve(href: item.href, relativeTo: opfDirectory),
                  let data = try? Data(contentsOf: fileURL) else { continue }
            let html = String(data: data, encoding: .utf8)
                ?? String(data: data, encoding: .isoLatin1)
                ?? ""
            guard !html.isEmpty else { continue }
            let blocks = (try? Self.blocks(inXHTML: html)) ?? []
            guard !blocks.isEmpty else { continue }

            let chapterTitle = blocks.first(where: { $0.isHeading })?.text
                ?? "Chapter \(index + 1)"
            builder.beginChapter(title: chapterTitle)
            for block in blocks {
                builder.append(paragraph: block.text, isHeading: block.isHeading)
            }
            builder.closeChapter()
        }

        let content = builder.build()
        guard !content.isEmpty else { throw ParseError.noReadableText }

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

    // MARK: - Structure helpers

    struct Block {
        var text: String
        var isHeading: Bool
    }

    /// Block-level text of an XHTML document, in document order, with
    /// nested block matches removed so nothing is emitted twice.
    static func blocks(inXHTML html: String) throws -> [Block] {
        let document = try SwiftSoup.parse(html)
        let selector = blockTags.sorted().joined(separator: ", ")
        let matched = try document.select(selector).array()
        var results: [Block] = []
        for element in matched {
            if hasBlockAncestor(element) { continue }
            let text = ((try? element.text()) ?? "").collapsingWhitespace
            guard !text.isEmpty else { continue }
            results.append(Block(text: text, isHeading: headingTags.contains(element.tagName().lowercased())))
        }
        if results.isEmpty {
            // Degenerate documents (everything inside <div>s). Fall back to
            // the body text as a single paragraph.
            let bodyText = ((try? document.body()?.text()) ?? "")?.collapsingWhitespace ?? ""
            if !bodyText.isEmpty { results.append(Block(text: bodyText, isHeading: false)) }
        }
        return results
    }

    private static func hasBlockAncestor(_ element: Element) -> Bool {
        var parent = element.parent()
        while let current = parent {
            if blockTags.contains(current.tagName().lowercased()) { return true }
            parent = current.parent()
        }
        return false
    }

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
              let text = String(data: data, encoding: .utf8) else {
            throw ParseError.malformedEPUB("missing META-INF/container.xml")
        }
        let document = try parseXML(text, context: "container.xml")
        var fullPath: String?
        for element in ((try? document.getAllElements().array()) ?? [])
        where element.tagName().lowercased() == "rootfile" {
            let path = (try? element.attr("full-path")) ?? ""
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
