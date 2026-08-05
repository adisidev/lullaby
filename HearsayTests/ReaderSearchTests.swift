import Foundation
import XCTest
@testable import Hearsay

/// `/`, `n` and `N` (v1.4 §1, phase 3): find-next / find-previous over
/// `fullText`, including the wrap-around the reader announces.
final class ReaderSearchTests: XCTestCase {

    //                                     0         1         2         3
    //                                     0123456789012345678901234567890123456789
    private let text: NSString = "the cat sat on the mat and the CAT slept" as NSString

    private func forward(_ query: String, from offset: Int) -> ReaderSearch.Match? {
        ReaderSearch.firstMatch(of: query, in: text, atOrAfter: offset)
    }

    private func backward(_ query: String, before offset: Int) -> ReaderSearch.Match? {
        ReaderSearch.lastMatch(of: query, in: text, before: offset)
    }

    // MARK: - Forward

    func testFindsTheFirstMatchAtOrAfterTheOffset() {
        let match = forward("cat", from: 0)
        XCTAssertEqual(match?.range.location, 4)
        XCTAssertEqual(match?.wrapped, false)
    }

    func testAMatchStartingExactlyAtTheOffsetCounts() {
        let match = forward("cat", from: 4)
        XCTAssertEqual(match?.range.location, 4, "‘at or after’, not ‘after’")
    }

    func testTheSearchIsCaseInsensitive() {
        let match = forward("cat", from: 5)
        XCTAssertEqual(match?.range.location, 31, "the second cat is spelled CAT")
        XCTAssertEqual(match?.wrapped, false)
    }

    func testForwardWrapsAroundAndSaysSo() {
        let match = forward("cat", from: 32)
        XCTAssertEqual(match?.range.location, 4)
        XCTAssertEqual(match?.wrapped, true)
    }

    func testSteppingForwardThroughEveryMatchCyclesBackToTheStart() {
        var offset = 0
        var locations: [Int] = []
        var wraps = 0
        for _ in 0..<3 {
            guard let match = forward("the", from: offset) else { return XCTFail("lost the match") }
            locations.append(match.range.location)
            if match.wrapped { wraps += 1 }
            offset = match.range.location + 1
        }
        XCTAssertEqual(locations, [0, 15, 27])

        guard let wrapped = forward("the", from: offset) else { return XCTFail("lost the match") }
        XCTAssertEqual(wrapped.range.location, 0)
        XCTAssertTrue(wrapped.wrapped)
        XCTAssertEqual(wraps, 0, "no wrap should be reported before the end is passed")
    }

    // MARK: - Backward

    func testFindsTheLastMatchBeforeTheOffset() {
        let match = backward("cat", before: 40)
        XCTAssertEqual(match?.range.location, 31)
        XCTAssertEqual(match?.wrapped, false)
    }

    func testBackwardWrapsToTheEnd() {
        let match = backward("cat", before: 4)
        XCTAssertEqual(match?.range.location, 31)
        XCTAssertEqual(match?.wrapped, true)
    }

    func testBackwardFromZeroWrapsRatherThanFailing() {
        let match = backward("the", before: 0)
        XCTAssertEqual(match?.range.location, 27)
        XCTAssertEqual(match?.wrapped, true)
    }

    func testForwardAndBackwardAreInverses() {
        guard let second = forward("cat", from: 5) else { return XCTFail("no forward match") }
        guard let back = backward("cat", before: second.range.location) else { return XCTFail("no backward match") }
        XCTAssertEqual(back.range.location, 4)
        XCTAssertFalse(back.wrapped)
    }

    // MARK: - Nothing to find

    func testMissingQueryReturnsNil() {
        XCTAssertNil(forward("aardvark", from: 0))
        XCTAssertNil(backward("aardvark", before: 40))
    }

    func testEmptyQueryAndEmptyTextAreHarmless() {
        XCTAssertNil(forward("", from: 0))
        XCTAssertNil(backward("", before: 10))
        XCTAssertNil(ReaderSearch.firstMatch(of: "cat", in: "" as NSString, atOrAfter: 0))
        XCTAssertNil(ReaderSearch.lastMatch(of: "cat", in: "" as NSString, before: 0))
    }

    func testOffsetsOutsideTheTextAreClamped() {
        XCTAssertEqual(forward("the", from: -50)?.range.location, 0)
        XCTAssertEqual(forward("the", from: 10_000)?.range.location, 0, "past the end wraps")
        XCTAssertEqual(forward("the", from: 10_000)?.wrapped, true)
        XCTAssertEqual(backward("the", before: -50)?.range.location, 27)
        XCTAssertEqual(backward("the", before: 10_000)?.range.location, 27)
    }

