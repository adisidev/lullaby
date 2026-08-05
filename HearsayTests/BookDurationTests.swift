import Foundation
import XCTest
@testable import Hearsay

/// v1.5 §F — the deterministic time estimate.
///
/// The user's complaint was that the ETA moved for the whole session, and the
/// requirement that came with it was "I'd rather overestimate than
/// underestimate". Everything below is the arithmetic that has to hold for both
/// of those to be true, tested without rendering a syllable; the render itself
/// is covered by `BookDurationRenderTests`.
final class BookDurationTests: XCTestCase {

    // MARK: - Segmentation (F2: "the book's utterance chunks for that chapter")

    /// Ten characters per chunk, two words per chunk — so the sums below can be
    /// read off by eye.
    private func words(_ range: NSRange) -> Int { max(0, range.length / 5) }

    private func chunks(_ count: Int, length: Int = 10) -> [NSRange] {
        (0..<count).map { NSRange(location: $0 * length, length: length) }
    }

    func testSegmentsNeverCrossAChapterBoundary() {
        let segments = DurationSegmentation.segments(chunks: chunks(4),
                                                     chapterStarts: [0, 20],
                                                     wordsIn: words)
        XCTAssertEqual(segments.count, 2)
        XCTAssertEqual(segments[0].chapter, 0)
        XCTAssertEqual(segments[0].range, NSRange(location: 0, length: 20))
        XCTAssertEqual(segments[0].chunks, 0..<2)
        XCTAssertEqual(segments[1].chapter, 1)
        XCTAssertEqual(segments[1].range, NSRange(location: 20, length: 20))
        XCTAssertEqual(segments[1].chunks, 2..<4)
    }

    /// Front matter — text before the first chapter mark — is priced into the
    /// first chapter, exactly as `BookContent.chapterIndex(for:)` does it.
    func testTextBeforeTheFirstChapterBelongsToTheFirstChapter() {
        let segments = DurationSegmentation.segments(chunks: chunks(4),
                                                     chapterStarts: [20],
                                                     wordsIn: words)
        XCTAssertEqual(segments.map(\.chapter), [0])
        XCTAssertEqual(segments[0].range, NSRange(location: 0, length: 40))
    }

    /// A book with no chapter marks at all still segments, or a twelve-hour
    /// render would persist nothing until the very last second of it.
    func testALongChapterlessBookIsStillSplitIntoSegments() {
        let segments = DurationSegmentation.segments(chunks: chunks(100),
                                                     chapterStarts: [],
                                                     wordsIn: words,
                                                     maxWords: 10)
        XCTAssertGreaterThan(segments.count, 1)
        XCTAssertTrue(segments.allSatisfy { $0.chapter == 0 })
        // Contiguous, in order, and covering every chunk exactly once.
        XCTAssertEqual(segments.first?.chunks.lowerBound, 0)
        XCTAssertEqual(segments.last?.chunks.upperBound, 100)
        for (previous, next) in zip(segments, segments.dropFirst()) {
            XCTAssertEqual(previous.chunks.upperBound, next.chunks.lowerBound)
            XCTAssertEqual(previous.index + 1, next.index)
        }
    }

    /// A single chunk bigger than the cap is still a segment; the cap is a
    /// target, not a promise it can break the text to keep.
    func testAChunkLargerThanTheCapIsItsOwnSegment() {
        let segments = DurationSegmentation.segments(chunks: [NSRange(location: 0, length: 500)],
                                                     chapterStarts: [],
                                                     wordsIn: words,
                                                     maxWords: 10)
        XCTAssertEqual(segments.count, 1)
        XCTAssertEqual(segments[0].words, 100)
    }

    func testEmptyInputSegmentsToNothing() {
        XCTAssertTrue(DurationSegmentation.segments(chunks: [], chapterStarts: [0], wordsIn: words).isEmpty)
    }

    // MARK: - Render order (F2: current chapter first, then forward, then the rest)

    private func orderFixture() -> [DurationSegment] {
        // Three chapters, two segments each.
        (0..<6).map {
            DurationSegment(index: $0,
                            chapter: $0 / 2,
                            range: NSRange(location: $0 * 10, length: 10),
                            words: 2,
                            chunks: $0..<($0 + 1))
        }
    }

