import Foundation
import os

/// One (voice, speed) combination's measured durations for a book.
///
/// `segmentSeconds` is the whole point: a `nil` entry is a segment that has not
/// been rendered yet, a value is **exact** audio seconds. Nothing here is ever
/// scaled between voices or speeds — a Premium voice at 240 wpm and a compact
/// one at 240 wpm share nothing but the text.
struct BookDurationEntry: Codable, Equatable {
    /// `VoiceCalibrationTable.key(for:)` — the voice identifier, or the
    /// "system default" sentinel, so "no voice chosen" is a stable key too.
    var voice: String
    /// Words per minute rounded to 5 (the speed slider's own step).
    var rateBucket: Int
    /// Exact seconds per segment; `nil` where the segment is still unrendered.
    var segmentSeconds: [Double?]
    /// Seconds per word from the scattered sample (spec F1). Uncushioned: the
    /// cushion is applied where the figure is *used*, so the stored number
    /// stays a measurement.
    var sampledSecondsPerWord: Double?

    init(voice: String,
         rateBucket: Int,
         segmentCount: Int,
         sampledSecondsPerWord: Double? = nil) {
        self.voice = voice
        self.rateBucket = rateBucket
        self.segmentSeconds = Array(repeating: nil, count: max(0, segmentCount))
        self.sampledSecondsPerWord = sampledSecondsPerWord
    }

    var renderedSegmentCount: Int { segmentSeconds.reduce(0) { $0 + ($1 == nil ? 0 : 1) } }

    var isComplete: Bool { !segmentSeconds.isEmpty && renderedSegmentCount == segmentSeconds.count }

    func matches(voice: String, rateBucket: Int) -> Bool {
        self.voice == voice && self.rateBucket == rateBucket
    }
}

/// Everything cached for one book: several `(voice, rate)` entries, plus the
/// fingerprint of the parse they were measured against.
///
/// The fingerprint is what makes the file safe to keep. A re-parse that changes
/// the text (a new `ContentCache.version`, an OCR pass that finally found the
/// text layer) moves every offset in the book, so every second measured against
/// the old text is worthless — and silently serving it would be exactly the
/// drifting number this whole feature exists to remove.
struct BookDurationTable: Codable, Equatable {
    /// Bumped when the *shape* of the file changes. Independent of
    /// `ContentCache.version`, which is recorded separately below.
    static let version = 1
    /// A whole voice catalogue browsed at a dozen speeds would otherwise grow
    /// this file without bound.
    static let maxEntries = 24

    var version: Int
    /// `ContentCache.version` the measurements were taken against.
    var contentVersion: Int
    /// UTF-16 length of `fullText` — a cheap, exact fingerprint of the parse.
    var contentLength: Int
    /// How many segments the book divided into. A different count means a
    /// different segmentation, so the per-segment array no longer lines up.
    var segmentCount: Int
    var entries: [BookDurationEntry]

    init(contentVersion: Int, contentLength: Int, segmentCount: Int, entries: [BookDurationEntry] = []) {
        self.version = Self.version
        self.contentVersion = contentVersion
        self.contentLength = contentLength
        self.segmentCount = segmentCount
        self.entries = entries
    }

    /// True when this file may be believed for the parse described.
    func isValid(contentVersion: Int, contentLength: Int, segmentCount: Int) -> Bool {
        version == Self.version
            && self.contentVersion == contentVersion
            && self.contentLength == contentLength
            && self.segmentCount == segmentCount
            && entries.allSatisfy { $0.segmentSeconds.count == segmentCount }
    }

    func entry(voice: String, rateBucket: Int) -> BookDurationEntry? {
        entries.first { $0.matches(voice: voice, rateBucket: rateBucket) }
    }

