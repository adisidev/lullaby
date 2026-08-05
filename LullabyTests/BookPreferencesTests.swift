import Foundation
import XCTest
@testable import Lullaby

/// Per-book voice and speed (v1.5 §G3). The model half: what a book falls back
/// to when it has no preference of its own, and the fact that a card prices a
/// book at the speed that book will actually be read at.
final class BookPreferencesTests: XCTestCase {

    func testABookWithNoPreferenceUsesTheGlobalDefault() {
        let book = Book(title: "Moby Dick")
        XCTAssertNil(book.preferredVoiceIdentifier)
        XCTAssertNil(book.preferredSpeedMultiplier)
        XCTAssertEqual(book.speedMultiplier(default: 1.75), 1.75, accuracy: 0.0001)
    }

    func testABookWithAPreferenceIgnoresTheGlobalDefault() {
        let book = Book(title: "A dense manual", preferredSpeedMultiplier: 0.8)
        XCTAssertEqual(book.speedMultiplier(default: 2.5), 0.8, accuracy: 0.0001)
    }

    /// A stored multiplier from another device — or from a future slider range
    /// — must not escape the range the engine accepts.
    func testAStoredSpeedIsClampedToTheSliderRange() {
        let fast = Book(preferredSpeedMultiplier: 99)
        XCTAssertEqual(fast.speedMultiplier(default: 1), RateMapper.maxMultiplier, accuracy: 0.0001)
        let slow = Book(preferredSpeedMultiplier: 0.001)
        XCTAssertEqual(slow.speedMultiplier(default: 1), RateMapper.minMultiplier, accuracy: 0.0001)
    }

    /// The library card must show the figure the reader will show, so the
    /// estimate is priced at the book's own speed when it has one.
    func testTheCardEstimateUsesTheBooksOwnSpeed() {
        let book = Book(totalLength: 1_000, totalWords: 1_000)
        let atGlobal = book.estimatedSecondsRemaining(multiplier: 1.0)

        book.preferredSpeedMultiplier = 2.0
        let atOwn = book.estimatedSecondsRemaining(multiplier: 1.0)
        XCTAssertEqual(atOwn, atGlobal / 2, accuracy: 0.5,
                       "twice the speed is half the time, whatever the global default says")
    }

    func testAVoicePreferenceIsJustAnIdentifier() {
        let book = Book(preferredVoiceIdentifier: "com.apple.voice.compact.en-GB.Daniel")
        XCTAssertEqual(book.preferredVoiceIdentifier, "com.apple.voice.compact.en-GB.Daniel")
        book.preferredVoiceIdentifier = nil
        XCTAssertNil(book.preferredVoiceIdentifier, "clearing it falls back to the global voice")
    }
}