    func testTheChapterBeingListenedToIsRenderedFirst() {
        let order = DurationSegmentation.renderOrder(segments: orderFixture(), headSegment: 3)
        // Chapter 1 from the head forward, then the part of it behind the head,
        // then forward in reading order, then everything left over.
        XCTAssertEqual(order, [3, 2, 4, 5, 0, 1])
    }

    func testTheOrderCoversEverySegmentExactlyOnce() {
        for head in 0..<6 {
            let order = DurationSegmentation.renderOrder(segments: orderFixture(), headSegment: head)
            XCTAssertEqual(order.sorted(), Array(0..<6))
        }
    }

    func testAnOutOfRangeHeadIsClamped() {
        XCTAssertEqual(DurationSegmentation.renderOrder(segments: orderFixture(), headSegment: 99).first, 5)
        XCTAssertEqual(DurationSegmentation.renderOrder(segments: orderFixture(), headSegment: -3).first, 0)
        XCTAssertTrue(DurationSegmentation.renderOrder(segments: [], headSegment: 0).isEmpty)
    }

    // MARK: - The cushion (F1)

    /// The measured worst case a scattered sample produced was −8.8% (verse).
    /// The cushion has to more than cover it, or the estimate underestimates —
    /// the one outcome the user explicitly ruled out.
    func testTheCushionCoversTheWorstMeasuredSamplingDeficit() {
        let truth: TimeInterval = 10_000
        let worstSample = truth * (1 - 0.088)
        let cushioned = worstSample * BookDurationMath.samplingCushion
        XCTAssertGreaterThan(cushioned, truth)
    }

    func testAnUnrenderedSegmentIsPricedWithTheCushion() {
        let price = BookDurationMath.price(words: 100, exact: nil, estimateSecondsPerWord: 0.3)
        XCTAssertEqual(price, 100 * 0.3 * BookDurationMath.samplingCushion, accuracy: 1e-9)
    }

    /// A rendered segment is the truth; nothing is added to it.
    func testARenderedSegmentIsNotCushioned() {
        XCTAssertEqual(BookDurationMath.price(words: 100, exact: 42, estimateSecondsPerWord: 0.3), 42)
        // Including a genuinely silent one.
        XCTAssertEqual(BookDurationMath.price(words: 100, exact: 0, estimateSecondsPerWord: 0.3), 0)
    }

    func testDegeneratePricesAreZeroRatherThanNaN() {
        XCTAssertEqual(BookDurationMath.price(words: 0, exact: nil, estimateSecondsPerWord: 0.3), 0)
        XCTAssertEqual(BookDurationMath.price(words: 10, exact: nil, estimateSecondsPerWord: 0), 0)
        XCTAssertEqual(BookDurationMath.price(words: 10, exact: nil, estimateSecondsPerWord: .nan), 0)
    }

    // MARK: - Re-pricing the unrendered part

    /// Under the threshold the exact data is not yet a better predictor of the
    /// rest of the book than the sample was.
    func testALittleExactDataDoesNotRepriceTheRest() {
        let value = BookDurationMath.unrenderedSecondsPerWord(sampled: 0.3,
                                                              renderedSeconds: 500,
                                                              renderedWords: 100)
        XCTAssertEqual(value, 0.3, accuracy: 1e-9)
    }

    /// Exact data that says the book is *slower* than the sample thought raises
    /// the price of everything unrendered. This is what stops the total sagging
    /// and then climbing back as chapters land.
    func testExactDataThatIsSlowerThanTheSampleRaisesTheEstimate() {
        let value = BookDurationMath.unrenderedSecondsPerWord(sampled: 0.3,
                                                              renderedSeconds: 0.5 * 2_000,
                                                              renderedWords: 2_000)
        XCTAssertEqual(value, 0.5, accuracy: 1e-9)
    }

    /// Exact data that says the book is *faster* is not adopted: the sample's
    /// more cautious figure is kept, so the estimate stays an overestimate and
    /// the total only ever converges downwards.
    func testExactDataThatIsFasterThanTheSampleKeepsTheCautiousFigure() {
        let value = BookDurationMath.unrenderedSecondsPerWord(sampled: 0.3,
                                                              renderedSeconds: 0.2 * 2_000,
                                                              renderedWords: 2_000)
        XCTAssertEqual(value, 0.3, accuracy: 1e-9)
    }

