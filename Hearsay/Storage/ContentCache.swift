import Foundation
import os

/// Extracted book text, cached as JSON in Application Support keyed by book
/// UUID. Deliberately **local only** (not synced): it is cheap to regenerate
/// by re-parsing the source file, so a book that arrives on a second device
/// simply re-parses on first open.
enum ContentCache {
    private static let logger = Logger(subsystem: "zip.adi.hearsay", category: "ContentCache")

    /// Bumped whenever the shape or the *content* of a parse changes, so
    /// caches written by an older build are discarded and re-parsed rather
    /// than silently serving stale text.
    ///
    /// - 1: v1.0.
    /// - 2: v1.1 — `BookContent.pdfMap`, plus header/footer/page-number
    ///   stripping, which changes the text of every previously cached PDF.
    /// - 3: v1.2 — dot leaders ("Contents ..... 12") are collapsed, which
    ///   again changes the text of any PDF with a table of contents.
    /// - 4: v1.2 — image-only PDFs are OCR'd instead of rejected, adding
    ///   `BookContent.ocrGeometry`; a cache written before this holds either no
    ///   text at all for such a book or text with no word geometry to draw.
    /// - 5: v1.5 — the EPUB parser now keeps text outside the nine block tags
    ///   it used to whitelist, drops ruby/footnote markers, and takes its
    ///   chapters from the nav/NCX table of contents. Every cached EPUB is
    ///   both shorter (markers) and longer (recovered text) than it was, and
    ///   its chapter offsets moved.
    /// - 6: v1.6 — `<br/>` becomes a line rather than a space, MathML is
    ///   spoken or dropped instead of walked as prose, SVG text is read, and
    ///   paragraphs carry `StyleRun`s. The text of a cached EPUB changed and
    ///   its styles are missing entirely.
    static let version = 6

    private struct Envelope: Codable {
        var version: Int
        var content: BookContent
    }

    static var directory: URL {
        let fm = FileManager.default
        let base = (try? fm.url(for: .applicationSupportDirectory,
                                in: .userDomainMask,
                                appropriateFor: nil,
                                create: true)) ?? fm.temporaryDirectory
        let url = base.appendingPathComponent("Hearsay/Content", isDirectory: true)
        do {
            try fm.createDirectory(at: url, withIntermediateDirectories: true)
        } catch {
            // Not fatal — every `save` below reports its own failure and the
            // reader simply re-parses — but it explains a book that never
            // stops re-extracting.
            logger.error("Couldn't create the content cache directory: \(error.localizedDescription, privacy: .public)")
        }
        return url
    }

    static func url(for id: UUID) -> URL {
        directory.appendingPathComponent("\(id.uuidString).json")
    }

    static func load(id: UUID) -> BookContent? {
        let url = self.url(for: id)
        guard let data = try? Data(contentsOf: url) else { return nil }
        do {
            let envelope = try JSONDecoder().decode(Envelope.self, from: data)
            guard envelope.version == version else {
                logger.info("Discarding v\(envelope.version) content cache for \(id.uuidString, privacy: .public)")
                try? FileManager.default.removeItem(at: url)
                return nil
            }
            return envelope.content
        } catch {
            // Also the path taken by pre-v1.1 caches, which were bare
            // `BookContent` JSON with no envelope at all.
            logger.error("Discarding unreadable content cache for \(id.uuidString, privacy: .public)")
            try? FileManager.default.removeItem(at: url)
            return nil
        }
    }

    @discardableResult
    static func save(_ content: BookContent, id: UUID) -> Bool {
        do {
            let data = try JSONEncoder().encode(Envelope(version: version, content: content))
            try data.write(to: url(for: id), options: [.atomic])
            return true
        } catch {
            logger.error("Failed to cache content for \(id.uuidString, privacy: .public): \(error.localizedDescription, privacy: .public)")
            return false
        }
    }

    static func remove(id: UUID) {
        try? FileManager.default.removeItem(at: url(for: id))
    }

    /// Deletes cache files whose book is gone — typically deleted on another
    /// device, where nothing local ever ran `remove(id:)`.
    ///
    /// One directory listing, called from the library's `.task`. Files written
    /// in the last few minutes are spared: an import may have cached a book
    /// whose row hasn't reached the caller's fetch yet, and re-parsing a large
    /// PDF is far more expensive than keeping a stale JSON file for one more
    /// launch.
    @discardableResult
    static func sweep(keeping live: Set<UUID>,
                      in directory: URL? = nil,
                      grace: TimeInterval = 300) -> Int {
        let directory = directory ?? self.directory
        let fm = FileManager.default
        guard let files = try? fm.contentsOfDirectory(at: directory,
                                                      includingPropertiesForKeys: [.contentModificationDateKey],
                                                      options: [.skipsHiddenFiles]) else { return 0 }
        let cutoff = Date().addingTimeInterval(-grace)
        var removed = 0
        for file in files where file.pathExtension.lowercased() == "json" {
            let name = file.deletingPathExtension().lastPathComponent
            guard let id = UUID(uuidString: name) else { continue }
            guard !live.contains(id) else { continue }
            let modified = (try? file.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate
            if let modified, modified > cutoff { continue }
            do {
                try fm.removeItem(at: file)
                removed += 1
            } catch {
                logger.error("Couldn't sweep the content cache for \(name, privacy: .public): \(error.localizedDescription, privacy: .public)")
            }
        }
        if removed > 0 {
            logger.info("Swept \(removed) orphaned content cache file(s).")
        }
        return removed
    }
}