    /// The reader's search is a literal find, not a tokenizer: a substring in
    /// the middle of a word is a legitimate hit.
    func testMatchesInsideWordsAreFound() {
        let match = forward("at", from: 0)
        XCTAssertEqual(match?.range.location, 5, "the ‘at’ in ‘cat’")
    }

    // MARK: - What the reader can actually type (v1.5)

    /// A keyboard has no accents on it. `cafe` has to find *café*, in both
    /// directions, and the accented spelling has to keep working too.
    func testDiacriticsAreFolded() {
        let accented: NSString = "we sat in the café by the naïve résumé" as NSString
        // Expected positions are read off the text rather than counted by hand:
        // whether the file stores é precomposed or decomposed is not the point
        // of the test.
        XCTAssertEqual(ReaderSearch.firstMatch(of: "cafe", in: accented, atOrAfter: 0)?.range.location,
                       accented.range(of: "café").location)
        XCTAssertEqual(ReaderSearch.firstMatch(of: "café", in: accented, atOrAfter: 0)?.range.location,
                       accented.range(of: "café").location)
        XCTAssertEqual(ReaderSearch.firstMatch(of: "CAFE", in: accented, atOrAfter: 0)?.range.location,
                       accented.range(of: "café").location)
        XCTAssertEqual(ReaderSearch.firstMatch(of: "naive", in: accented, atOrAfter: 0)?.range.location,
                       accented.range(of: "naïve").location)
        XCTAssertEqual(ReaderSearch.lastMatch(of: "resume", in: accented, before: accented.length)?.range.location,
                       accented.range(of: "résumé").location)
    }

    /// Publishers curl the quotes; keyboards don't. Typing the straight one has
    /// to find the typeset one.
    func testStraightQuotesFindCurlyOnes() {
        let typeset: NSString = "he said “I don’t know” and left" as NSString
        XCTAssertEqual(ReaderSearch.firstMatch(of: "don't", in: typeset, atOrAfter: 0)?.range.location,
                       typeset.range(of: "don’t").location)
        XCTAssertEqual(ReaderSearch.firstMatch(of: "\"I", in: typeset, atOrAfter: 0)?.range.location,
                       typeset.range(of: "“I").location)
        XCTAssertEqual(ReaderSearch.firstMatch(of: "know\"", in: typeset, atOrAfter: 0)?.range.location,
                       typeset.range(of: "know”").location)
        // The curly spelling still works when someone pastes it in.
        XCTAssertEqual(ReaderSearch.firstMatch(of: "don’t", in: typeset, atOrAfter: 0)?.range.location,
                       typeset.range(of: "don’t").location)
    }

    /// With several quote variants in play, the one nearest the cursor wins —
    /// and a variant that had to wrap never beats one that didn't.
    func testTheEarliestVariantWinsAndWrapsLoseToNonWraps() {
        let mixed: NSString = "“open… don’t stop” … don't stop" as NSString
        let straight = mixed.range(of: "don't")
        let curly = mixed.range(of: "don’t")
        XCTAssertNotEqual(straight.location, NSNotFound)
        XCTAssertNotEqual(curly.location, NSNotFound)

        let first = ReaderSearch.firstMatch(of: "don't", in: mixed, atOrAfter: 0)
        XCTAssertEqual(first?.range.location, curly.location, "the curly one comes first in the text")
        XCTAssertEqual(first?.wrapped, false)

        // Past the curly one: the straight one is still ahead, so nothing wraps.
        let second = ReaderSearch.firstMatch(of: "don't", in: mixed, atOrAfter: curly.location + 1)
        XCTAssertEqual(second?.range.location, straight.location)
        XCTAssertEqual(second?.wrapped, false)

        // Past both: only now does it wrap, and to the earlier of the two.
        let third = ReaderSearch.firstMatch(of: "don't", in: mixed, atOrAfter: straight.location + 1)
        XCTAssertEqual(third?.range.location, curly.location)
        XCTAssertEqual(third?.wrapped, true)
    }

    // MARK: - The n / N cursor

    /// `n` resumes from the last match — but only while the user hasn't gone
    /// anywhere by hand. The allow-list is deliberately short, and anything new
    /// in the table lands on the safe side of it.
    func testOnlySearchAndNonMovingCommandsPreserveTheCursor() {
        let preserved: Set<ReaderKeyCommands.Command> =
            [.searchNext, .searchPrevious, .openSearch, .toggleHelp, .playPause]
        for command in ReaderKeyCommands.Command.allCases {
            XCTAssertEqual(ReaderSearch.preservesCursor(command), preserved.contains(command),
                           "\(command) is on the wrong side of the cursor rule")
        }
    }
}
