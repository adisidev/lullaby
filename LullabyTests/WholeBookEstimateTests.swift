import Foundation
import XCTest
@testable import Lullaby

/// v1.4 §2 / v1.5 §F: the speed row prices the whole document instead of
/// reporting the measured rate, and the number has to move with the slider
/// thumb *before* `setSpeed` is applied on release.
///
/// The figure now arrives already computed (from `BookDurationModel`), so what
/// is left here is the drag scaling, the round-up, and the wording.
final class WholeBookEstimateTests: XCTestCase {

    /// 11h 04m — the label the controls bar is checked against below.
    private let elevenHours: TimeInterval = 39_840

    private func seconds(totalSeconds: TimeInterval = 39_840,
                         applied: Double = 1.0,
                         target: Double = 1.0) -> TimeInterval {
        WholeBookEstimate.seconds(totalSeconds: totalSeconds,
                                  appliedMultiplier: applied,
                                  targetMultiplier: target)
    }

    // MARK: - Arithmetic

    func testAtTheAppliedSpeedItIsTheFigureItself() {
        XCTAssertEqual(seconds(totalSeconds: 300), 300, accuracy: 0.0001)
    }

    /// The scaling rule: speaking time is inversely proportional to the rate,
    /// so doubling the target halves the total.
    func testADraggedSpeedScalesTheFigureInversely() {
        XCTAssertEqual(seconds(totalSeconds: 3_600, target: 2.0), 1_800, accuracy: 0.0001)
        XCTAssertEqual(seconds(totalSeconds: 3_600, target: 0.5), 7_200, accuracy: 0.0001)
    }

    /// The model's figure belongs to whatever speed the engine is *set* to, not
    /// to 1×, so the ratio is applied/target rather than 1/target.
    func testTheScaleIsRelativeToTheAppliedSpeedNotToOneTimes() {
        // 1800 s measured at 2×; dragging to 3× should give 1200 s.
        XCTAssertEqual(seconds(totalSeconds: 1_800, applied: 2.0, target: 3.0), 1_200, accuracy: 0.0001)
    }

    /// Every displayed duration is an overestimate to the next whole minute.
    func testTheFigureIsRoundedUpToTheMinute() {
        XCTAssertEqual(seconds(totalSeconds: 301), 360, accuracy: 0.0001)
        XCTAssertEqual(seconds(totalSeconds: 360), 360, accuracy: 0.0001)
        XCTAssertEqual(seconds(totalSeconds: 1), 60, accuracy: 0.0001)
    }

    func testTheSpeedsAreClampedToTheSliderRange() {
        XCTAssertEqual(seconds(target: 99),
                       seconds(target: RateMapper.maxMultiplier), accuracy: 0.0001)
        XCTAssertEqual(seconds(target: 0.01),
                       seconds(target: RateMapper.minMultiplier), accuracy: 0.0001)
    }

    func testDegenerateInputsGiveZeroRatherThanNaN() {
        XCTAssertEqual(seconds(totalSeconds: 0), 0)
        XCTAssertEqual(seconds(totalSeconds: -1), 0)
        XCTAssertEqual(seconds(totalSeconds: .nan), 0)
        XCTAssertEqual(seconds(totalSeconds: .infinity), 0)
    }

    // MARK: - Formatting

    func testTheLabelReadsAsWholeHoursAndMinutes() {
        XCTAssertEqual(WholeBookEstimate.label(totalSeconds: elevenHours,
                                               appliedMultiplier: 1.0,
                                               targetMultiplier: 1.0),
                       "≈ 11h 04m total")
    }

    func testShortDocumentsDropTheHours() {
        XCTAssertEqual(WholeBookEstimate.label(totalSeconds: 300,
                                               appliedMultiplier: 1.0,
                                               targetMultiplier: 1.0),
                       "≈ 5m total")
    }

    /// Once the whole book has been rendered the number is measured, not
    /// guessed, and the "≈" that says otherwise comes off.
    func testAFullyRenderedBookDropsTheApproximateSign() {
        XCTAssertEqual(WholeBookEstimate.label(totalSeconds: elevenHours,
                                               appliedMultiplier: 1.0,
                                               targetMultiplier: 1.0,
                                               isExact: true),
                       "11h 04m total")
    }

    /// …but a figure being projected onto a speed the engine is not set to is
    /// an estimate again, however exact the measurement it came from.
    func testADraggedSliderIsApproximateEvenFromExactData() {
        XCTAssertEqual(WholeBookEstimate.label(totalSeconds: elevenHours,
                                               appliedMultiplier: 1.0,
                                               targetMultiplier: 2.0,
                                               isExact: true),
                       "≈ 5h 32m total")
    }

    func testNothingToPriceGivesAnEmptyLabel() {
        XCTAssertEqual(WholeBookEstimate.label(totalSeconds: 0,
                                               appliedMultiplier: 1.0,
                                               targetMultiplier: 1.0), "")
        XCTAssertEqual(WholeBookEstimate.accessibilityLabel(totalSeconds: 0,
                                                            appliedMultiplier: 1.0,
                                                            targetMultiplier: 1.0), "")
    }

    func testDraggingTheSliderChangesTheLabelBeforeTheSpeedIsApplied() {
        // The engine is still at 1× (`setSpeed` runs on release); the binding
        // has already moved to 2×.
        let atRest = WholeBookEstimate.label(totalSeconds: elevenHours,
                                             appliedMultiplier: 1.0,
                                             targetMultiplier: 1.0)
        let dragging = WholeBookEstimate.label(totalSeconds: elevenHours,
                                               appliedMultiplier: 1.0,
                                               targetMultiplier: 2.0)
        XCTAssertEqual(atRest, "≈ 11h 04m total")
        XCTAssertEqual(dragging, "≈ 5h 32m total")
        XCTAssertNotEqual(atRest, dragging)
    }

    func testTheSpokenLabelSpellsItOut() {
        XCTAssertEqual(WholeBookEstimate.accessibilityLabel(totalSeconds: elevenHours,
                                                            appliedMultiplier: 1.0,
                                                            targetMultiplier: 1.0),
                       "About 11h 04m for the whole document")
        XCTAssertEqual(WholeBookEstimate.accessibilityLabel(totalSeconds: elevenHours,
                                                            appliedMultiplier: 1.0,
                                                            targetMultiplier: 1.0,
                                                            isExact: true),
                       "Exactly 11h 04m for the whole document")
    }
}
