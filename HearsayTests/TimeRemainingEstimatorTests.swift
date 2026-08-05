import XCTest
@testable import Hearsay

final class TimeRemainingEstimatorTests: XCTestCase {

    func testSeedMatchesNominalWordsPerMinute() {
        XCTAssertEqual(TimeRemainingEstimator.seedSecondsPerWord(multiplier: 1.0),
                       60.0 / 190.0, accuracy: 1e-9)
        XCTAssertEqual(TimeRemainingEstimator.seedSecondsPerWord(multiplier: 2.0),
                       60.0 / 380.0, accuracy: 1e-9)

        let estimator = TimeRemainingEstimator(multiplier: 1.5)
        XCTAssertEqual(estimator.secondsPerWord,
                       TimeRemainingEstimator.seedSecondsPerWord(multiplier: 1.5), accuracy: 1e-9)
        XCTAssertFalse(estimator.isCalibrated)
    }

    func testFirstSampleOnlyStartsTheClock() {
        let estimator = TimeRemainingEstimator()
        let seed = estimator.secondsPerWord
        estimator.noteWordBoundary(at: Date(timeIntervalSinceReferenceDate: 0))
        XCTAssertEqual(estimator.secondsPerWord, seed, accuracy: 1e-9)
        XCTAssertFalse(estimator.isCalibrated)
    }

    func testEWMAUpdate() {
        let estimator = TimeRemainingEstimator()
        let seed = estimator.secondsPerWord
        let t0 = Date(timeIntervalSinceReferenceDate: 0)
        estimator.noteWordBoundary(at: t0)
        estimator.noteWordBoundary(at: t0.addingTimeInterval(0.4))

        let alpha = TimeRemainingEstimator.alpha
        XCTAssertEqual(estimator.secondsPerWord, alpha * 0.4 + (1 - alpha) * seed, accuracy: 1e-9)
        XCTAssertTrue(estimator.isCalibrated)
    }

    func testSampleIsDividedByWordsAdvanced() {
        let estimator = TimeRemainingEstimator()
        let seed = estimator.secondsPerWord
        let t0 = Date(timeIntervalSinceReferenceDate: 0)
        estimator.noteWordBoundary(at: t0)
        estimator.noteWordBoundary(at: t0.addingTimeInterval(0.6), wordsAdvanced: 3)

        let alpha = TimeRemainingEstimator.alpha
        XCTAssertEqual(estimator.secondsPerWord, alpha * 0.2 + (1 - alpha) * seed, accuracy: 1e-9)
    }

    func testLongGapsAreIgnored() {
        let estimator = TimeRemainingEstimator()
        let seed = estimator.secondsPerWord
        let t0 = Date(timeIntervalSinceReferenceDate: 0)
        estimator.noteWordBoundary(at: t0)
        estimator.noteWordBoundary(at: t0.addingTimeInterval(30))   // a pause
        XCTAssertEqual(estimator.secondsPerWord, seed, accuracy: 1e-9)
        XCTAssertFalse(estimator.isCalibrated)
    }

    func testBreakSampleChainDiscardsTheNextInterval() {
        let estimator = TimeRemainingEstimator()
        let seed = estimator.secondsPerWord
        let t0 = Date(timeIntervalSinceReferenceDate: 0)
        estimator.noteWordBoundary(at: t0)
        estimator.breakSampleChain()
        estimator.noteWordBoundary(at: t0.addingTimeInterval(0.4))
        XCTAssertEqual(estimator.secondsPerWord, seed, accuracy: 1e-9)
    }

    func testSpeedChangeRescalesCalibratedValue() {
        let estimator = TimeRemainingEstimator(multiplier: 1.0)
        let t0 = Date(timeIntervalSinceReferenceDate: 0)
        estimator.noteWordBoundary(at: t0)
        estimator.noteWordBoundary(at: t0.addingTimeInterval(0.5))
        let calibrated = estimator.secondsPerWord
        XCTAssertTrue(estimator.isCalibrated)

        estimator.setMultiplier(2.0)
        XCTAssertEqual(estimator.secondsPerWord, calibrated * (1.0 / 2.0), accuracy: 1e-9)
        XCTAssertTrue(estimator.isCalibrated, "speed changes must not throw calibration away")

        estimator.setMultiplier(1.0)
        XCTAssertEqual(estimator.secondsPerWord, calibrated, accuracy: 1e-9)
    }

    func testSpeedChangeBeforeCalibrationReseeds() {
        let estimator = TimeRemainingEstimator(multiplier: 1.0)
        estimator.setMultiplier(2.5)
        XCTAssertEqual(estimator.secondsPerWord,
                       TimeRemainingEstimator.seedSecondsPerWord(multiplier: 2.5), accuracy: 1e-9)
    }

    func testRemainingAndTotals() {
        let estimator = TimeRemainingEstimator(multiplier: 1.0)
        let spw = estimator.secondsPerWord
        XCTAssertEqual(estimator.remaining(totalWords: 1000, currentWordIndex: 250),
                       750 * spw, accuracy: 1e-9)
        XCTAssertEqual(estimator.remaining(totalWords: 1000, currentWordIndex: 5000),
                       0, accuracy: 1e-9)
        XCTAssertEqual(estimator.elapsed(currentWordIndex: 100), 100 * spw, accuracy: 1e-9)
        XCTAssertEqual(estimator.total(totalWords: 1000), 1000 * spw, accuracy: 1e-9)
    }

    func testResetRestoresSeed() {
        let estimator = TimeRemainingEstimator()
        let t0 = Date(timeIntervalSinceReferenceDate: 0)
        estimator.noteWordBoundary(at: t0)
        estimator.noteWordBoundary(at: t0.addingTimeInterval(0.4))
        estimator.reset(multiplier: 2.0)
        XCTAssertFalse(estimator.isCalibrated)
        XCTAssertEqual(estimator.secondsPerWord,
                       TimeRemainingEstimator.seedSecondsPerWord(multiplier: 2.0), accuracy: 1e-9)
    }

    func testFormatting() {
        XCTAssertEqual(DurationFormatter.timeLeft(2 * 3600 + 5 * 60), "~2h 05m left")
        XCTAssertEqual(DurationFormatter.timeLeft(7 * 60), "~7m left")
        XCTAssertEqual(DurationFormatter.timeLeft(20), "~1m left")
        XCTAssertEqual(DurationFormatter.timeLeft(0), "done")
    }
}
