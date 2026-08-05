import Foundation
import SwiftData

/// A book in the library.
///
/// CloudKit rules observed here: every stored property has a default value,
/// there is no `@Attribute(.unique)`, and the `folder` relationship is
/// optional with an explicit inverse declared on `Folder.books`.
@Model
final class Book {
    var id: UUID = UUID()
    var title: String = ""
    var author: String = ""
    /// File name inside the container's `Books/` directory.
    var fileName: String = ""
    /// `"pdf"` or `"epub"`.
    var format: String = "pdf"
    var addedAt: Date = Date()
    var lastReadAt: Date? = nil
    /// UTF-16 offset into the extracted `fullText`.
    var currentOffset: Int = 0
    /// UTF-16 length of the extracted `fullText`.
    var totalLength: Int = 0
    var totalWords: Int = 0
    /// Small JPEG (<= ~200 KB).
    var coverData: Data? = nil
    /// The reader's `m{a–z}` marks, as JSON `[String: Int]` (slot letter →
    /// UTF-16 offset). A `Data` blob rather than a dictionary attribute
    /// because CloudKit mirrors only scalars and `Data`; see `BookMarks`.
    var marksData: Data? = nil
    /// First time a word was actually *heard* from this book, as opposed to
    /// when it was imported. Stamped by `StatsRecorder` on its first flush with
    /// listening time in it, and what "books started" and the finish-in-a-day
    /// achievement are counted from (v1.4 §3). Optional and nil-defaulted, so
    /// it mirrors cleanly into the existing CloudKit record type.
    var firstListenedAt: Date? = nil
    /// Per-book voice and speed (v1.5 §G3): a technical manual wants a
    /// different voice and a slower pace than a novel, and having to reset both
    /// every time you switch books is the whole complaint. `nil` means "use the
    /// global default", which is what every book imported before this existed
    /// says. Optional and nil-defaulted, so CloudKit mirrors them into the
    /// existing record type without a migration.
    var preferredVoiceIdentifier: String? = nil
    var preferredSpeedMultiplier: Double? = nil
    var folder: Folder? = nil

    init(id: UUID = UUID(),
         title: String = "",
         author: String = "",
         fileName: String = "",
         format: String = "pdf",
         addedAt: Date = Date(),
         lastReadAt: Date? = nil,
         currentOffset: Int = 0,
         totalLength: Int = 0,
         totalWords: Int = 0,
         coverData: Data? = nil,
         marksData: Data? = nil,
         firstListenedAt: Date? = nil,
         preferredVoiceIdentifier: String? = nil,
         preferredSpeedMultiplier: Double? = nil,
         folder: Folder? = nil) {
        self.id = id
        self.title = title
        self.author = author
        self.fileName = fileName
        self.format = format
        self.addedAt = addedAt
        self.lastReadAt = lastReadAt
        self.currentOffset = currentOffset
        self.totalLength = totalLength
        self.totalWords = totalWords
        self.coverData = coverData
        self.marksData = marksData
        self.firstListenedAt = firstListenedAt
        self.preferredVoiceIdentifier = preferredVoiceIdentifier
        self.preferredSpeedMultiplier = preferredSpeedMultiplier
        self.folder = folder
    }
}

// MARK: - Marks

/// The 26 vim marks a book can carry, encoded for a CloudKit-safe `Data`
/// attribute. Kept out of `Book` itself so the round-trip is testable without
/// a model container.
enum BookMarks {
    /// Slot letters are single characters `a`–`z`; anything else is dropped on
    /// the way in, so a corrupt or hand-edited blob can't create a mark the
    /// reader has no key for.
    static func key(for letter: Character) -> String? {
        ReaderKeyCommands.isMarkLetter(letter) ? String(letter) : nil
    }

    static func decode(_ data: Data?) -> [String: Int] {
        guard let data, !data.isEmpty,
              let raw = try? JSONDecoder().decode([String: Int].self, from: data) else { return [:] }
        return raw.filter { key, offset in
            key.count == 1 && ReaderKeyCommands.isMarkLetter(Character(key)) && offset >= 0
        }
    }

    static func encode(_ marks: [String: Int]) -> Data? {
        let cleaned = marks.filter { key, offset in
            key.count == 1 && ReaderKeyCommands.isMarkLetter(Character(key)) && offset >= 0
        }
        guard !cleaned.isEmpty else { return nil }
        return try? JSONEncoder().encode(cleaned)
    }
}

extension Book {
    var marks: [String: Int] {
        get { BookMarks.decode(marksData) }
        set { marksData = BookMarks.encode(newValue) }
    }

    func offset(forMark letter: Character) -> Int? {
        guard let key = BookMarks.key(for: letter) else { return nil }
        return marks[key]
    }

    func setMark(_ letter: Character, offset: Int) {
        guard let key = BookMarks.key(for: letter), offset >= 0 else { return }
        var updated = marks
        updated[key] = offset
        marks = updated
    }

    func clearMark(_ letter: Character) {
        guard let key = BookMarks.key(for: letter) else { return }
        var updated = marks
        updated.removeValue(forKey: key)
        marks = updated
    }
}

extension Book {
    var bookFormat: BookFormat {
        BookFormat(rawValue: format) ?? .pdf
    }

    /// 0...1 fraction of the book already read, by character offset.
    var progress: Double {
        guard totalLength > 0 else { return 0 }
        return min(1, max(0, Double(currentOffset) / Double(totalLength)))
    }

    var progressPercent: Int {
        Int((progress * 100).rounded())
    }

    /// Word index roughly corresponding to `currentOffset`, using the
    /// (uniform) assumption that words are evenly spread through the text.
    /// The reader replaces this with the exact index once content is loaded;
    /// library cards only need it for the coarse "time left" figure.
    var approximateWordIndex: Int {
        guard totalLength > 0, totalWords > 0 else { return 0 }
        return min(totalWords, Int(progress * Double(totalWords)))
    }

    /// The speed this book is actually read at: its own if it has been given
    /// one, the global default otherwise (v1.5 §G3). Library cards price a book
    /// with it, so the figure on the card is the figure the reader will show.
    func speedMultiplier(default fallback: Double) -> Double {
        RateMapper.clampMultiplier(preferredSpeedMultiplier ?? fallback)
    }

    /// Uncalibrated estimate for library cards, at the book's own speed when it
    /// has one and the user's global speed otherwise.
    func estimatedSecondsRemaining(multiplier: Double) -> TimeInterval {
        let secondsPerWord = TimeRemainingEstimator.seedSecondsPerWord(multiplier: speedMultiplier(default: multiplier))
        return Double(max(0, totalWords - approximateWordIndex)) * secondsPerWord
    }

    var displayTitle: String {
        title.isBlank ? "Untitled" : title
    }
}

extension Array where Element == Book {
    /// The library's one sort order — most recently read first, falling back
    /// to when the book was imported, then by title. Used by the grid and by
    /// the folder card's mini-grid so the four covers on a folder are the four
    /// books at the top of that folder.
    var byRecency: [Book] {
        sorted { lhs, rhs in
            let left = lhs.lastReadAt ?? lhs.addedAt
            let right = rhs.lastReadAt ?? rhs.addedAt
            if left == right { return lhs.displayTitle < rhs.displayTitle }
            return left > right
        }
    }
}
