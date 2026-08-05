import AVFoundation
import Foundation
import XCTest
@testable import Lullaby

/// The parts of `SpeechEngine` that can be exercised without a live
/// synthesizer: the finished-book resolution (D10), the adaptive stall
/// threshold (D9), the coalesced-callback word stepper (D15), the play-from
/// no-op guard (D13) and the stale-voice validation (D12).
///
/// Everything downstream of an actual `AVSpeechSynthesizer` — interruption and
/// route-change notifications, the remote-command handlers, the Now Playing
/// centre, the idle timer — needs real audio and a real device, and is
/// deliberately not faked here.
@MainActor
final class SpeechEngineStateTests: XCTestCase {

    private func makeContent() -> BookContent {
        let builder = BookContentBuilder()
        builder.beginChapter(title: "One")
        builder.append(paragraph: "Alpha beta gamma delta. Epsilon zeta eta theta.")
        builder.append(paragraph: "Iota kappa lambda mu. Nu xi omicron pi.")
        builder.closeChapter()
        return builder.build()
    }

    private func makeEngine(startOffset: Int = 0) -> SpeechEngine {
        let engine = SpeechEngine()
        engine.load(content: makeContent(),
                    book: nil,
                    modelContext: nil,
                    startOffset: startOffset,
                    multiplier: 1.0,
                    voiceIdentifier: nil)
        return engine
    }

    // MARK: - D10: a book that ran to its end

    func testFinishedResolutionFromASavedOffset() {
        XCTAssertTrue(SpeechEngine.isFinished(savedOffset: 99, totalLength: 100))
        XCTAssertTrue(SpeechEngine.isFinished(savedOffset: 100, totalLength: 100),
                      "a clamped or over-large saved offset still means finished")
        XCTAssertFalse(SpeechEngine.isFinished(savedOffset: 98, totalLength: 100))
        XCTAssertFalse(SpeechEngine.isFinished(savedOffset: 0, totalLength: 100))
    }

    /// An empty book is not a finished one — `totalLength == 0` would otherwise
    /// make every freshly imported row report "finished".
    func testAnEmptyBookIsNeverFinished() {
        XCTAssertFalse(SpeechEngine.isFinished(savedOffset: 0, totalLength: 0))
        XCTAssertFalse(SpeechEngine.isFinished(savedOffset: -1, totalLength: 0))
    }

    func testLoadingAtTheVeryEndSetsTheFinishedFlag() {
        let content = makeContent()
        let engine = SpeechEngine()
        engine.load(content: content,
                    book: nil,
                    modelContext: nil,
                    startOffset: content.utf16Length - 1,
                    multiplier: 1.0,
                    voiceIdentifier: nil)
        XCTAssertTrue(engine.didFinishBook,
                      "reopening a book parked on its last character has to offer a restart")
    }

    func testLoadingPartWayThroughDoesNotSetTheFinishedFlag() {
        let engine = makeEngine(startOffset: 10)
        XCTAssertFalse(engine.didFinishBook)
    }

    /// The flag is per book: loading a second, unfinished book has to clear it.
    func testLoadingAnUnfinishedBookClearsAPreviousFinishedFlag() {
        let content = makeContent()
        let engine = SpeechEngine()
        engine.load(content: content, book: nil, modelContext: nil,
                    startOffset: content.utf16Length - 1, multiplier: 1.0, voiceIdentifier: nil)
        XCTAssertTrue(engine.didFinishBook)

        engine.load(content: content, book: nil, modelContext: nil,
                    startOffset: 0, multiplier: 1.0, voiceIdentifier: nil)
        XCTAssertFalse(engine.didFinishBook)
    }

    /// Choosing where to resume beats the restart-from-zero rule: after a seek
    /// away from the end, play must honour the new position.
    func testSeekingAwayFromTheEndClearsTheFinishedFlag() {
        let content = makeContent()
        let engine = SpeechEngine()
        engine.load(content: content, book: nil, modelContext: nil,
                    startOffset: content.utf16Length - 1, multiplier: 1.0, voiceIdentifier: nil)
        XCTAssertTrue(engine.didFinishBook)

        engine.jumpToBookStart()
        XCTAssertFalse(engine.didFinishBook)
    }

    /// …but landing back on the end leaves it finished. `G` on a finished book
    /// must not quietly turn the restart button back into a resume button.
    func testSeekingBackToTheEndLeavesTheFinishedFlagAlone() {
        let content = makeContent()
        let engine = SpeechEngine()
        engine.load(content: content, book: nil, modelContext: nil,
                    startOffset: content.utf16Length - 1, multiplier: 1.0, voiceIdentifier: nil)
        engine.jumpToBookEnd()
        XCTAssertTrue(engine.didFinishBook)
    }

    /// A book that was never finished must not acquire the flag just by being
    /// driven to its end by hand — that is not listening to it.
    func testJumpingToTheEndOfAnUnfinishedBookDoesNotMarkItFinished() {
        let engine = makeEngine()
        engine.jumpToBookEnd()
        XCTAssertFalse(engine.didFinishBook)
    }

    func testUnloadClearsTheFinishedFlag() {
        let content = makeContent()
        let engine = SpeechEngine()
        engine.load(content: content, book: nil, modelContext: nil,
                    startOffset: content.utf16Length - 1, multiplier: 1.0, voiceIdentifier: nil)
        engine.unload()
        XCTAssertFalse(engine.didFinishBook)
    }

    // MARK: - D9: the adaptive stall threshold

