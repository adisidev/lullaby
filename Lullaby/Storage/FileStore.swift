import Foundation
import os

/// Where book files live.
///
/// Preferred location is the app's iCloud Drive container
/// (`.../Documents/Books/`) so files follow the SwiftData/CloudKit metadata
/// between devices. When no ubiquity container is available — no
/// entitlements (e.g. `CODE_SIGNING_ALLOWED=NO` verification builds), user
/// signed out of iCloud, or iCloud Drive disabled — everything falls back to
/// the local Documents directory with no behavioural difference beyond sync.
final class FileStore {
    static let shared = FileStore()

    static let ubiquityContainerIdentifier = "iCloud.zip.adi.lullaby"
    static let booksDirectoryName = "Books"

    private let logger = Logger(subsystem: "zip.adi.lullaby", category: "FileStore")
    private let lock = NSLock()
    private var cachedBooksDirectory: URL?
    private var resolvedUsingiCloud = false

    private init() {}

    enum StoreError: LocalizedError {
        case notDownloaded(String)
        case copyFailed(String)

        var errorDescription: String? {
            switch self {
            case .notDownloaded(let name):
                return "“\(name)” hasn't finished downloading from iCloud yet."
            case .copyFailed(let name):
                return "Couldn't copy “\(name)” into the library."
            }
        }
    }

    // MARK: - Locations

    /// Resolving the ubiquity container can block, so this is computed once
    /// and memoised. Call it off the main thread the first time when you can.
    @discardableResult
    func booksDirectory() -> URL {
        lock.lock()
        defer { lock.unlock() }
        if let cachedBooksDirectory { return cachedBooksDirectory }

        let fm = FileManager.default
        var base: URL?
        if let ubiquity = fm.url(forUbiquityContainerIdentifier: Self.ubiquityContainerIdentifier) {
            base = ubiquity.appendingPathComponent("Documents", isDirectory: true)
            resolvedUsingiCloud = true
            logger.info("Using iCloud Drive container for book files.")
        } else {
            base = try? fm.url(for: .documentDirectory, in: .userDomainMask, appropriateFor: nil, create: true)
            resolvedUsingiCloud = false
            logger.info("iCloud container unavailable — using local Documents for book files.")
        }
        let resolved = (base ?? fm.temporaryDirectory)
            .appendingPathComponent(Self.booksDirectoryName, isDirectory: true)
        try? fm.createDirectory(at: resolved, withIntermediateDirectories: true)
        cachedBooksDirectory = resolved
        return resolved
    }

    var isUsingiCloud: Bool {
        _ = booksDirectory()
        lock.lock()
        defer { lock.unlock() }
        return resolvedUsingiCloud
    }

    func url(forFileName fileName: String) -> URL {
        booksDirectory().appendingPathComponent(fileName)
    }

    // MARK: - Import

    /// Copies `source` into the books directory, returning the stored file
    /// name. Handles security-scoped URLs from the file importer.
    func importFile(from source: URL) throws -> String {
        let scoped = source.startAccessingSecurityScopedResource()
        defer { if scoped { source.stopAccessingSecurityScopedResource() } }

        let directory = booksDirectory()
        let fm = FileManager.default
        let name = uniqueFileName(for: source.lastPathComponent, in: directory)
        let destination = directory.appendingPathComponent(name)

        do {
            // Read-then-write rather than copyItem: the source may be a
            // ubiquitous item or a provider-backed URL.
            let data = try Data(contentsOf: source, options: [.mappedIfSafe])
            try data.write(to: destination, options: [.atomic])
        } catch {
            // Last resort: a straight copy.
            do {
                try fm.copyItem(at: source, to: destination)
            } catch {
                throw StoreError.copyFailed(source.lastPathComponent)
            }
        }
        return name
    }

    private func uniqueFileName(for proposed: String, in directory: URL) -> String {
        let fm = FileManager.default
        let base = (proposed as NSString).deletingPathExtension
        let ext = (proposed as NSString).pathExtension
        var candidate = proposed
        var counter = 2
        while fm.fileExists(atPath: directory.appendingPathComponent(candidate).path) {
            candidate = ext.isEmpty ? "\(base) \(counter)" : "\(base) \(counter).\(ext)"
            counter += 1
        }
        return candidate
    }

    func delete(fileName: String) {
        let url = self.url(forFileName: fileName)
        try? FileManager.default.removeItem(at: url)
    }

    func fileExists(fileName: String) -> Bool {
        FileManager.default.fileExists(atPath: url(forFileName: fileName).path)
    }

    // MARK: - iCloud download

    enum DownloadState {
        case ready
        case downloading
        case missing
    }

    /// Checks whether a stored book is present locally. If it's a ubiquitous
    /// placeholder, kicks off the download and reports `.downloading`.
    func downloadState(fileName: String) -> DownloadState {
        let url = self.url(forFileName: fileName)
        let fm = FileManager.default
        if fm.fileExists(atPath: url.path) { return .ready }

        // Not-yet-downloaded iCloud items appear as `.filename.icloud`.
        let placeholder = url.deletingLastPathComponent()
            .appendingPathComponent(".\(url.lastPathComponent).icloud")
        if fm.fileExists(atPath: placeholder.path) {
            try? fm.startDownloadingUbiquitousItem(at: url)
            return .downloading
        }

        // Ask the coordinator anyway — some providers hide the placeholder.
        if (try? url.resourceValues(forKeys: [.ubiquitousItemDownloadingStatusKey]))?
            .ubiquitousItemDownloadingStatus != nil {
            try? fm.startDownloadingUbiquitousItem(at: url)
            return .downloading
        }
        return .missing
    }

    /// Waits (with a timeout) for a ubiquitous file to become readable.
    func waitForDownload(fileName: String, timeout: TimeInterval = 60) async throws -> URL {
        let url = self.url(forFileName: fileName)
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            switch downloadState(fileName: fileName) {
            case .ready:
                return url
            case .missing:
                throw StoreError.notDownloaded(fileName)
            case .downloading:
                try? await Task.sleep(nanoseconds: 500_000_000)
            }
        }
        throw StoreError.notDownloaded(fileName)
    }
}