    // MARK: - Composition (F2, F5)

    private let segmentWords = [100, 100, 100, 100]

    func testAnUnrenderedBookIsEntirelyCushionedEstimate() {
        let total = BookDurationMath.total(segmentWords: segmentWords,
                                           segmentSeconds: [nil, nil, nil, nil],
                                           estimateSecondsPerWord: 0.3)
        XCTAssertEqual(total, 400 * 0.3 * BookDurationMath.samplingCushion, accuracy: 1e-9)
    }

    func testAPartlyRenderedBookMixesExactSecondsWithTheCushionedRest() {
        let total = BookDurationMath.total(segmentWords: segmentWords,
                                           segmentSeconds: [50, nil, 40, nil],
                                           estimateSecondsPerWord: 0.3)
        XCTAssertEqual(total, 50 + 40 + 2 * (100 * 0.3 * BookDurationMath.samplingCushion), accuracy: 1e-9)
    }

    /// The end state: every segment measured, nothing cushioned, and the
    /// estimate has no say in the answer at all.
    func testAFullyRenderedBookIsTheSumOfItsMeasurements() {
        let total = BookDurationMath.total(segmentWords: segmentWords,
                                           segmentSeconds: [10, 20, 30, 40],
                                           estimateSecondsPerWord: 999)
        XCTAssertEqual(total, 100, accuracy: 1e-9)
    }

    // MARK: - Remaining (F5)

    private func remaining(_ index: Int, seconds: [Double?] = [nil, nil, nil, nil]) -> TimeInterval {
        BookDurationMath.remaining(segmentWords: segmentWords,
                                   segmentSeconds: seconds,
                                   currentWordIndex: index,
                                   estimateSecondsPerWord: 0.3)
    }

    func testAtTheStartRemainingIsTheWholeBook() {
        XCTAssertEqual(remaining(0),
                       BookDurationMath.total(segmentWords: segmentWords,
                                              segmentSeconds: [nil, nil, nil, nil],
                                              estimateSecondsPerWord: 0.3),
                       accuracy: 1e-9)
    }

    func testAtTheEndRemainingIsNothing() {
        XCTAssertEqual(remaining(400), 0, accuracy: 1e-9)
        XCTAssertEqual(remaining(9_999), 0, accuracy: 1e-9)
    }

    /// The head sits half way through the second segment: the rest of that
    /// segment, plus the two after it in full.
    func testTheCurrentSegmentIsPricedByWordPosition() {
        let value = remaining(150, seconds: [10, 20, 30, 40])
        XCTAssertEqual(value, 0.5 * 20 + 30 + 40, accuracy: 1e-9)
    }

    /// Exact where there are measurements, cushioned estimate where there
    /// aren't — in the same figure.
    func testRemainingMixesExactAndEstimatedSegments() {
        let value = remaining(250, seconds: [10, 20, 30, nil])
        XCTAssertEqual(value, 0.5 * 30 + 100 * 0.3 * BookDurationMath.samplingCushion, accuracy: 1e-9)
    }

    /// Whatever the mix, remaining only ever goes down as the head moves
    /// forward. That is the whole complaint this feature answers.
    func testRemainingNeverIncreasesAsTheHeadAdvances() {
        let mixes: [[Double?]] = [[nil, nil, nil, nil], [10, nil, 30, nil], [10, 20, 30, 40]]
        for seconds in mixes {
            var previous = TimeInterval.greatestFiniteMagnitude
            for index in stride(from: 0, through: 400, by: 7) {
                let value = remaining(index, seconds: seconds)
                XCTAssertLessThanOrEqual(value, previous + 1e-9)
                previous = value
            }
        }
    }

    // MARK: - Chapter figures (F3: "chapter ETAs and the whole-book figure both come from it")

