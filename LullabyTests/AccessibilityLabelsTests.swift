import Foundation
import XCTest
@testable import Lullaby

/// The wording VoiceOver actually says (v1.5 §G5). The screen shows "42% ·
/// ~1h 10m left"; read aloud that is "forty-two percent tilde one h ten m
/// left", which is why every spoken figure is built by a function that can be
/// checked here.
final class AccessibilityLabelsTests: XCTestCase {

    // MARK: - Durations

    func testDurationsAreSpelledOut() {
        XCTAssertEqual(DurationFormatter.spoken(4_200), "1 hour 10 minutes")
        XCTAssertEqual(DurationFormatter.spoken(7_200), "2 hours")
        XCTAssertEqual(DurationFormatter.spoken(420), "7 minutes")
        XCTAssertEqual(DurationFormatter.spoken(60), "1 minute")
    }

    /// The one case the visible string cheats on ("~1m left"): under a minute
    /// is said, not rounded up into a lie.
    func testUnderAMinuteSaysSo() {
        XCTAssertEqual(DurationFormatter.spoken(20), "less than a minute")
        XCTAssertEqual(DurationFormatter.spoken(3_600), "1 hour")
    }

    func testNothingLeftIsNotAnEmptyString() {
        XCTAssertEqual(DurationFormatter.spoken(0), "no time")
        XCTAssertEqual(DurationFormatter.spoken(-5), "no time")
        XCTAssertEqual(DurationFormatter.spoken(.infinity), "no time")
    }

    // MARK: - The progress slider

    func testTheProgressValueIsAPercentageAndATimeLeft() {
        XCTAssertEqual(ReadingLabels.progressValue(progress: 0.42, secondsRemaining: 4_200),
                       "42 percent, 1 hour 10 minutes left")
    }

    func testAFinishedBookDropsTheTimeLeft() {
        XCTAssertEqual(ReadingLabels.progressValue(progress: 1, secondsRemaining: 0), "100 percent")
    }

    func testTheProgressValueClampsRatherThanReportingNonsense() {
        XCTAssertEqual(ReadingLabels.progressValue(progress: 1.4, secondsRemaining: 0), "100 percent")
        XCTAssertEqual(ReadingLabels.progressValue(progress: -0.2, secondsRemaining: 0), "0 percent")
    }

    // MARK: - Library cards

    func testACardNamesItsAuthor() {
        XCTAssertEqual(ReadingLabels.card(title: "Moby Dick",
                                          author: "Herman Melville",
                                          subtitle: "42 percent, about 3 hours left"),
                       "Moby Dick, by Herman Melville. 42 percent, about 3 hours left")
    }

    func testACardWithNoAuthorDoesNotSayByNobody() {
        XCTAssertEqual(ReadingLabels.card(title: "Scan 004", author: "  ", subtitle: "0 percent"),
                       "Scan 004. 0 percent")
        XCTAssertEqual(ReadingLabels.card(title: "Scan 004", author: "", subtitle: ""), "Scan 004")
    }

    // MARK: - The speed slider

    /// "240 wpm" is read as three letters; the slider's value is the one number
    /// a VoiceOver user adjusts by ear.
    func testTheSpeedIsSpokenAsWordsAMinute() {
        XCTAssertEqual(RateMapper.spokenWPM(240), "240 words a minute")
        XCTAssertEqual(RateMapper.spokenWPM(190.4), "190 words a minute")
    }

    func testTheSpokenSpeedIsClampedToTheSliderRange() {
        XCTAssertEqual(RateMapper.spokenWPM(10_000),
                       "\(Int(RateMapper.maxWPM.rounded())) words a minute")
        XCTAssertEqual(RateMapper.spokenWPM(1),
                       "\(Int(RateMapper.minWPM.rounded())) words a minute")
    }
}
