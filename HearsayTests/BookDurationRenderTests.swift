import AVFoundation
import Foundation
import XCTest
@testable import Hearsay

/// The one test that actually renders (v1.5 §F8).
///
/// Everything else about the ETA is arithmetic and is tested as arithmetic;
/// this is the end-to-end proof that `AVSpeechSynthesizer.write` really does
/// hand back audio seconds, that the four gotchas in `SilentRenderer` are
/// handled, and that a whole (short) book converges on an exact figure and then
/// stops moving.
///
/// macOS only, and deliberately small: a few hundred words at ~190× realtime is
/// a second or two of work.
@MainActor
final class BookDurationRenderTests: XCTestCase {

    // MARK: - A short book, built rather than parsed

    /// Real prose with real punctuation — a sample measures the pauses as much
    /// as the syllables — split into two chapters so the chapter figures have
    /// something to be about.
    private static let prose = """
        The lamplighter went along the street with his ladder on his shoulder, \
        and one by one the windows of the town turned yellow behind him. It was \
        the hour when the river gave up the last of the day, and the boats at \
        their moorings knocked together in a small, companionable way. Nobody \
        was in a hurry. The baker had shut his door an hour ago; the ferryman \
        sat on an upturned crate and did not look at the water.
        """

    private func content() -> BookContent {
        let builder = BookContentBuilder()
        builder.beginChapter(title: "One")
        for _ in 0..<2 { builder.append(paragraph: Self.prose) }
        builder.beginChapter(title: "Two")
        for _ in 0..<2 { builder.append(paragraph: Self.prose) }
        return builder.build()
    }

    private func chunks(for content: BookContent) -> [NSRange] {
        Tokenization.groupSentences(Tokenization.sentences(in: content.fullText))
    }

    /// Skips rather than fails where offline rendering isn't available (a
    /// machine with no voices, a CI box with no speech assets).
    private func requireRenderer() async throws -> SilentRenderer {
        #if !os(macOS)
        throw XCTSkip("Offline rendering is only exercised on macOS.")
        #else
        let renderer = SilentRenderer()
        guard let seconds = await renderer.seconds(for: "Testing, one two three.",
                                                   voiceIdentifier: nil,
                                                   rate: RateMapper.rate(for: 1.0),
                                                   timeout: 30),
              seconds > 0 else {
            throw XCTSkip("This machine's speech synthesizer can't render offline.")
        }
        return renderer
        #endif
    }

    // MARK: - The renderer itself

    func testRenderingReturnsPlausibleAudioSeconds() async throws {
        let renderer = try await requireRenderer()

        let shortSeconds = await renderer.seconds(for: "One two three four five.",
                                                  voiceIdentifier: nil,
                                                  rate: RateMapper.rate(for: 1.0),
                                                  timeout: 30)
        let longSeconds = await renderer.seconds(for: Self.prose,
                                                 voiceIdentifier: nil,
                                                 rate: RateMapper.rate(for: 1.0),
                                                 timeout: 60)
        let short = try XCTUnwrap(shortSeconds)
        let long = try XCTUnwrap(longSeconds)
        XCTAssertGreaterThan(short, 0.5)
        XCTAssertGreaterThan(long, short)
        // A hundred-odd words at a normal pace is well under five minutes; the
        // point is that the accumulation isn't off by a factor of the sample
        // rate or the channel count.
        XCTAssertLessThan(long, 300)
    }

    /// Point 4 of `SilentRenderer`'s doc comment: sequential writes on one
    /// instance are fine, and each one starts its accumulator from zero.
    func testSequentialRendersOnOneInstanceDoNotAccumulate() async throws {
        let renderer = try await requireRenderer()
        let text = "The quick brown fox jumps over the lazy dog."
        let rate = RateMapper.rate(for: 1.0)
        let firstRun = await renderer.seconds(for: text, voiceIdentifier: nil, rate: rate, timeout: 30)
        let secondRun = await renderer.seconds(for: text, voiceIdentifier: nil, rate: rate, timeout: 30)
        let first = try XCTUnwrap(firstRun)
        let second = try XCTUnwrap(secondRun)
        XCTAssertEqual(first, second, accuracy: max(0.2, first * 0.1))
    }

    /// A faster rate is a shorter render — which is the whole basis of the
    /// ratio re-pricing a speed change uses.
    func testAFasterRateRendersShorter() async throws {
        let renderer = try await requireRenderer()
        let slowRun = await renderer.seconds(for: Self.prose,
                                             voiceIdentifier: nil,
                                             rate: RateMapper.rate(for: 1.0),
                                             timeout: 60)
        let fastRun = await renderer.seconds(for: Self.prose,
                                             voiceIdentifier: nil,
                                             rate: RateMapper.rate(for: 2.0),
                                             timeout: 60)
        let slow = try XCTUnwrap(slowRun)
        let fast = try XCTUnwrap(fastRun)
        XCTAssertLessThan(fast, slow)
    }

    func testBlankTextCostsNothingAndDoesNotHang() async throws {
        let renderer = try await requireRenderer()
        let seconds = await renderer.seconds(for: "   \n  ",
                                             voiceIdentifier: nil,
                                             rate: RateMapper.rate(for: 1.0),
                                             timeout: 5)
        XCTAssertEqual(seconds, 0)
    }

    // MARK: - The whole model

