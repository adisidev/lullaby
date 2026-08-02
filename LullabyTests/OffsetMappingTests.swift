import XCTest
@testable import Lullaby

/// Offset <-> word-index mapping, including the edges. Everything in the app
/// speaks UTF-16 offsets into `BookContent.fullText`, so this binary search
/// is load-bearing for the reader highlight, RSVP, ETA and tap-to-jump.
final class OffsetMappingTests: XCTestCase {

    private let sample = "Hello world. Foo bar!"
    // words: Hello(0,5) world(6,5) Foo(13,3) bar(17,3)

    func testWordRangesAreExtractedInOrder() {
        let index = WordIndex(text: sample)
        XCTAssertEqual(index.count, 4)
        XCTAssertEqual(index.range(at: 0), NSRange(location: 0, length: 5))
        XCTAssertEqual(index.range(at: 1), NSRange(location: 6, length: 5))
        XCTAssertEqual(index.range(at: 2), NSRange(location: 13, length: 3))
        XCTAssertEqual(index.range(at: 3), NSRange(location: 17, length: 3))
        XCTAssertNil(index.range(at: 4))
        XCTAssertNil(index.range(at: -1))
    }

    func testIndexForOffsetInsideWords() {
        let index = WordIndex(text: sample)
        XCTAssertEqual(index.index(forOffset: 0), 0)
        XCTAssertEqual(index.index(forOffset: 4), 0)
        XCTAssertEqual(index.index(forOffset: 6), 1)
        XCTAssertEqual(index.index(forOffset: 10), 1)
        XCTAssertEqual(index.index(forOffset: 13), 2)
        XCTAssertEqual(index.index(forOffset: 17), 3)
        XCTAssertEqual(index.index(forOffset: 19), 3)
    }

    func testIndexForOffsetInGapsFallsBackToPrecedingWord() {
        let index = WordIndex(text: sample)
        XCTAssertEqual(index.index(forOffset: 5), 0, "the '.' after Hello")
        XCTAssertEqual(index.index(forOffset: 12), 1, "the space before Foo")
    }

    func testIndexForOffsetClampsAtBothEnds() {
        let index = WordIndex(text: sample)
        XCTAssertEqual(index.index(forOffset: -50), 0)
        XCTAssertEqual(index.index(forOffset: 0), 0)
        XCTAssertEqual(index.index(forOffset: 10_000), 3)
    }

    func testEmptyTextIsSafe() {
        let index = WordIndex(text: "")
        XCTAssertTrue(index.isEmpty)
        XCTAssertEqual(index.count, 0)
        XCTAssertEqual(index.index(forOffset: 0), 0)
        XCTAssertEqual(index.index(forOffset: 999), 0)
        XCTAssertNil(index.range(at: 0))
        XCTAssertEqual(index.wordStart(atOrBefore: 42), 42)
        XCTAssertEqual(index.nearestWordStart(to: 42), 42)
    }

    func testWordStartSnapping() {
        let index = WordIndex(text: sample)
        XCTAssertEqual(index.wordStart(atOrBefore: 8), 6)
        XCTAssertEqual(index.wordStart(atOrBefore: 6), 6)
        XCTAssertEqual(index.wordStart(atOrBefore: 0), 0)
        XCTAssertEqual(index.wordStart(atOrBefore: 100), 17)
    }

    func testNearestWordStartPicksTheCloserNeighbour() {
        let index = WordIndex(text: sample)
        XCTAssertEqual(index.nearestWordStart(to: 12), 13, "closer to Foo than to world")
        XCTAssertEqual(index.nearestWordStart(to: 7), 6, "closer to world than to Foo")
        XCTAssertEqual(index.nearestWordStart(to: 100), 17)
    }

