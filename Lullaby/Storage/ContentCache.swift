import Foundation
import os

/// Extracted book text, cached as JSON in Application Support keyed by book
/// UUID. Deliberately **local only** (not synced): it is cheap to regenerate
/// by re-parsing the source file, so a book that arrives on a second device
/// simply re-parses on first open.
enum ContentCache {
    private static let logger = Logger(subsystem: "zip.adi.lullaby", category: "ContentCache")

    static var directory: URL {
        let fm = FileManager.default
        let base = (try? fm.url(for: .applicationSupportDirectory,
                                in: .userDomainMask,
                                appropriateFor: nil,
                                create: true)) ?? fm.temporaryDirectory
        let url = base.appendingPathComponent("Lullaby/Content", isDirectory: true)
        try? fm.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    static func url(for id: UUID) -> URL {
        directory.appendingPathComponent("\(id.uuidString).json")
    }

    static func load(id: UUID) -> BookContent? {
        let url = self.url(for: id)
        guard let data = try? Data(contentsOf: url) else { return nil }
        do {
            return try JSONDecoder().decode(BookContent.self, from: data)
        } catch {
            logger.error("Discarding unreadable content cache for \(id.uuidString, privacy: .public)")
            try? FileManager.default.removeItem(at: url)
            return nil
        }
    }

    @discardableResult
    static func save(_ content: BookContent, id: UUID) -> Bool {
        do {
            let data = try JSONEncoder().encode(content)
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
}
