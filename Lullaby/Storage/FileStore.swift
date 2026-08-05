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

    enum StoreError: LocalizedError, Equatable {
        case notDownloaded(String)
        case downloadTimedOut(String)
        case copyFailed(String)

        var errorDescription: String? {
            switch self {
            case .notDownloaded(let name):
                // With iCloud off there is nothing to download *from*, and
                // blaming iCloud sends the user looking in the wrong place.
                guard FileStore.shared.isUsingiCloud else {
                    return "“\(name)” is missing from local storage."
                }
                return "“\(name)” hasn't finished downloading from iCloud yet."
            case .downloadTimedOut(let name):
                return "“\(name)” is still downloading from iCloud. Check your connection and try again in a moment."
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
        var localBase: URL?
        do {
            localBase = try fm.url(for: .documentDirectory, in: .userDomainMask, appropriateFor: nil, create: true)
        } catch {
            // Falls through to the temporary directory below, which at
            // least keeps the app usable for the session.
            logger.error("No Documents directory (\(error.localizedDescription, privacy: .public)) — book files may not persist.")
        }
        if let ubiquity = fm.url(forUbiquityContainerIdentifier: Self.ubiquityContainerIdentifier) {
            base = ubiquity.appendingPathComponent("Documents", isDirectory: true)
            resolvedUsingiCloud = true
            logger.info("Using iCloud Drive container for book files.")
        } else {
            base = localBase
            resolvedUsingiCloud = false
            logger.info("iCloud container unavailable — using local Documents for book files.")
        }
        let resolved = (base ?? fm.temporaryDirectory)
            .appendingPathComponent(Self.booksDirectoryName, isDirectory: true)
        do {
            try fm.createDirectory(at: resolved, withIntermediateDirectories: true)
        } catch {
            logger.error("Couldn't create the books directory at \(resolved.path, privacy: .public): \(error.localizedDescription, privacy: .public)")
        }

        // iCloud coming or going between launches used to strand every file
        // that was written under the *other* root: the directory silently
        // flips and each book reports its file as missing. Move them across
        // once, on the first resolution of the session.
        //
        // Only local -> iCloud is possible. The other direction has no source
        // to read: when the container is gone (signed out, iCloud Drive off)
        // `url(forUbiquityContainerIdentifier:)` returns nil and the files in
        // it are unreachable until it comes back — at which point this same
        // migration is not needed, because that *is* the current root.
        if resolvedUsingiCloud, let localBase {
            let stranded = localBase.appendingPathComponent(Self.booksDirectoryName, isDirectory: true)
            if stranded.standardizedFileURL != resolved.standardizedFileURL {
                let moved = Self.migrate(from: stranded, to: resolved, logger: logger)
                if moved > 0 {
                    logger.info("Moved \(moved) book file(s) from local storage into the iCloud container.")
                }
            }
        }

        cachedBooksDirectory = resolved
        return resolved
    }

    /// Moves every file in `source` that `destination` doesn't already have.
    /// Best effort and per-file: one failure never stops the rest, and a
    /// name that already exists on the far side is left alone rather than
    /// overwritten. Returns how many files moved.
    ///
    /// Cheap when there is nothing to do — one directory listing, which fails
    /// immediately if `source` doesn't exist.
    @discardableResult
    static func migrate(from source: URL, to destination: URL, logger: Logger? = nil) -> Int {
        let fm = FileManager.default
        guard let names = try? fm.contentsOfDirectory(atPath: source.path), !names.isEmpty else { return 0 }
        var moved = 0
        for name in names where !name.hasPrefix(".") {
            let from = source.appendingPathComponent(name)
            var isDirectory: ObjCBool = false
            guard fm.fileExists(atPath: from.path, isDirectory: &isDirectory), !isDirectory.boolValue else { continue }
            let to = destination.appendingPathComponent(name)
            guard !storedItemExists(name: name, in: destination) else { continue }
            do {
                try fm.moveItem(at: from, to: to)
                moved += 1
            } catch {
                logger?.error("Couldn't move “\(name, privacy: .public)” into the current books directory: \(error.localizedDescription, privacy: .public)")
            }
        }
        return moved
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
        let directory = booksDirectory()
        let name = Self.uniqueFileName(for: source.lastPathComponent, in: directory)
        try copy(source: source, to: directory.appendingPathComponent(name))
        return name
    }

    /// Re-copies a picked file over an existing stored name. Used when a book
    /// row outlived its file (the row is the thing worth keeping: it carries
    /// the reading position).
    func replaceFile(named fileName: String, from source: URL) throws {
        try copy(source: source, to: url(forFileName: fileName))
    }

    private func copy(source: URL, to destination: URL) throws {
        let scoped = source.startAccessingSecurityScopedResource()
        defer { if scoped { source.stopAccessingSecurityScopedResource() } }

        do {
            // Read-then-write rather than copyItem: the source may be a
            // ubiquitous item or a provider-backed URL.
            let data = try Data(contentsOf: source, options: [.mappedIfSafe])
            try data.write(to: destination, options: [.atomic])
        } catch {
            logger.error("Couldn't read “\(source.lastPathComponent, privacy: .public)” directly: \(error.localizedDescription, privacy: .public)")
            // Last resort: a straight copy.
            do {
                // `copyItem` refuses to overwrite; the destination usually
                // isn't there at all, so a failure here is not interesting.
                try? FileManager.default.removeItem(at: destination)
                try FileManager.default.copyItem(at: source, to: destination)
            } catch {
                logger.error("Couldn't copy “\(source.lastPathComponent, privacy: .public)” into the library: \(error.localizedDescription, privacy: .public)")
                throw StoreError.copyFailed(source.lastPathComponent)
            }
        }
    }

    /// A free name in `directory`, never one already taken. "Taken" includes
    /// the `.name.icloud` placeholder of a file that exists in iCloud but
    /// hasn't been downloaded here — importing over one of those used to
    /// destroy another book's file.
    static func uniqueFileName(for proposed: String, in directory: URL) -> String {
        let base = (proposed as NSString).deletingPathExtension
        let ext = (proposed as NSString).pathExtension
        var candidate = proposed
        var counter = 2
        while storedItemExists(name: candidate, in: directory) {
            candidate = ext.isEmpty ? "\(base) \(counter)" : "\(base) \(counter).\(ext)"
            counter += 1
            if counter > 1000 {
                // Pathological; a uuid always terminates.
                let unique = UUID().uuidString.prefix(8)
                return ext.isEmpty ? "\(base) \(unique)" : "\(base) \(unique).\(ext)"
            }
        }
        return candidate
    }

    /// The not-yet-downloaded form of a ubiquitous file: `Books/.Book.pdf.icloud`.
    static func placeholderURL(for name: String, in directory: URL) -> URL {
        directory.appendingPathComponent(".\(name).icloud")
    }

    /// True when the name is spoken for, downloaded or not.
    static func storedItemExists(name: String, in directory: URL) -> Bool {
        let fm = FileManager.default
        return fm.fileExists(atPath: directory.appendingPathComponent(name).path)
            || fm.fileExists(atPath: placeholderURL(for: name, in: directory).path)
    }

    /// Removes a stored book file whether or not it has been downloaded. An
    /// evicted iCloud file is only present as its placeholder, and deleting
    /// just the plain path left it in iCloud forever.
    func delete(fileName: String) {
        let directory = booksDirectory()
        let fm = FileManager.default
        for url in [directory.appendingPathComponent(fileName),
                    Self.placeholderURL(for: fileName, in: directory)] {
            guard fm.fileExists(atPath: url.path) else { continue }
            do {
                try fm.removeItem(at: url)
            } catch {
                logger.error("Couldn't delete “\(url.lastPathComponent, privacy: .public)”: \(error.localizedDescription, privacy: .public)")
            }
        }
    }

    /// True when the library still owns this file — *including* an evicted
    /// iCloud file that is only present as a placeholder. The importer uses it
    /// to decide whether a row's file needs putting back, and an evicted file
    /// must not be re-written from whatever the user happened to pick.
    func fileExists(fileName: String) -> Bool {
        Self.storedItemExists(name: fileName, in: booksDirectory())
    }

    /// Byte size of a stored file, or nil when it isn't there. Used by the
    /// importer's "have I already got this?" check.
    func fileSize(fileName: String) -> Int? {
        let url = self.url(forFileName: fileName)
        return (try? url.resourceValues(forKeys: [.fileSizeKey]))?.fileSize
    }

    /// Name and byte size of a file the user picked, read inside the security
    /// scope the picker granted. Either can be unavailable for a
    /// provider-backed URL, in which case the importer just skips the
    /// duplicate check.
    func probe(source: URL) -> (name: String, size: Int?) {
        let scoped = source.startAccessingSecurityScopedResource()
        defer { if scoped { source.stopAccessingSecurityScopedResource() } }
        let size = (try? source.resourceValues(forKeys: [.fileSizeKey]))?.fileSize
        return (source.lastPathComponent, size)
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
            startDownload(at: url, fileName: fileName)
            return .downloading
        }

        // Ask the coordinator anyway — some providers hide the placeholder.
        if (try? url.resourceValues(forKeys: [.ubiquitousItemDownloadingStatusKey]))?
            .ubiquitousItemDownloadingStatus != nil {
            startDownload(at: url, fileName: fileName)
            return .downloading
        }
        return .missing
    }

    private func startDownload(at url: URL, fileName: String) {
        do {
            try FileManager.default.startDownloadingUbiquitousItem(at: url)
        } catch {
            logger.error("Couldn't start the iCloud download of “\(fileName, privacy: .public)”: \(error.localizedDescription, privacy: .public)")
        }
    }

    /// Waits (with a timeout) for a ubiquitous file to become readable,
    /// reporting how long it has been waiting so the caller can show
    /// *something* moving.
    ///
    /// There is no cheap percentage to report: `URLResourceKey`'s
    /// `ubiquitousItemPercentDownloadedKey` is unavailable on both of our
    /// platforms (the SDK points at `NSMetadataQuery`, which would mean
    /// standing up and tearing down a query per open). Elapsed time is the
    /// honest, trivially available signal, and it is what distinguishes
    /// "still going" from "hung".
    ///
    /// Running out of time is its own error: `downloadTimedOut` says "still
    /// downloading, try again" instead of the `notDownloaded` wording, which
    /// reads wrong after a minute of waiting.
    func waitForDownload(fileName: String,
                         timeout: TimeInterval = 60,
                         onProgress: ((TimeInterval) -> Void)? = nil) async throws -> URL {
        let url = self.url(forFileName: fileName)
        let started = Date()
        let deadline = started.addingTimeInterval(timeout)
        onProgress?(0)
        while Date() < deadline {
            switch downloadState(fileName: fileName) {
            case .ready:
                return url
            case .missing:
                throw StoreError.notDownloaded(fileName)
            case .downloading:
                // `try`, not `try?`: a cancelled open must stop waiting.
                try await Task.sleep(nanoseconds: 500_000_000)
                onProgress?(Date().timeIntervalSince(started))
            }
        }
        logger.error("Timed out after \(Int(timeout))s waiting for “\(fileName, privacy: .public)” to download")
        throw StoreError.downloadTimedOut(fileName)
    }
}