    func testRoundTripAcrossEveryOffset() {
        let index = WordIndex(text: sample)
        let length = (sample as NSString).length
        for offset in 0..<length {
            let wordIndex = index.index(forOffset: offset)
            guard let range = index.range(at: wordIndex) else { return XCTFail("missing range") }
            XCTAssertLessThanOrEqual(range.location, offset)
            if wordIndex + 1 < index.count, let next = index.range(at: wordIndex + 1) {
                XCTAssertGreaterThan(next.location, offset)
            }
        }
    }

    func testUTF16OffsetsSurviveAstralCharacters() {
        // "👋" is two UTF-16 code units; offsets must stay in UTF-16 space.
        let text = "👋 hello world"
        let index = WordIndex(text: text)
        let ns = text as NSString
        XCTAssertGreaterThanOrEqual(index.count, 2)
        for i in 0..<index.count {
            guard let range = index.range(at: i) else { continue }
            XCTAssertLessThanOrEqual(range.upperBoundExclusive, ns.length)
        }
        let helloRange = ns.range(of: "hello")
        XCTAssertEqual(index.wordStart(atOrBefore: helloRange.location + 2), helloRange.location)
    }

    // MARK: - Paragraph / chapter lookup

    func testParagraphIndexLookup() {
        let builder = BookContentBuilder()
        builder.beginChapter(title: "One")
        builder.append(paragraph: "First paragraph.")
        builder.append(paragraph: "Second paragraph.")
        builder.closeChapter()
        builder.beginChapter(title: "Two")
        builder.append(paragraph: "Third paragraph.")
        builder.closeChapter()
        let content = builder.build()

        XCTAssertEqual(content.paragraphs.count, 3)
        XCTAssertEqual(content.chapters.count, 2)

        XCTAssertEqual(content.paragraphIndex(for: 0), 0)
        XCTAssertEqual(content.paragraphIndex(for: content.paragraphs[1].location), 1)
        XCTAssertEqual(content.paragraphIndex(for: content.paragraphs[1].location + 3), 1)
        XCTAssertEqual(content.paragraphIndex(for: content.paragraphs[2].location), 2)
        XCTAssertEqual(content.paragraphIndex(for: 10_000), 2)
        XCTAssertEqual(content.paragraphIndex(for: -5), 0)

        XCTAssertEqual(content.chapterIndex(for: 0), 0)
        XCTAssertEqual(content.chapterIndex(for: content.chapters[1].location), 1)
        XCTAssertEqual(content.chapterIndex(for: 10_000), 1)
    }

    func testBuilderProducesContiguousNonOverlappingParagraphRanges() {
        let builder = BookContentBuilder()
        builder.append(paragraph: "  Leading and   trailing   space  ")
        builder.append(paragraph: "Line\nbreaks\tcollapse")
        let content = builder.build()

        XCTAssertEqual(content.paragraphs.count, 2)
        XCTAssertEqual(content.paragraphText(content.paragraphs[0]), "Leading and trailing space")
        XCTAssertEqual(content.paragraphText(content.paragraphs[1]), "Line breaks collapse")
        XCTAssertLessThan(content.paragraphs[0].upperBoundExclusiveRange,
                          content.paragraphs[1].location)
        XCTAssertEqual(content.utf16Length, (content.fullText as NSString).length)
    }

    func testSentenceGrouping() {
        let text = "One. Two. Three. Four. Five. Six. Seven."
        let sentences = Tokenization.sentences(in: text)
        XCTAssertGreaterThan(sentences.count, 1)
        let chunks = Tokenization.groupSentences(sentences, maxSentences: 3, maxLength: 10_000)
        XCTAssertEqual(chunks.count, Int(ceil(Double(sentences.count) / 3.0)))
        XCTAssertEqual(chunks[0].location, sentences[0].location)
        // Chunks advance monotonically and never overlap.
        for i in 1..<chunks.count {
            XCTAssertGreaterThanOrEqual(chunks[i].location, chunks[i - 1].upperBoundExclusive)
        }
        XCTAssertEqual(chunks.last?.upperBoundExclusive, sentences.last?.upperBoundExclusive)
    }
}

private extension Paragraph {
    var upperBoundExclusiveRange: Int { location + length }
}
