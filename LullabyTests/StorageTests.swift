import XCTest
@testable import Lullaby

/// `FileStore`'s pure file-plumbing helpers, `ContentCache`'s sweep, and the
/// library's generated cover colour. All of them take an explicit directory,
/// so nothing here touches the real library.
final class StorageTests: XCTestCase {

    private var workDirectory: URL!

    override func setUpWithError() throws {
        workDirectory = FileManager.default.temporaryDirectory
            .appendingPathComponent("LullabyStorageTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: workDirectory, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        if let workDirectory { try? FileManager.default.removeItem(at: workDirectory) }
    }

    private func directory(_ name: String) throws -> URL {
        let url = workDirectory.appendingPathComponent(name, isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    @discardableResult
    private func write(_ name: String, _ contents: String, in directory: URL) throws -> URL {
        let url = directory.appendingPathComponent(name)
        try Data(contents.utf8).write(to: url)
        return url
    }

    // MARK: - S2: an import never overwrites a stored file

    func testUniqueFileNameStepsAroundExistingFiles() throws {
        let books = try directory("Books")
        XCTAssertEqual(FileStore.uniqueFileName(for: "Book.pdf", in: books), "Book.pdf")

        try write("Book.pdf", "one", in: books)
        XCTAssertEqual(FileStore.uniqueFileName(for: "Book.pdf", in: books), "Book 2.pdf")

        try write("Book 2.pdf", "two", in: books)
        XCTAssertEqual(FileStore.uniqueFileName(for: "Book.pdf", in: books), "Book 3.pdf")

        // Extension-less names still get a suffix.
        try write("Notes", "n", in: books)
        XCTAssertEqual(FileStore.uniqueFileName(for: "Notes", in: books), "Notes 2")
    }

    /// The dangerous case: another book's file exists in iCloud but hasn't
    /// been downloaded here, so it is on disk only as `.Book.pdf.icloud`.
    /// Writing over that name destroyed the real file on every device.
    func testUniqueFileNameAvoidsEvictediCloudPlaceholders() throws {
        let books = try directory("Books")
        try write(".Book.pdf.icloud", "placeholder", in: books)

        XCTAssertTrue(FileStore.storedItemExists(name: "Book.pdf", in: books))
        XCTAssertEqual(FileStore.uniqueFileName(for: "Book.pdf", in: books), "Book 2.pdf")
    }

    // MARK: - S1: local <-> iCloud migration

    func testMigrateMovesStrandedFiles() throws {
        let local = try directory("Local")
        let cloud = try directory("Cloud")
        try write("A.pdf", "a", in: local)
        try write("B.epub", "b", in: local)

        XCTAssertEqual(FileStore.migrate(from: local, to: cloud), 2)
        XCTAssertTrue(FileManager.default.fileExists(atPath: cloud.appendingPathComponent("A.pdf").path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: cloud.appendingPathComponent("B.epub").path))
        // A move, not a copy: nothing is left behind to migrate twice.
        XCTAssertFalse(FileManager.default.fileExists(atPath: local.appendingPathComponent("A.pdf").path))
        XCTAssertEqual(FileStore.migrate(from: local, to: cloud), 0)
    }

    func testMigrateNeverOverwritesTheDestination() throws {
        let local = try directory("Local")
        let cloud = try directory("Cloud")
        try write("A.pdf", "local copy", in: local)
        try write("A.pdf", "cloud copy", in: cloud)
        // Even an evicted file on the far side counts as present.
        try write("B.pdf", "local copy", in: local)
        try write(".B.pdf.icloud", "placeholder", in: cloud)

        XCTAssertEqual(FileStore.migrate(from: local, to: cloud), 0)
        XCTAssertEqual(try String(contentsOf: cloud.appendingPathComponent("A.pdf"), encoding: .utf8), "cloud copy")
        XCTAssertTrue(FileManager.default.fileExists(atPath: local.appendingPathComponent("A.pdf").path))
    }

    func testMigrateIsANoOpWhenThereIsNothingToMove() throws {
        let cloud = try directory("Cloud")
        let missing = workDirectory.appendingPathComponent("NoSuchDirectory", isDirectory: true)
        XCTAssertEqual(FileStore.migrate(from: missing, to: cloud), 0)
        XCTAssertEqual(FileStore.migrate(from: try directory("Empty"), to: cloud), 0)
    }

    // MARK: - S8: cache sweep

    func testSweepRemovesOrphanedCacheFilesOnly() throws {
        let cache = try directory("Content")
        let live = UUID()
        let dead = UUID()
        try write("\(live.uuidString).json", "{}", in: cache)
        try write("\(dead.uuidString).json", "{}", in: cache)
        try write("not-a-uuid.json", "{}", in: cache)
        try write("README.txt", "hello", in: cache)

        XCTAssertEqual(ContentCache.sweep(keeping: [live], in: cache, grace: 0), 1)
        XCTAssertTrue(FileManager.default.fileExists(atPath: cache.appendingPathComponent("\(live.uuidString).json").path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: cache.appendingPathComponent("\(dead.uuidString).json").path))
        // Files that aren't book caches are none of the sweep's business.
        XCTAssertTrue(FileManager.default.fileExists(atPath: cache.appendingPathComponent("not-a-uuid.json").path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: cache.appendingPathComponent("README.txt").path))
    }

    /// A book cached moments ago may not be in the caller's fetch yet.
    func testSweepSparesFreshlyWrittenCaches() throws {
        let cache = try directory("Content")
        try write("\(UUID().uuidString).json", "{}", in: cache)
        XCTAssertEqual(ContentCache.sweep(keeping: [], in: cache), 0)
    }

    // MARK: - S7: deterministic placeholder covers

    func testPlaceholderCoverHashIsTheStandardFNV1a() {
        // Published FNV-1a/64 test vectors: the whole point is that this hash
        // is the same in every process, on every device, forever.
        XCTAssertEqual(PlaceholderCover.fnv1a(""), 0xcbf2_9ce4_8422_2325)
        XCTAssertEqual(PlaceholderCover.fnv1a("a"), 0xaf63_dc4c_8601_ec8c)
        XCTAssertEqual(PlaceholderCover.fnv1a("abc"), 0xe71f_a219_0541_574b)
    }

    func testPlaceholderCoverHueIsStableAndInRange() {
        let title = "The Very Small Book"
        let hue = PlaceholderCover.hue(forTitle: title)
        XCTAssertEqual(hue, PlaceholderCover.hue(forTitle: title))
        XCTAssertGreaterThanOrEqual(hue, 0)
        XCTAssertLessThan(hue, 1)
        XCTAssertNotEqual(hue, PlaceholderCover.hue(forTitle: "A Different Book"))
        // Derived straight from the fixed hash, so it cannot drift.
        XCTAssertEqual(hue, Double(PlaceholderCover.fnv1a(title) % 360) / 360.0)
    }

    // MARK: - Import naming

    func testSameFileFamilyRecognisesUniquifiedNames() {
        XCTAssertTrue(ImportController.isSameFileFamily(stored: "Book.pdf", picked: "Book.pdf"))
        XCTAssertTrue(ImportController.isSameFileFamily(stored: "Book 2.pdf", picked: "Book.pdf"))
        XCTAssertTrue(ImportController.isSameFileFamily(stored: "Book 13.pdf", picked: "Book.pdf"))
        XCTAssertFalse(ImportController.isSameFileFamily(stored: "Book 2.epub", picked: "Book.pdf"))
        XCTAssertFalse(ImportController.isSameFileFamily(stored: "Bookend.pdf", picked: "Book.pdf"))
        XCTAssertFalse(ImportController.isSameFileFamily(stored: "Book two.pdf", picked: "Book.pdf"))
    }
}