    /// The nearest entry for the *same voice* at a different speed, preferring
    /// the one with the most exact data and then the closest rate. This is what
    /// a speed change is re-priced from (spec F4) — never another voice's.
    func nearestEntry(voice: String, excludingRateBucket bucket: Int) -> BookDurationEntry? {
        entries
            .filter { $0.voice == voice && $0.rateBucket != bucket }
            .filter { $0.renderedSegmentCount > 0 || $0.sampledSecondsPerWord != nil }
            .min { lhs, rhs in
                if lhs.isComplete != rhs.isComplete { return lhs.isComplete }
                return abs(lhs.rateBucket - bucket) < abs(rhs.rateBucket - bucket)
            }
    }

    mutating func upsert(_ entry: BookDurationEntry) {
        if let index = entries.firstIndex(where: { $0.matches(voice: entry.voice, rateBucket: entry.rateBucket) }) {
            entries[index] = entry
        } else {
            if entries.count >= Self.maxEntries, let victim = evictionCandidate() {
                entries.remove(at: victim)
            }
            entries.append(entry)
        }
    }

    /// Evict the least-measured entry: it is both the least valuable and the
    /// cheapest to earn back.
    private func evictionCandidate() -> Int? {
        entries.indices.min { entries[$0].renderedSegmentCount < entries[$1].renderedSegmentCount }
    }
}

/// Where `BookDurationTable`s live: one small JSON per book, in a directory
/// beside the extracted-text cache and swept the same way.
///
/// Deliberately local-only, for the same reason `ContentCache` is: how long a
/// voice takes to say a sentence is a property of *this* machine's installed
/// voices, and a book synced to a second device re-measures in a few minutes of
/// background CPU.
enum DurationCache {
    private static let logger = Logger(subsystem: "zip.adi.lullaby", category: "DurationCache")

    static var directory: URL {
        let fm = FileManager.default
        let base = (try? fm.url(for: .applicationSupportDirectory,
                                in: .userDomainMask,
                                appropriateFor: nil,
                                create: true)) ?? fm.temporaryDirectory
        let url = base.appendingPathComponent("Lullaby/Durations", isDirectory: true)
        do {
            try fm.createDirectory(at: url, withIntermediateDirectories: true)
        } catch {
            logger.error("Couldn't create the duration cache directory: \(error.localizedDescription, privacy: .public)")
        }
        return url
    }

    static func url(for id: UUID, in directory: URL? = nil) -> URL {
        (directory ?? self.directory).appendingPathComponent("\(id.uuidString).json")
    }

    static func load(id: UUID, in directory: URL? = nil) -> BookDurationTable? {
        let url = self.url(for: id, in: directory)
        guard let data = try? Data(contentsOf: url) else { return nil }
        do {
            return try JSONDecoder().decode(BookDurationTable.self, from: data)
        } catch {
            logger.info("Discarding an unreadable duration cache for \(id.uuidString, privacy: .public)")
            try? FileManager.default.removeItem(at: url)
            return nil
        }
    }

    @discardableResult
    static func save(_ table: BookDurationTable, id: UUID, in directory: URL? = nil) -> Bool {
        do {
            let data = try JSONEncoder().encode(table)
            try data.write(to: url(for: id, in: directory), options: [.atomic])
            return true
        } catch {
            logger.error("Failed to cache durations for \(id.uuidString, privacy: .public): \(error.localizedDescription, privacy: .public)")
            return false
        }
    }

    static func remove(id: UUID, in directory: URL? = nil) {
        try? FileManager.default.removeItem(at: url(for: id, in: directory))
    }

    /// Same contract as `ContentCache.sweep`: delete the files whose book is
    /// gone, spare anything written in the last few minutes, and leave files
    /// that aren't book caches alone.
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
            guard let id = UUID(uuidString: name), !live.contains(id) else { continue }
            let modified = (try? file.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate
            if let modified, modified > cutoff { continue }
            do {
                try fm.removeItem(at: file)
                removed += 1
            } catch {
                logger.error("Couldn't sweep the duration cache for \(name, privacy: .public): \(error.localizedDescription, privacy: .public)")
            }
        }
        if removed > 0 {
            logger.info("Swept \(removed) orphaned duration cache file(s).")
        }
        return removed
    }
}
