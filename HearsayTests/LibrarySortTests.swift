import Foundation
import XCTest
@testable import Hearsay

/// The library's search field and sort menu (v1.5 §G4). Both are pure
/// functions over `[Book]`, which is the whole reason they live outside the
/// view.
final class LibrarySortTests: XCTestCase {

    private func book(_ title: String,
                      author: String = "",
                      addedDaysAgo: Double = 0,
                      readDaysAgo: Double? = nil) -> Book {
        let day: TimeInterval = 86_400
        let epoch = Date(timeIntervalSince1970: 1_700_000_000)
        return Book(title: title,
                    author: author,
                    addedAt: epoch.addingTimeInterval(-addedDaysAgo * day),
                    lastReadAt: readDaysAgo.map { epoch.addingTimeInterval(-$0 * day) })
    }

    private func titles(_ books: [Book]) -> [String] {
        books.map(\.displayTitle)
    }

    // MARK: - Search

    func testABlankQueryMatchesEverything() {
        XCTAssertTrue(LibraryFilter.matches(title: "Anything", author: "", query: ""))
        XCTAssertTrue(LibraryFilter.matches(title: "Anything", author: "", query: "   "))
    }

    func testTheQueryMatchesTitleOrAuthor() {
        XCTAssertTrue(LibraryFilter.matches(title: "Moby Dick", author: "Melville", query: "moby"))
        XCTAssertTrue(LibraryFilter.matches(title: "Moby Dick", author: "Melville", query: "melv"))
        XCTAssertFalse(LibraryFilter.matches(title: "Moby Dick", author: "Melville", query: "whale"))
    }

    /// Nobody types the diaeresis.
    func testMatchingIgnoresCaseAndAccents() {
        XCTAssertTrue(LibraryFilter.matches(title: "Jane Eyre", author: "Charlotte Brontë", query: "bronte"))
        XCTAssertTrue(LibraryFilter.matches(title: "Éloge", author: "", query: "eloge"))
        XCTAssertTrue(LibraryFilter.matches(title: "Éloge", author: "", query: "ÉLOGE"))
    }

    func testFilteringAList() {
        let books = [book("Moby Dick", author: "Melville"),
                     book("Middlemarch", author: "Eliot"),
                     book("Bleak House", author: "Dickens")]
        XCTAssertEqual(titles(LibraryFilter.apply(books, query: "m")), ["Moby Dick", "Middlemarch"])
        XCTAssertEqual(titles(LibraryFilter.apply(books, query: "dickens")), ["Bleak House"])
        XCTAssertEqual(titles(LibraryFilter.apply(books, query: "  ")).count, 3)
        XCTAssertTrue(LibraryFilter.apply(books, query: "zzz").isEmpty)
    }

    // MARK: - Sorting

    /// Unchanged from before the sort menu existed: most recently read first,
    /// falling back to when the book was imported.
    func testRecentIsTheHistoricOrder() {
        let books = [book("Old", addedDaysAgo: 30),
                     book("Read yesterday", addedDaysAgo: 90, readDaysAgo: 1),
                     book("Imported today", addedDaysAgo: 0)]
        XCTAssertEqual(titles(LibrarySort.recent.apply(to: books)),
                       ["Imported today", "Read yesterday", "Old"])
    }

    func testTitleSortsAlphabeticallyIgnoringCase() {
        let books = [book("zebra"), book("Apple"), book("mango")]
        XCTAssertEqual(titles(LibrarySort.title.apply(to: books)), ["Apple", "mango", "zebra"])
    }

    /// "Chapter 10" belongs after "Chapter 9", not between 1 and 2.
    func testTitleSortIsNumeric() {
        let books = [book("Volume 10"), book("Volume 9"), book("Volume 2")]
        XCTAssertEqual(titles(LibrarySort.title.apply(to: books)),
                       ["Volume 2", "Volume 9", "Volume 10"])
    }

    func testAuthorSortsByAuthorThenTitle() {
        let books = [book("Bleak House", author: "Dickens"),
                     book("A Christmas Carol", author: "dickens"),
                     book("Middlemarch", author: "Eliot")]
        XCTAssertEqual(titles(LibrarySort.author.apply(to: books)),
                       ["A Christmas Carol", "Bleak House", "Middlemarch"])
    }

    /// An unattributed book must not win every comparison and bury the ones
    /// that do have an author.
    func testBooksWithNoAuthorSortLast() {
        let books = [book("Anonymous notes", author: ""),
                     book("Whitespace", author: "   "),
                     book("Middlemarch", author: "Eliot")]
        XCTAssertEqual(titles(LibrarySort.author.apply(to: books)),
                       ["Middlemarch", "Anonymous notes", "Whitespace"])
    }

    func testEveryOrderRoundTripsThroughItsRawValue() {
        for order in LibrarySort.allCases {
            XCTAssertEqual(LibrarySort(rawValue: order.rawValue), order)
            XCTAssertFalse(order.label.isEmpty)
            XCTAssertFalse(order.systemImage.isEmpty)
        }
        XCTAssertEqual(LibrarySort.allCases.count, 3)
    }
}