    func testAChapterIsTheSumOfItsSegmentsAndKnowsWhetherItIsExact() {
        let segments = orderFixture()
        let seconds: [Double?] = [11, 22, 33, nil, nil, nil]
        let first = BookDurationMath.chapterSeconds(chapter: 0,
                                                    segments: segments,
                                                    segmentSeconds: seconds,
                                                    estimateSecondsPerWord: 0.3)
        XCTAssertEqual(first?.seconds ?? 0, 33, accuracy: 1e-9)
        XCTAssertEqual(first?.isExact, true)

        let second = BookDurationMath.chapterSeconds(chapter: 1,
                                                     segments: segments,
                                                     segmentSeconds: seconds,
                                                     estimateSecondsPerWord: 0.3)
        XCTAssertEqual(second?.seconds ?? 0, 33 + 2 * 0.3 * BookDurationMath.samplingCushion, accuracy: 1e-9)
        XCTAssertEqual(second?.isExact, false)

        XCTAssertNil(BookDurationMath.chapterSeconds(chapter: 9,
                                                     segments: segments,
                                                     segmentSeconds: seconds,
                                                     estimateSecondsPerWord: 0.3))
    }

    // MARK: - Rounding (F5: "round up to the minute")

    func testEveryDisplayedFigureRoundsUp() {
        XCTAssertEqual(BookDurationMath.roundedUpToMinute(1), 60)
        XCTAssertEqual(BookDurationMath.roundedUpToMinute(59.9), 60)
        XCTAssertEqual(BookDurationMath.roundedUpToMinute(60), 60)
        XCTAssertEqual(BookDurationMath.roundedUpToMinute(60.1), 120)
        XCTAssertEqual(BookDurationMath.roundedUpToMinute(0), 0)
        XCTAssertEqual(BookDurationMath.roundedUpToMinute(-5), 0)
        XCTAssertEqual(BookDurationMath.roundedUpToMinute(.nan), 0)
    }

    // MARK: - Rate bucketing (F3)

    func testTheRateBucketIsTheSlidersOwnStep() {
        XCTAssertEqual(BookDurationMath.rateBucket(forMultiplier: 1.0), 190)
        XCTAssertEqual(BookDurationMath.rateBucket(forMultiplier: 2.0), 380)
        // The slider steps in fives, so two positions on it are two buckets…
        XCTAssertNotEqual(BookDurationMath.rateBucket(forMultiplier: RateMapper.multiplier(forWPM: 190)),
                          BookDurationMath.rateBucket(forMultiplier: RateMapper.multiplier(forWPM: 195)))
        // …and anything between them rounds onto one of them.
        XCTAssertEqual(BookDurationMath.rateBucket(forMultiplier: RateMapper.multiplier(forWPM: 191)), 190)
        XCTAssertEqual(BookDurationMath.rateBucket(forMultiplier: RateMapper.multiplier(forWPM: 194)), 195)
    }

    func testTheBucketIsClampedWithTheSlider() {
        XCTAssertEqual(BookDurationMath.rateBucket(forMultiplier: 99),
                       BookDurationMath.rateBucket(forMultiplier: RateMapper.maxMultiplier))
        XCTAssertEqual(BookDurationMath.rateBucket(forMultiplier: 0.001),
                       BookDurationMath.rateBucket(forMultiplier: RateMapper.minMultiplier))
    }

    // MARK: - The scattered sample (F1)

    func testTheSampleIsFiveFiftyWordRunsSpreadOverTheBook() {
        let ranges = BookDurationMath.sampleRanges(totalWords: 3_000)
        XCTAssertEqual(ranges.count, 5)
        XCTAssertTrue(ranges.allSatisfy { $0.count == 50 })
        XCTAssertEqual(ranges.first?.lowerBound, 0)
        XCTAssertEqual(ranges.last?.upperBound, 3_000)
        // Evenly spaced, and in order.
        let starts = ranges.map(\.lowerBound)
        XCTAssertEqual(starts, starts.sorted())
    }

    func testShortBooksSampleWhatThereIs() {
        XCTAssertEqual(BookDurationMath.sampleRanges(totalWords: 30), [0..<30])
        XCTAssertEqual(BookDurationMath.sampleRanges(totalWords: 60), [0..<50])
        XCTAssertEqual(BookDurationMath.sampleRanges(totalWords: 120), [0..<50, 70..<120])
        XCTAssertTrue(BookDurationMath.sampleRanges(totalWords: 0).isEmpty)
    }

