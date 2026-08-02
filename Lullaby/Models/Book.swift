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
        self.folder = folder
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

    /// Uncalibrated estimate for library cards, at the user's global speed.
    func estimatedSecondsRemaining(multiplier: Double) -> TimeInterval {
        let secondsPerWord = TimeRemainingEstimator.seedSecondsPerWord(multiplier: multiplier)
        return Double(max(0, totalWords - approximateWordIndex)) * secondsPerWord
    }

    var displayTitle: String {
        title.isBlank ? "Untitled" : title
    }
}
