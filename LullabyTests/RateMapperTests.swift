import AVFoundation
import XCTest
@testable import Lullaby

final class RateMapperTests: XCTestCase {

    func testOneTimesMapsToDefaultRate() {
        XCTAssertEqual(RateMapper.rate(for: 1.0), AVSpeechUtteranceDefaultSpeechRate, accuracy: 0.0001)
    }

    func testAnchorPoints() {
        XCTAssertEqual(RateMapper.rate(for: 2.0), RateMapper.rateAtDouble, accuracy: 0.0001)
        XCTAssertEqual(RateMapper.rate(for: 3.0), RateMapper.rateAtTriple, accuracy: 0.0001)
        XCTAssertEqual(RateMapper.rate(for: 0.5), RateMapper.slowestRate, accuracy: 0.0001)
    }

    // MARK: - The raised ceiling (v1.3 §5)

    func testTopOfTheRangeIsTheNewAnchor() {
        XCTAssertEqual(RateMapper.maxMultiplier, 4.2, accuracy: 0.0001)
        XCTAssertEqual(RateMapper.rate(for: 4.2), RateMapper.rateAtMaximum, accuracy: 0.0001)
        XCTAssertEqual(RateMapper.rateAtMaximum, 0.88, accuracy: 0.0001)
    }

    func testTheTopAnchorStaysUnderTheHardMaximum() {
        XCTAssertLessThan(RateMapper.rateAtMaximum, 1.0)
        XCTAssertLessThanOrEqual(RateMapper.rate(for: RateMapper.maxMultiplier),
                                 AVSpeechUtteranceMaximumSpeechRate)
    }

    func testTheSegmentAboveThreeInterpolatesLinearly() {
        // Half way from 3.0× to 4.2× is half way from 0.75 to 0.88.
        let midpoint = (RateMapper.rateAtTriple + RateMapper.rateAtMaximum) / 2
        XCTAssertEqual(RateMapper.rate(for: 3.6), midpoint, accuracy: 0.0001)
    }

    func testStrictlyMonotonicAcrossTheWholeRange() {
        var previous = RateMapper.rate(for: RateMapper.minMultiplier)
        var multiplier = RateMapper.minMultiplier + 0.05
        while multiplier <= RateMapper.maxMultiplier + 0.0001 {
            let current = RateMapper.rate(for: multiplier)
            XCTAssertGreaterThan(current, previous,
                                 "rate should strictly increase; broke at \(multiplier)")
            previous = current
            multiplier += 0.05
        }
    }

    func testClampsBelowAndAbove() {
        XCTAssertEqual(RateMapper.rate(for: 0.01), RateMapper.rate(for: 0.5), accuracy: 0.0001)
        XCTAssertEqual(RateMapper.rate(for: -3), RateMapper.rate(for: 0.5), accuracy: 0.0001)
        XCTAssertEqual(RateMapper.rate(for: 12), RateMapper.rate(for: 4.2), accuracy: 0.0001)
        XCTAssertEqual(RateMapper.clampMultiplier(9), 4.2, accuracy: 0.0001)
        XCTAssertEqual(RateMapper.clampMultiplier(0), 0.5, accuracy: 0.0001)
    }

    func testRatesStayInsideAVSpeechBounds() {
        for step in 0...74 {
            let multiplier = 0.5 + Double(step) * 0.05
            let rate = RateMapper.rate(for: multiplier)
            XCTAssertGreaterThanOrEqual(rate, AVSpeechUtteranceMinimumSpeechRate)
            XCTAssertLessThanOrEqual(rate, AVSpeechUtteranceMaximumSpeechRate)
        }
    }

    func testSlowestRateIsAudible() {
        // AVSpeechUtteranceMinimumSpeechRate is 0.0, which is silence rather
        // than "slow", so the low end is floored at something intelligible.
        XCTAssertGreaterThan(RateMapper.slowestRate, 0.1)
        XCTAssertLessThan(RateMapper.slowestRate, AVSpeechUtteranceDefaultSpeechRate)
    }

    func testPresetCyclingWraps() {
        XCTAssertEqual(RateMapper.nextPreset(after: 1.0), 1.25, accuracy: 0.0001)
        XCTAssertEqual(RateMapper.nextPreset(after: 3.0), 3.5, accuracy: 0.0001)
        XCTAssertEqual(RateMapper.nextPreset(after: 4.2), RateMapper.presets[0], accuracy: 0.0001)
        XCTAssertEqual(RateMapper.nextPreset(after: 0.5), RateMapper.presets[0], accuracy: 0.0001)
    }