    // MARK: - The cache (F3)

    private func table(segmentCount: Int = 4) -> BookDurationTable {
        BookDurationTable(contentVersion: ContentCache.version, contentLength: 1_000, segmentCount: segmentCount)
    }

    func testAnEntryRoundTripsThroughJSONWithItsHolesIntact() throws {
        var table = self.table()
        var entry = BookDurationEntry(voice: "com.apple.voice.test", rateBucket: 190, segmentCount: 4)
        entry.segmentSeconds[0] = 12.5
        entry.segmentSeconds[2] = 30
        entry.sampledSecondsPerWord = 0.31
        table.upsert(entry)

        let data = try JSONEncoder().encode(table)
        let decoded = try JSONDecoder().decode(BookDurationTable.self, from: data)
        XCTAssertEqual(decoded, table)
        let restored = try XCTUnwrap(decoded.entry(voice: "com.apple.voice.test", rateBucket: 190))
        XCTAssertEqual(restored.segmentSeconds[0], 12.5)
        XCTAssertNil(restored.segmentSeconds[1])
        XCTAssertEqual(restored.renderedSegmentCount, 2)
        XCTAssertFalse(restored.isComplete)
    }

    func testAnEntryIsCompleteOnlyWhenEverySegmentIsMeasured() {
        var entry = BookDurationEntry(voice: "v", rateBucket: 190, segmentCount: 2)
        XCTAssertFalse(entry.isComplete)
        entry.segmentSeconds = [1, nil]
        XCTAssertFalse(entry.isComplete)
        entry.segmentSeconds = [1, 2]
        XCTAssertTrue(entry.isComplete)
        // A book with no segments is not "complete", it is unloaded.
        XCTAssertFalse(BookDurationEntry(voice: "v", rateBucket: 190, segmentCount: 0).isComplete)
    }

    /// The invalidation rules, one by one. Every measurement in the file was
    /// taken against a specific parse of a specific book; if any of that moved,
    /// so did every offset the segments are cut at.
    func testTheCacheIsInvalidatedByAnythingThatMovesTheText() {
        let table = self.table()
        XCTAssertTrue(table.isValid(contentVersion: ContentCache.version, contentLength: 1_000, segmentCount: 4))
        XCTAssertFalse(table.isValid(contentVersion: ContentCache.version + 1, contentLength: 1_000, segmentCount: 4))
        XCTAssertFalse(table.isValid(contentVersion: ContentCache.version, contentLength: 1_001, segmentCount: 4))
        XCTAssertFalse(table.isValid(contentVersion: ContentCache.version, contentLength: 1_000, segmentCount: 5))
    }

    func testAnEntryWhoseSegmentArrayDoesNotFitIsRejected() {
        var table = self.table(segmentCount: 4)
        table.entries.append(BookDurationEntry(voice: "v", rateBucket: 190, segmentCount: 3))
        XCTAssertFalse(table.isValid(contentVersion: ContentCache.version, contentLength: 1_000, segmentCount: 4))
    }

    func testAFileFromAnOlderSchemaIsRejected() {
        var table = self.table()
        table.version = BookDurationTable.version - 1
        XCTAssertFalse(table.isValid(contentVersion: ContentCache.version, contentLength: 1_000, segmentCount: 4))
    }

    func testUpsertReplacesTheEntryForAKeyRatherThanAddingASecond() {
        var table = self.table()
        table.upsert(BookDurationEntry(voice: "v", rateBucket: 190, segmentCount: 4))
        var updated = BookDurationEntry(voice: "v", rateBucket: 190, segmentCount: 4)
        updated.segmentSeconds[0] = 7
        table.upsert(updated)
        XCTAssertEqual(table.entries.count, 1)
        XCTAssertEqual(table.entry(voice: "v", rateBucket: 190)?.segmentSeconds[0], 7)
        // A different speed is a different key, never a replacement.
        table.upsert(BookDurationEntry(voice: "v", rateBucket: 195, segmentCount: 4))
        XCTAssertEqual(table.entries.count, 2)
    }

