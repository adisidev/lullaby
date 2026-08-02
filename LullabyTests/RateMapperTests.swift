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
        XCTAssertEqual(RateMapper.rate(for: 12), RateMapper.rate(for: 3.0), accuracy: 0.0001)
        XCTAssertEqual(RateMapper.clampMultiplier(9), 3.0, accuracy: 0.0001)
        XCTAssertEqual(RateMapper.clampMultiplier(0), 0.5, accuracy: 0.0001)
    }

    func testRatesStayInsideAVSpeechBounds() {
        for step in 0...50 {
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
        XCTAssertEqual(RateMapper.nextPreset(after: 3.0), RateMapper.presets[0], accuracy: 0.0001)
        XCTAssertEqual(RateMapper.nextPreset(after: 0.5), RateMapper.presets[0], accuracy: 0.0001)
    }

    func testFormatting() {
        XCTAssertEqual(RateMapper.format(1.0), "1×")
        XCTAssertEqual(RateMapper.format(2.0), "2×")
        XCTAssertEqual(RateMapper.format(1.5), "1.5×")
    }
}
