import Foundation
import Observation
import SwiftData
import SwiftUI

/// Copies picked/dropped files into `FileStore`, parses them off the main
/// actor, and inserts `Book` rows. A failure on one file never aborts the
/// rest of the batch — every failure is collected and surfaced afterwards.
@MainActor
@Observable
final class ImportController {
    struct Failure: Identifiable, Hashable {
        let id = UUID()
        var fileName: String
        var message: String
    }

    private(set) var isImporting = false
    private(set) var progressText: String = ""
    var failures: [Failure] = []
    var showFailures = false

    func importFiles(_ urls: [URL], into folder: Folder?, context: ModelContext) async {
        guard !urls.isEmpty else { return }
        isImporting = true
        failures = []
        defer {
            isImporting = false
            progressText = ""
            showFailures = !failures.isEmpty
        }

        for (index, url) in urls.enumerated() {
            progressText = "Importing \(index + 1) of \(urls.count) — \(url.lastPathComponent)"
            do {
                try await importOne(url, into: folder, context: context)
            } catch {
                failures.append(Failure(fileName: url.lastPathComponent,
                                        message: error.localizedDescription))
            }
        }
        try? context.save()
    }

    private func importOne(_ url: URL, into folder: Folder?, context: ModelContext) async throws {
        guard let format = BookFormat.from(url: url) else {
            throw ParseError.unsupportedFormat(url.pathExtension)
        }

        // Copy first (needs the security scope that the picker granted).
        let fileName = try FileStore.shared.importFile(from: url)
        let storedURL = FileStore.shared.url(forFileName: fileName)

        do {
            let parsed = try await Self.parse(url: storedURL, format: format)
            let id = UUID()
            let book = Book(id: id,
                            title: parsed.title ?? url.deletingPathExtension().lastPathComponent,
                            author: parsed.author ?? "",
                            fileName: fileName,
                            format: format.rawValue,
                            addedAt: Date(),
                            currentOffset: 0,
                            totalLength: parsed.content.utf16Length,
                            totalWords: Tokenization.words(in: parsed.content.fullText).count,
                            coverData: parsed.coverData,
                            folder: folder)
            ContentCache.save(parsed.content, id: id)
            context.insert(book)
        } catch {
            // Don't leave an orphan file behind for a book we never created.
            FileStore.shared.delete(fileName: fileName)
            throw error
        }
    }

    /// Parsing is CPU-heavy; keep it off the main actor.
    private static func parse(url: URL, format: BookFormat) async throws -> ParsedBook {
        try await Task.detached(priority: .userInitiated) {
            try BookParsers.parse(url: url, format: format)
        }.value
    }

    // MARK: - Deletion

    func delete(_ book: Book, context: ModelContext) {
        ContentCache.remove(id: book.id)
        FileStore.shared.delete(fileName: book.fileName)
        context.delete(book)
        try? context.save()
    }
}
