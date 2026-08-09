import XCTest
@testable import Hearsay

/// The arithmetic behind the reader's formatted paragraph (v1.6 §4). The
/// highlight is the reason these are worth testing on their own: a run
/// boundary off by one is a spoken-word highlight that drifts.
final class RichTextTests: XCTestCase {

    private func run(_ location: Int, _ length: Int, _ style: TextStyle) -> StyleRun {
        StyleRun(location: location, length: length, style: style)
    }

    func testNoStylesAndNoHighlightIsOneRun() {
        let runs = RichText.runs(length: 10, styles: [], highlight: nil)
        XCTAssertEqual(runs, [RichText.Run(range: NSRange(location: 0, length: 10),
                                           style: [],
                                           isHighlighted: false)])
    }

    func testEmptyParagraphHasNoRuns() {
        XCTAssertTrue(RichText.runs(length: 0, styles: [run(0, 4, .bold)], highlight: nil).isEmpty)
    }

    func testStyleAndHighlightCutAtEveryBoundary() {
        // "Call me Ishmael" — "me" italic, "Ishmael" spoken.
        let runs = RichText.runs(length: 15,
                                 styles: [run(5, 2, .italic)],
                                 highlight: NSRange(location: 8, length: 7))
        XCTAssertEqual(runs, [
            RichText.Run(range: NSRange(location: 0, length: 5), style: [], isHighlighted: false),
            RichText.Run(range: NSRange(location: 5, length: 2), style: .italic, isHighlighted: false),
            RichText.Run(range: NSRange(location: 7, length: 1), style: [], isHighlighted: false),
            RichText.Run(range: NSRange(location: 8, length: 7), style: [], isHighlighted: true)
        ])
        // The runs tile the paragraph exactly, in order, with no gaps.
        XCTAssertEqual(runs.first?.range.location, 0)
        XCTAssertEqual(runs.last.map { $0.range.location + $0.range.length }, 15)
        for (a, b) in zip(runs, runs.dropFirst()) {
            XCTAssertEqual(a.range.location + a.range.length, b.range.location)
        }
    }

    func testHighlightInsideAStyledSpanKeepsBoth() {
        let runs = RichText.runs(length: 10,
                                 styles: [run(0, 10, .bold)],
                                 highlight: NSRange(location: 4, length: 3))
        XCTAssertEqual(runs.count, 3)
        XCTAssertTrue(runs.allSatisfy { $0.style == .bold })
        XCTAssertEqual(runs.map(\.isHighlighted), [false, true, false])
    }

    func testOverlappingSpansUnion() {
        let runs = RichText.runs(length: 8,
                                 styles: [run(0, 5, .bold), run(3, 5, .italic)],
                                 highlight: nil)
        XCTAssertEqual(runs.map(\.style), [.bold, [.bold, .italic], .italic])
        XCTAssertEqual(runs.map(\.range.length), [3, 2, 3])
    }

    /// Books are not careful. A run past the end, a negative length or an
    /// empty style must not produce an out-of-bounds substring.
    func testOutOfBoundsAndEmptyRunsAreIgnored() {
        let runs = RichText.runs(length: 6,
                                 styles: [run(4, 99, .bold), run(-3, 2, .italic), run(1, 0, .bold), run(2, 2, [])],
                                 highlight: NSRange(location: 3, length: 99))
        XCTAssertEqual(runs.first?.range.location, 0)
        XCTAssertEqual(runs.last.map { $0.range.location + $0.range.length }, 6)
        for run in runs {
            XCTAssertGreaterThanOrEqual(run.range.location, 0)
            XCTAssertLessThanOrEqual(run.range.location + run.range.length, 6)
        }
        XCTAssertTrue(runs.contains { $0.style == .bold && $0.isHighlighted })
    }

    func testAdjacentIdenticalRunsMerge() {
        let runs = RichText.runs(length: 9,
                                 styles: [run(0, 3, .bold), run(3, 3, .bold)],
                                 highlight: nil)
        XCTAssertEqual(runs, [
            RichText.Run(range: NSRange(location: 0, length: 6), style: .bold, isHighlighted: false),
            RichText.Run(range: NSRange(location: 6, length: 3), style: [], isHighlighted: false)
        ])
    }
}
