import Foundation
import Observation
import os
import SwiftData
import SwiftUI

/// Copies picked/dropped files into `FileStore`, parses them off the main
/// actor, and inserts `Book` rows. A failure on one file never aborts the
/// rest of the batch — every failure is collected and surfaced afterwards.
///
/// Everything expensive (the copy, the parse, the cache encode) happens in a
/// detached task; the main actor is only re-entered to move the progress
/// banner along and to insert the row.
@MainActor
@Observable
final class ImportController {
    struct Failure: Identifiable, Hashable {
        let id = UUID()
        var fileName: String
        var message: String
    }

    private static let logger = Logger(subsystem: "zip.adi.lullaby", category: "Import")

    private(set) var isImporting = false
    private(set) var progressText: String = ""
    /// Shown briefly under the grid when a batch ends: how many books came in,
    /// how many were already there, how many files weren't books at all.
    private(set) var summaryText: String?
    var failures: [Failure] = []
    var showFailures = false

    /// Files waiting for the running batch. A second drop while an import is
    /// in flight extends that batch instead of starting a rival one — two
    /// concurrent runs used to trample each other's counters and messages.
    private struct QueuedFile {
        var url: URL
        var folder: Folder?
    }
    private var queue: [QueuedFile] = []
    private var summaryTask: Task<Void, Never>?

    private enum Outcome {
        case imported
        case duplicate(String)
    }

    func importFiles(_ urls: [URL], into folder: Folder?, context: ModelContext) async {
        guard !urls.isEmpty else { return }
        queue.append(contentsOf: urls.map { QueuedFile(url: $0, folder: folder) })

        // Already draining the queue: the running call will pick these up.
        guard !isImporting else { return }

        isImporting = true
        failures = []
        summaryTask?.cancel()
        summaryText = nil
        var imported = 0
        var duplicates = 0
        var skipped = 0
        var processed = 0
        defer {
            isImporting = false
            progressText = ""
            showFailures = !failures.isEmpty
            announce(imported: imported, duplicates: duplicates, skipped: skipped)
        }

        while !queue.isEmpty {
            let next = queue.removeFirst()
            processed += 1
            // The total grows if more files arrive mid-batch, which is honest:
            // "3 of 7" is what is actually left to do.
            progressText = "Importing \(processed) of \(processed + queue.count) — \(next.url.lastPathComponent)"
            do {
                switch try await importOne(next.url, into: next.folder, context: context) {
                case .imported: imported += 1
                case .duplicate: duplicates += 1
                }
            } catch ParseError.unsupportedFormat(_) {
                // Dropping a folder full of mixed files is normal; a modal
                // alert per stray .txt is not. Counted in the summary instead.
                Self.logger.info("Skipping \(next.url.lastPathComponent, privacy: .public): not a supported book format")
                skipped += 1
            } catch {
                Self.logger.error("Import of \(next.url.lastPathComponent, privacy: .public) failed: \(error.localizedDescription, privacy: .public)")
                failures.append(Failure(fileName: next.url.lastPathComponent,
                                        message: error.localizedDescription))
            }
        }
        do {
            try context.save()
        } catch {
            Self.logger.error("Couldn't save the library after import: \(error.localizedDescription, privacy: .public)")
            failures.append(Failure(fileName: "Library",
                                    message: "The imported books couldn't be saved: \(error.localizedDescription)"))
        }
    }

    private func importOne(_ url: URL, into folder: Folder?, context: ModelContext) async throws -> Outcome {
        guard let format = BookFormat.from(url: url) else {
            throw ParseError.unsupportedFormat(url.pathExtension)
        }

        // Importing the same file twice must not produce two library rows (and
        // two copies on disk). Identity is the picked file's name plus its byte
        // size, checked before anything is copied.
        let probe = FileStore.shared.probe(source: url)
        if let existing = Self.existingBook(name: probe.name, size: probe.size, context: context) {
            Self.logger.info("\(probe.name, privacy: .public) is already in the library; reusing it")
            if !FileStore.shared.fileExists(fileName: existing.fileName) {
                // The row survived but the file didn't: put it back under the
                // name the row already points at, and drop the cached text —
                // nothing guarantees the replacement has the same contents.
                let storedName = existing.fileName
                try await Task.detached(priority: .userInitiated) {
                    try FileStore.shared.replaceFile(named: storedName, from: url)
                }.value
                ContentCache.remove(id: existing.id)
                // Different contents, so every second ever measured against the
                // old text is measured against a book that is gone.
                DurationCache.remove(id: existing.id)
            }
            if let folder { existing.folder = folder }
            return .duplicate(existing.displayTitle)
        }

        let id = UUID()
        let stored = try await store(url: url, format: format, id: id)
        let book = Book(id: id,
                        title: stored.title ?? url.deletingPathExtension().lastPathComponent,
                        author: stored.author ?? "",
                        fileName: stored.fileName,
                        format: format.rawValue,
                        addedAt: Date(),
                        currentOffset: 0,
                        totalLength: stored.utf16Length,
                        totalWords: stored.words,
                        coverData: stored.coverData,
                        folder: folder)
        context.insert(book)
        return .imported
    }

    // MARK: - Off the main actor