    func testPresetsAreSortedAndInRange() {
        XCTAssertEqual(RateMapper.presets, RateMapper.presets.sorted())
        XCTAssertEqual(RateMapper.presets.last, RateMapper.maxMultiplier)
        for preset in RateMapper.presets {
            XCTAssertEqual(RateMapper.clampMultiplier(preset), preset, accuracy: 0.0001)
        }
    }

    func testFormatting() {
        XCTAssertEqual(RateMapper.format(1.0), "1×")
        XCTAssertEqual(RateMapper.format(2.0), "2×")
        XCTAssertEqual(RateMapper.format(1.5), "1.5×")
    }

    // MARK: - Words per minute (v1.1)

    func testNominalBaseIsOneTimes() {
        XCTAssertEqual(RateMapper.baseWPM, 190, accuracy: 0.0001)
        XCTAssertEqual(RateMapper.wpm(for: 1.0), 190, accuracy: 0.0001)
        XCTAssertEqual(RateMapper.multiplier(forWPM: 190), 1.0, accuracy: 0.0001)
    }

    func testWPMBoundsFollowTheMultiplierBounds() {
        XCTAssertEqual(RateMapper.minWPM, 95, accuracy: 0.0001)
        XCTAssertEqual(RateMapper.maxWPM, 798, accuracy: 0.0001)   // 190 × 4.2
        XCTAssertEqual(RateMapper.wpm(for: RateMapper.minMultiplier), RateMapper.minWPM, accuracy: 0.0001)
        XCTAssertEqual(RateMapper.wpm(for: RateMapper.maxMultiplier), RateMapper.maxWPM, accuracy: 0.0001)
    }

    func testWPMConversionsRoundTrip() {
        for wpm in stride(from: 95.0, through: 798.0, by: 5.0) {
            let multiplier = RateMapper.multiplier(forWPM: wpm)
            XCTAssertEqual(RateMapper.wpm(for: multiplier), wpm, accuracy: 0.0001,
                           "round trip broke at \(wpm) wpm")
        }
        XCTAssertEqual(RateMapper.wpm(for: RateMapper.multiplier(forWPM: 798)), 798, accuracy: 0.0001)
        for step in 0...74 {
            let multiplier = 0.5 + Double(step) * 0.05
            XCTAssertEqual(RateMapper.multiplier(forWPM: RateMapper.wpm(for: multiplier)),
                           multiplier, accuracy: 0.0001,
                           "round trip broke at \(multiplier)×")
        }
    }

    func testWPMClamps() {
        XCTAssertEqual(RateMapper.multiplier(forWPM: 0), RateMapper.minMultiplier, accuracy: 0.0001)
        XCTAssertEqual(RateMapper.multiplier(forWPM: 10_000), RateMapper.maxMultiplier, accuracy: 0.0001)
        XCTAssertEqual(RateMapper.wpm(for: 99), RateMapper.maxWPM, accuracy: 0.0001)
        XCTAssertEqual(RateMapper.clampWPM(1), RateMapper.minWPM, accuracy: 0.0001)
        XCTAssertEqual(RateMapper.clampWPM(9_999), RateMapper.maxWPM, accuracy: 0.0001)
        XCTAssertEqual(RateMapper.multiplier(forWPM: .nan), 1.0, accuracy: 0.0001)
    }

    func testWPMIsMonotonicInTheSpeechRate() {
        var previous = RateMapper.rate(for: RateMapper.multiplier(forWPM: RateMapper.minWPM))
        for wpm in stride(from: 100.0, through: 798.0, by: 5.0) {
            let rate = RateMapper.rate(for: RateMapper.multiplier(forWPM: wpm))
            XCTAssertGreaterThan(rate, previous, "broke at \(wpm) wpm")
            previous = rate
        }
    }

    func testWPMFormatting() {
        XCTAssertEqual(RateMapper.formatWPM(190), "190 wpm")
        XCTAssertEqual(RateMapper.formatWPM(322.4), "322 wpm")
        XCTAssertEqual(RateMapper.formatWPM(10_000), "798 wpm")
    }

    func testMeasuredWPMFormatting() {
        XCTAssertEqual(RateMapper.formatMeasuredWPM(583), "≈ 583 actual")
        XCTAssertEqual(RateMapper.formatMeasuredWPM(582.6), "≈ 583 actual")
        // Unlike the target, the measured rate is never clamped: the whole
        // point is that it may sit well below what was asked for.
        XCTAssertEqual(RateMapper.formatMeasuredWPM(1_200), "≈ 1200 actual")
        XCTAssertEqual(RateMapper.formatMeasuredWPM(0), "")
        XCTAssertEqual(RateMapper.formatMeasuredWPM(.nan), "")
    }
}
