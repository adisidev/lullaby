import Foundation

/// How the library grid is ordered, and what the search field filters (v1.5
/// §G4). Both are pure functions over `[Book]` so the ordering can be tested
/// without a view or a model container.
enum LibrarySort: String, CaseIterable, Identifiable, Codable {
    /// The historic behaviour, and still the default: most recently read first.
    case recent
    case title
    case author

    var id: String { rawValue }

    var label: String {
        switch self {
        case .recent: return "Recent"
        case .title: return "Title"
        case .author: return "Author"
        }
    }

    var systemImage: String {
        switch self {
        case .recent: return "clock"
        case .title: return "textformat"
        case .author: return "person"
        }
    }

    func apply(to books: [Book]) -> [Book] {
        switch self {
        case .recent:
            return books.byRecency
        case .title:
            return books.sorted { LibrarySort.compare($0.displayTitle, $1.displayTitle) }
        case .author:
            // A book with no author sorts to the end rather than to the top:
            // the blank string would otherwise win every comparison and bury
            // the books that *are* attributed.
            return books.sorted { lhs, rhs in
                let left = lhs.author.trimmingCharacters(in: .whitespacesAndNewlines)
                let right = rhs.author.trimmingCharacters(in: .whitespacesAndNewlines)
                if left.isEmpty != right.isEmpty { return right.isEmpty }
                if !left.isEmpty, left.caseInsensitiveCompare(right) != .orderedSame {
                    return LibrarySort.compare(left, right)
                }
                return LibrarySort.compare(lhs.displayTitle, rhs.displayTitle)
            }
        }
    }

    /// Case- and diacritic-insensitive, and numeric — so "Chapter 10" sorts
    /// after "Chapter 9" rather than after "Chapter 1".
    static func compare(_ lhs: String, _ rhs: String) -> Bool {
        lhs.compare(rhs, options: [.caseInsensitive, .diacriticInsensitive, .numeric]) == .orderedAscending
    }
}

/// The `.searchable` field over the grid.
enum LibraryFilter {
    /// Matches the title or the author, case- and diacritic-insensitively, so
    /// "bronte" finds "Brontë". A blank query matches everything.
    static func matches(title: String, author: String, query: String) -> Bool {
        let needle = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !needle.isEmpty else { return true }
        let options: String.CompareOptions = [.caseInsensitive, .diacriticInsensitive]
        return title.range(of: needle, options: options) != nil
            || author.range(of: needle, options: options) != nil
    }

    static func apply(_ books: [Book], query: String) -> [Book] {
        guard !query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return books }
        return books.filter { matches(title: $0.displayTitle, author: $0.author, query: query) }
    }
}