    /// What the background half of an import hands back: everything the `Book`
    /// row needs, and nothing that belongs to SwiftData.
    private struct StoredBook: Sendable {
        var fileName: String
        var title: String?
        var author: String?
        var coverData: Data?
        var utf16Length: Int
        var words: Int
    }

    /// Copy + parse + word count + cache encode, all off the main actor: on a
    /// large PDF this is seconds of work and it used to freeze the window.
    ///
    /// OCR of an image-only PDF happens here too, and it is slow enough
    /// (seconds per hundred pages) that it needs to say so: the parser reports
    /// each page as it recognises it, from the detached task, and the handler
    /// hops back to the main actor to update `progressText`.
    private func store(url: URL, format: BookFormat, id: UUID) async throws -> StoredBook {
        try await Task.detached(priority: .userInitiated) { [weak self] in
            // The copy needs the security scope the picker granted, which is
            // process-wide, so it is safe to take here.
            let fileName = try FileStore.shared.importFile(from: url)
            do {
                let storedURL = FileStore.shared.url(forFileName: fileName)
                let parsed = try BookParsers.parse(url: storedURL, format: format) { page, pageCount in
                    Task { @MainActor in
                        self?.progressText = OCRExtractor.progressMessage(page: page, of: pageCount)
                    }
                }
                if !ContentCache.save(parsed.content, id: id) {
                    // Not fatal: the reader re-parses when the cache is missing.
                    Self.logger.error("Couldn't cache content for \(fileName, privacy: .public)")
                }
                return StoredBook(fileName: fileName,
                                  title: parsed.title,
                                  author: parsed.author,
                                  coverData: parsed.coverData,
                                  utf16Length: parsed.content.utf16Length,
                                  words: Tokenization.words(in: parsed.content.fullText).count)
            } catch {
                // Don't leave an orphan file behind for a book we never created.
                FileStore.shared.delete(fileName: fileName)
                throw error
            }
        }.value
    }

    // MARK: - Feedback

    /// "Imported 2 books · 1 already in your library · 3 files skipped
    /// (unsupported type)", for a few seconds.
    private func announce(imported: Int, duplicates: Int, skipped: Int) {
        var parts: [String] = []
        if imported > 0 { parts.append("Imported \(imported) book\(imported == 1 ? "" : "s")") }
        if duplicates > 0 { parts.append("\(duplicates) already in your library") }
        if skipped > 0 { parts.append("\(skipped) file\(skipped == 1 ? "" : "s") skipped (unsupported type)") }
        guard !parts.isEmpty else { return }
        let text = parts.joined(separator: " · ")
        summaryText = text
        summaryTask?.cancel()
        summaryTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 5_000_000_000)
            guard !Task.isCancelled else { return }
            guard self?.summaryText == text else { return }
            self?.summaryText = nil
        }
    }

    // MARK: - Duplicate detection

    /// The book already representing the picked file, if there is one.
    ///
    /// The stored file name may have been uniquified on a previous import
    /// ("Book 2.pdf"), so the comparison accepts that family of names, and the
    /// byte size has to match exactly. Without a readable source size the check
    /// is skipped entirely — better a duplicate than a wrong merge.
    private static func existingBook(name: String, size: Int?, context: ModelContext) -> Book? {
        guard let size, !name.isEmpty else { return nil }
        guard let books = try? context.fetch(FetchDescriptor<Book>()) else {
            logger.error("Couldn't read the library to check for duplicates")
            return nil
        }
        if let match = books.first(where: { book in
            isSameFileFamily(stored: book.fileName, picked: name)
                && FileStore.shared.fileSize(fileName: book.fileName) == size
        }) {
            return match
        }
        // A row whose file has gone missing has no size to compare, so it can
        // only be matched on an exact name. Re-attaching the picked file to it
        // is better than a second row: the old one holds the reading position.
        return books.first { book in
            book.fileName == name && !FileStore.shared.fileExists(fileName: book.fileName)
        }
    }

    /// True for `"Book.pdf"` vs `"Book.pdf"` and for `"Book 2.pdf"` vs
    /// `"Book.pdf"` — the shapes `FileStore.uniqueFileName(for:in:)` produces.
    nonisolated static func isSameFileFamily(stored: String, picked: String) -> Bool {
        if stored == picked { return true }
        let storedExt = (stored as NSString).pathExtension.lowercased()
        let pickedExt = (picked as NSString).pathExtension.lowercased()
        guard storedExt == pickedExt else { return false }
        let storedBase = (stored as NSString).deletingPathExtension
        let pickedBase = (picked as NSString).deletingPathExtension
        guard storedBase.hasPrefix(pickedBase + " ") else { return false }
        let suffix = storedBase.dropFirst(pickedBase.count + 1)
        return !suffix.isEmpty && suffix.allSatisfy(\.isNumber)
    }

    // MARK: - Deletion

    func delete(_ book: Book, context: ModelContext) {
        ContentCache.remove(id: book.id)
        DurationCache.remove(id: book.id)
        FileStore.shared.delete(fileName: book.fileName)
        context.delete(book)
        do {
            try context.save()
        } catch {
            Self.logger.error("Couldn't save the library after deleting a book: \(error.localizedDescription, privacy: .public)")
        }
    }
}