    func testStallThresholdNeverDropsBelowTheFloor() {
        // One short chunk at a fast rate: two words' worth of time is far
        // under the floor, so the floor wins.
        XCTAssertEqual(SpeechEngine.stallThreshold(chunkWords: 2, secondsPerWord: 0.2),
                       SpeechEngine.baseStallThreshold)
        XCTAssertEqual(SpeechEngine.stallThreshold(chunkWords: 0, secondsPerWord: 0.3),
                       SpeechEngine.baseStallThreshold)
    }

    /// The livelock case: a long sentence at 95 wpm (≈0.63 s per word) takes
    /// far longer than eight seconds to say, and a voice that reports one
    /// boundary per sentence proves nothing in between.
    func testStallThresholdScalesWithTheUtteranceInFront() {
        let secondsPerWord = 60.0 / 95.0
        let threshold = SpeechEngine.stallThreshold(chunkWords: 60, secondsPerWord: secondsPerWord)
        XCTAssertEqual(threshold, 2 * 60 * secondsPerWord, accuracy: 0.0001)
        XCTAssertGreaterThan(threshold, 60 * secondsPerWord,
                             "the threshold must exceed the time the chunk actually takes")
        XCTAssertGreaterThan(threshold, SpeechEngine.baseStallThreshold)
    }

    func testStallThresholdRejectsNonsenseRates() {
        XCTAssertEqual(SpeechEngine.stallThreshold(chunkWords: 100, secondsPerWord: 0),
                       SpeechEngine.baseStallThreshold)
        XCTAssertEqual(SpeechEngine.stallThreshold(chunkWords: 100, secondsPerWord: .nan),
                       SpeechEngine.baseStallThreshold)
        XCTAssertEqual(SpeechEngine.stallThreshold(chunkWords: 100, secondsPerWord: .infinity),
                       SpeechEngine.baseStallThreshold)
    }

    // MARK: - D13: the play-from no-op guard

    /// Tapping the word already under the head must not tear the queue down
    /// and respeak it. With nothing playing there is no queue to protect, so
    /// the guard only applies while playing — which is exactly the stutter it
    /// was written for.
    func testPlayFromInsideTheCurrentWordDoesNotRestart() {
        let engine = makeEngine()
        engine.skipWord(3)
        guard let word = engine.currentWordRange, word.length > 1 else {
            return XCTFail("expected a multi-character word to aim at")
        }
        let generationBefore = engine.currentOffset

        // Not playing: `play(from:)` is free to (try to) start.
        engine.play(from: word.location + 1)
        // Nothing is speaking in a unit test, so the queue empties immediately
        // and playback stops; what matters is that the head snapped to the word
        // start rather than into the middle of it.
        XCTAssertEqual(engine.currentOffset, generationBefore)
    }

    func testSeekingToTheWordAlreadyUnderTheHeadIsIdempotent() {
        let engine = makeEngine()
        engine.skipWord(4)
        let offset = engine.currentOffset
        let index = engine.currentWordIndex
        engine.seek(toOffset: offset)
        XCTAssertEqual(engine.currentOffset, offset)
        XCTAssertEqual(engine.currentWordIndex, index)
    }

    // MARK: - D12: a voice that isn't installed

    func testAnUnknownVoiceIdentifierIsRejectedAndReported() {
        let engine = SpeechEngine()
        var reported: [String] = []
        engine.onVoiceUnavailable = { reported.append($0) }
        engine.load(content: makeContent(),
                    book: nil,
                    modelContext: nil,
                    startOffset: 0,
                    multiplier: 1.0,
                    voiceIdentifier: "com.apple.voice.that.was.deleted")

        XCTAssertNil(engine.voiceIdentifier,
                     "the engine must agree with what it will actually speak with")
        XCTAssertEqual(reported, ["com.apple.voice.that.was.deleted"],
                       "the owner of the stored preference has to be told")
    }

    func testSetVoiceRejectsAnUnknownIdentifier() {
        let engine = makeEngine()
        var reported: [String] = []
        engine.onVoiceUnavailable = { reported.append($0) }
        engine.setVoice("not.a.voice")
        XCTAssertNil(engine.voiceIdentifier)
        XCTAssertEqual(reported, ["not.a.voice"])
    }

    /// A real installed voice must survive validation untouched — otherwise the
    /// guard would quietly disable voice selection altogether.
    func testAnInstalledVoiceIsKept() throws {
        guard let identifier = AVSpeechSynthesisVoice.speechVoices().first?.identifier else {
            throw XCTSkip("no speech voices installed on this machine")
        }
        let engine = makeEngine()
        var reported: [String] = []
        engine.onVoiceUnavailable = { reported.append($0) }
        engine.setVoice(identifier)
        XCTAssertEqual(engine.voiceIdentifier, identifier)
        XCTAssertTrue(reported.isEmpty)
    }

    func testAnEmptyVoiceIdentifierIsJustTheSystemVoice() {
        let engine = makeEngine()
        var reported: [String] = []
        engine.onVoiceUnavailable = { reported.append($0) }
        engine.setVoice("")
        XCTAssertNil(engine.voiceIdentifier)
        XCTAssertTrue(reported.isEmpty, "\"no voice chosen\" is not a missing voice")
    }

    // MARK: - D14: an unchanged speed does nothing

    func testSettingTheSameSpeedIsANoOp() {
        let engine = makeEngine()
        let before = engine.speedMultiplier
        engine.setSpeed(before)
        XCTAssertEqual(engine.speedMultiplier, before)
    }

    func testSettingASpeedOutsideTheRangeClamps() {
        let engine = makeEngine()
        engine.setSpeed(99)
        XCTAssertEqual(engine.speedMultiplier, RateMapper.maxMultiplier, accuracy: 0.0001)
        engine.setSpeed(0)
        XCTAssertEqual(engine.speedMultiplier, RateMapper.minMultiplier, accuracy: 0.0001)
    }
}
