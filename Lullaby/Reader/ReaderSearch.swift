import Foundation

/// `/`, `n` and `N`: a case-insensitive literal find over `BookContent.fullText`.
///
/// Pure `NSString` work in the app's one coordinate system (UTF-16 offsets), so
/// a hit is a seek and nothing else. Both directions wrap around and say so —
/// the reader shows a one-word hint rather than silently teleporting the user
/// to the other end of the book.
enum ReaderSearch {

    struct Match: Equatable {
        var range: NSRange
        /// True when the search ran off its end and started again from the
        /// other one.
        var wrapped: Bool
    }

    /// Diacritic- and width-insensitive as well as case-insensitive, because a
    /// reader types what is on the keyboard: `cafe` has to find *café*, and
    /// full-width Latin in a CJK book has to find its ASCII spelling.
    private static let options: NSString.CompareOptions =
        [.caseInsensitive, .diacriticInsensitive, .widthInsensitive]

    /// The first match starting at or after `offset`, wrapping to the top of
    /// the book when there is none.
    static func firstMatch(of query: String, in text: NSString, atOrAfter offset: Int) -> Match? {
        guard !query.isEmpty, text.length > 0 else { return nil }
        let start = min(max(0, offset), text.length)

        var best: Match?
        for variant in variants(of: query) {
            guard let match = firstMatch(ofExactly: variant, in: text, from: start) else { continue }
            best = earlier(best, match)
        }
        return best
    }

    /// The last match ending at or before `offset`, wrapping to the end of the
    /// book when there is none.
    static func lastMatch(of query: String, in text: NSString, before offset: Int) -> Match? {
        guard !query.isEmpty, text.length > 0 else { return nil }
        let end = min(max(0, offset), text.length)

        var best: Match?
        for variant in variants(of: query) {
            guard let match = lastMatch(ofExactly: variant, in: text, before: end) else { continue }
            best = later(best, match)
        }
        return best
    }

    // MARK: - One literal variant

    private static func firstMatch(ofExactly query: String, in text: NSString, from start: Int) -> Match? {
        if start < text.length {
            let forward = text.range(of: query,
                                     options: options,
                                     range: NSRange(location: start, length: text.length - start))
            if forward.location != NSNotFound { return Match(range: forward, wrapped: false) }
        }
        guard start > 0 else { return nil }

        // The wrapped pass searches the whole string rather than `0..<start`:
        // a match that straddles `offset` fits in neither half, and the
        // forward pass has already ruled out everything at or after `start`.
        let wrapped = text.range(of: query, options: options)
        guard wrapped.location != NSNotFound else { return nil }
        return Match(range: wrapped, wrapped: true)
    }

    private static func lastMatch(ofExactly query: String, in text: NSString, before end: Int) -> Match? {
        if end > 0 {
            let backward = text.range(of: query,
                                      options: options.union(.backwards),
                                      range: NSRange(location: 0, length: end))
            if backward.location != NSNotFound { return Match(range: backward, wrapped: false) }
        }
        guard end < text.length else { return nil }

        let wrapped = text.range(of: query, options: options.union(.backwards))
        guard wrapped.location != NSNotFound else { return nil }
        return Match(range: wrapped, wrapped: true)
    }

    /// A match that didn't wrap always beats one that did — a variant running
    /// off the end of the book must never be preferred over one that found
    /// something just ahead of the cursor.
    private static func earlier(_ lhs: Match?, _ rhs: Match) -> Match {
        guard let lhs else { return rhs }
        if lhs.wrapped != rhs.wrapped { return lhs.wrapped ? rhs : lhs }
        return rhs.range.location < lhs.range.location ? rhs : lhs
    }

    private static func later(_ lhs: Match?, _ rhs: Match) -> Match {
        guard let lhs else { return rhs }
        if lhs.wrapped != rhs.wrapped { return lhs.wrapped ? rhs : lhs }
        return rhs.range.location > lhs.range.location ? rhs : lhs
    }

    // MARK: - Typographic quotes

    /// `NSString` folding handles case, accents and width, but not the
    /// smart-quote substitution every publisher applies: a reader who types
    /// `dont` or `"quoted"` on a keyboard is looking for *don’t* and *“quoted”*.
    ///
    /// So each straight quote in the query is swapped for its curly twin and
    /// the search runs once per variant, earliest match winning. The
    /// substitution is *uniform* — every `'` in a variant is the same
    /// character — so a query mixing a straight and a curly quote of the same
    /// kind (`don’t isnt`) still only matches text that mixes them the same
    /// way. That is the documented limit; two variants of one quote kind is
    /// already an unusual thing to type.
    private static func variants(of query: String) -> [String] {
        var results = [query]
        if query.contains("'") {
            results = results.flatMap { [$0, $0.replacingOccurrences(of: "'", with: "\u{2019}")] }
        }
        if query.contains("\"") {
            results = results.flatMap {
                [$0,
                 $0.replacingOccurrences(of: "\"", with: "\u{201C}"),
                 $0.replacingOccurrences(of: "\"", with: "\u{201D}")]
            }
        }
        return results
    }

    // MARK: - Cursor lifetime

    /// Whether a reader command leaves the `n` / `N` resume point alone.
    ///
    /// Everything else — every motion, every jump, every mark — means the user
    /// went somewhere by hand, and the next `n` must search forward from
    /// *there* rather than from a match they have since left behind. The list
    /// is deliberately an allow-list, so a command added to the table without a
    /// thought lands on the safe side.
    static func preservesCursor(_ command: ReaderKeyCommands.Command) -> Bool {
        switch command {
        case .searchNext, .searchPrevious, .openSearch, .toggleHelp, .playPause:
            return true
        default:
            return false
        }
    }
}