    func testBrowsingTheVoiceCatalogueDoesNotGrowTheFileWithoutBound() {
        var table = self.table()
        for index in 0..<(BookDurationTable.maxEntries + 10) {
            table.upsert(BookDurationEntry(voice: "voice-\(index)", rateBucket: 190, segmentCount: 4))
        }
        XCTAssertEqual(table.entries.count, BookDurationTable.maxEntries)
    }

    /// F4: a speed change is re-priced from *this voice's* other measurements,
    /// and from no one else's.
    func testTheNearestEntryIsNeverAnotherVoices() {
        var table = self.table()
        var mine = BookDurationEntry(voice: "mine", rateBucket: 240, segmentCount: 4)
        mine.sampledSecondsPerWord = 0.25
        var theirs = BookDurationEntry(voice: "theirs", rateBucket: 195, segmentCount: 4)
        theirs.sampledSecondsPerWord = 0.1
        table.upsert(mine)
        table.upsert(theirs)

        XCTAssertEqual(table.nearestEntry(voice: "mine", excludingRateBucket: 190)?.rateBucket, 240)
        XCTAssertNil(table.nearestEntry(voice: "nobody", excludingRateBucket: 190))
        // An entry with nothing measured in it is not worth scaling from.
        table.upsert(BookDurationEntry(voice: "empty", rateBucket: 240, segmentCount: 4))
        XCTAssertNil(table.nearestEntry(voice: "empty", excludingRateBucket: 190))
    }

    func testACompletelyRenderedEntryIsPreferredToACloserButSampledOne() {
        var table = self.table()
        var near = BookDurationEntry(voice: "v", rateBucket: 195, segmentCount: 4)
        near.sampledSecondsPerWord = 0.3
        var far = BookDurationEntry(voice: "v", rateBucket: 400, segmentCount: 4)
        far.segmentSeconds = [1, 2, 3, 4]
        table.upsert(near)
        table.upsert(far)
        XCTAssertEqual(table.nearestEntry(voice: "v", excludingRateBucket: 190)?.rateBucket, 400)
    }

    // MARK: - The cache on disk

    private func directory(_ name: String) throws -> URL {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("HearsayDurationTests/\(name)-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: url) }
        return url
    }

    func testTheTableRoundTripsThroughTheCacheDirectory() throws {
        let directory = try self.directory("Durations")
        let id = UUID()
        var table = self.table()
        table.upsert(BookDurationEntry(voice: "v", rateBucket: 190, segmentCount: 4))
        XCTAssertTrue(DurationCache.save(table, id: id, in: directory))
        XCTAssertEqual(DurationCache.load(id: id, in: directory), table)

        DurationCache.remove(id: id, in: directory)
        XCTAssertNil(DurationCache.load(id: id, in: directory))
    }

    func testUnreadableCacheFilesAreDiscardedRatherThanThrown() throws {
        let directory = try self.directory("Durations")
        let id = UUID()
        try "not json".write(to: DurationCache.url(for: id, in: directory), atomically: true, encoding: .utf8)
        XCTAssertNil(DurationCache.load(id: id, in: directory))
        XCTAssertFalse(FileManager.default.fileExists(atPath: DurationCache.url(for: id, in: directory).path))
    }

    func testSweepRemovesOrphanedDurationFilesOnly() throws {
        let directory = try self.directory("Durations")
        let live = UUID()
        let dead = UUID()
        try "{}".write(to: DurationCache.url(for: live, in: directory), atomically: true, encoding: .utf8)
        try "{}".write(to: DurationCache.url(for: dead, in: directory), atomically: true, encoding: .utf8)
        try "{}".write(to: directory.appendingPathComponent("not-a-uuid.json"), atomically: true, encoding: .utf8)

        XCTAssertEqual(DurationCache.sweep(keeping: [live], in: directory, grace: 0), 1)
        XCTAssertNotNil(try? Data(contentsOf: DurationCache.url(for: live, in: directory)))
        XCTAssertNil(try? Data(contentsOf: DurationCache.url(for: dead, in: directory)))
        XCTAssertNotNil(try? Data(contentsOf: directory.appendingPathComponent("not-a-uuid.json")))
        // Freshly written files are spared, exactly as the content cache's are.
        XCTAssertEqual(DurationCache.sweep(keeping: [], in: directory), 0)
    }
}