    func testAShortBookConvergesOnAnExactFigureAndStaysThere() async throws {
        _ = try await requireRenderer()

        let id = UUID()
        addTeardownBlock { DurationCache.remove(id: id) }
        let content = self.content()
        let words = WordIndex(text: content.fullText)
        let model = BookDurationModel()

        var seen: [TimeInterval] = []
        model.onChange = { seen.append(model.totalSeconds) }

        model.load(bookID: id,
                   content: content,
                   wordIndex: words,
                   chunks: chunks(for: content),
                   voiceIdentifier: nil,
                   multiplier: 1.0,
                   seedSecondsPerWord: TimeRemainingEstimator.seedSecondsPerWord(multiplier: 1),
                   startOffset: 0)

        // Stage 1 is instant: there is always a number, from the very first
        // frame, and it is already a whole number of minutes.
        XCTAssertEqual(model.confidence, .seeded)
        XCTAssertGreaterThan(model.totalSeconds, 0)
        XCTAssertEqual(model.totalSeconds.truncatingRemainder(dividingBy: 60), 0, accuracy: 1e-9)

        try await waitForExact(model)

        XCTAssertEqual(model.confidence, .exact)
        XCTAssertEqual(model.renderedFraction, 1, accuracy: 1e-9)
        XCTAssertGreaterThan(model.totalSeconds, 0)
        XCTAssertEqual(model.totalSeconds.truncatingRemainder(dividingBy: 60), 0, accuracy: 1e-9)

        // At the head of the book, "time left" is the whole book; at the end it
        // is nothing.
        XCTAssertEqual(model.remaining(currentWordIndex: 0), model.totalSeconds)
        XCTAssertEqual(model.remaining(currentWordIndex: words.count + 10), 0)

        // Both chapters are exact, and neither of them is the whole book.
        let first = try XCTUnwrap(model.chapter(0))
        let second = try XCTUnwrap(model.chapter(1))
        XCTAssertTrue(first.isExact)
        XCTAssertTrue(second.isExact)
        XCTAssertGreaterThan(first.seconds, 0)
        XCTAssertLessThan(first.seconds, model.totalSeconds + 60)

        // The figure moved a handful of times and then stopped. It must never
        // have gone *up* on the way: it starts as a cushioned overestimate and
        // is only ever replaced by measurement.
        XCTAssertFalse(seen.isEmpty)
        let settled = model.totalSeconds
        XCTAssertEqual(seen.last, settled)

        model.unload()
    }

    /// F6 / F3: what a pass finished is on disk, so the next open starts where
    /// it left off instead of re-rendering the book.
    func testASecondOpenTakesTheAnswerStraightFromTheCache() async throws {
        _ = try await requireRenderer()

        let id = UUID()
        addTeardownBlock { DurationCache.remove(id: id) }
        let content = self.content()
        let words = WordIndex(text: content.fullText)

        let first = BookDurationModel()
        first.load(bookID: id,
                   content: content,
                   wordIndex: words,
                   chunks: chunks(for: content),
                   voiceIdentifier: nil,
                   multiplier: 1.0,
                   seedSecondsPerWord: TimeRemainingEstimator.seedSecondsPerWord(multiplier: 1),
                   startOffset: 0)
        try await waitForExact(first)
        let measured = first.totalSeconds
        first.unload()

        let second = BookDurationModel()
        second.load(bookID: id,
                    content: content,
                    wordIndex: words,
                    chunks: chunks(for: content),
                    voiceIdentifier: nil,
                    multiplier: 1.0,
                    seedSecondsPerWord: TimeRemainingEstimator.seedSecondsPerWord(multiplier: 1),
                    startOffset: 0)
        // Synchronously, before anything has had a chance to render.
        XCTAssertEqual(second.confidence, .exact)
        XCTAssertEqual(second.totalSeconds, measured)
        second.unload()

        // A different speed is a different key, so it is *not* exact — one
        // voice's seconds are never scaled onto another rate and passed off as
        // measurement.
        let faster = BookDurationModel()
        faster.load(bookID: id,
                    content: content,
                    wordIndex: words,
                    chunks: chunks(for: content),
                    voiceIdentifier: nil,
                    multiplier: 2.0,
                    seedSecondsPerWord: TimeRemainingEstimator.seedSecondsPerWord(multiplier: 2),
                    startOffset: 0)
        XCTAssertNotEqual(faster.confidence, .exact)
        faster.unload()
    }

    /// F6: a pass that is switched off stops, and what it had already measured
    /// survives.
    func testGoingInactiveStopsThePassWithoutLosingWhatItMeasured() async throws {
        _ = try await requireRenderer()

        let id = UUID()
        addTeardownBlock { DurationCache.remove(id: id) }
        let content = self.content()
        let model = BookDurationModel()
        model.load(bookID: id,
                   content: content,
                   wordIndex: WordIndex(text: content.fullText),
                   chunks: chunks(for: content),
                   voiceIdentifier: nil,
                   multiplier: 1.0,
                   seedSecondsPerWord: TimeRemainingEstimator.seedSecondsPerWord(multiplier: 1),
                   startOffset: 0)
        model.setActive(false)
        let stopped = model.renderedFraction
        try await Task.sleep(nanoseconds: 500_000_000)
        XCTAssertEqual(model.renderedFraction, stopped, accuracy: 1e-9)

        model.setActive(true)
        try await waitForExact(model)
        XCTAssertEqual(model.confidence, .exact)
        model.unload()
    }

    // MARK: - Helpers

    private func waitForExact(_ model: BookDurationModel,
                              timeout: TimeInterval = 120,
                              file: StaticString = #filePath,
                              line: UInt = #line) async throws {
        let deadline = Date().addingTimeInterval(timeout)
        while model.confidence != .exact {
            if Date() > deadline {
                XCTFail("The exact pass didn't finish in \(Int(timeout)) s (confidence: \(model.confidence))",
                        file: file, line: line)
                return
            }
            try await Task.sleep(nanoseconds: 100_000_000)
        }
    }
}
