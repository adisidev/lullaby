import XCTest
@testable import Hearsay

/// RSVP's fixation geometry. The view is untested, but where the eye is asked
/// to look is arithmetic and belongs here.
final class RSVPLayoutTests: XCTestCase {

    // MARK: - The Optimal Recognition Point

    func testTheORPMovesRightAsWordsGetLonger() {
        XCTAssertEqual(RSVPView.orpIndex(forLength: 0), 0)
        XCTAssertEqual(RSVPView.orpIndex(forLength: 1), 0)
        XCTAssertEqual(RSVPView.orpIndex(forLength: 2), 1)
        XCTAssertEqual(RSVPView.orpIndex(forLength: 5), 1)
        XCTAssertEqual(RSVPView.orpIndex(forLength: 6), 2)
        XCTAssertEqual(RSVPView.orpIndex(forLength: 9), 2)
        XCTAssertEqual(RSVPView.orpIndex(forLength: 10), 3)
        XCTAssertEqual(RSVPView.orpIndex(forLength: 40), 3)
    }

    // MARK: - Sliding the ORP onto the marker

    /// The word is rendered as one `Text` so it scales as a unit; the ORP is
    /// then put on the centre marker by shifting the whole thing. With equal
    /// numbers of glyphs either side it is already there.
    func testABalancedWordNeedsNoShift() {
        XCTAssertEqual(RSVPView.orpOffset(prefixCount: 2, suffixCount: 2, glyphWidth: 20), 0, accuracy: 1e-9)
        XCTAssertEqual(RSVPView.orpOffset(prefixCount: 0, suffixCount: 0, glyphWidth: 20), 0, accuracy: 1e-9)
    }

    /// A long tail after the ORP — the usual case, since the ORP never moves
    /// past the fourth letter — pushes the word right so the letter comes back
    /// to the middle.
    func testALongSuffixShiftsTheWordRight() {
        // "extraordinary": ORP is index 3, so 3 before and 9 after.
        XCTAssertEqual(RSVPView.orpOffset(prefixCount: 3, suffixCount: 9, glyphWidth: 10), 30, accuracy: 1e-9)
        XCTAssertEqual(RSVPView.orpOffset(prefixCount: 1, suffixCount: 2, glyphWidth: 10), 5, accuracy: 1e-9)
    }

    func testALongPrefixShiftsTheWordLeft() {
        XCTAssertEqual(RSVPView.orpOffset(prefixCount: 6, suffixCount: 0, glyphWidth: 10), -30, accuracy: 1e-9)
    }

    /// The shift is measured in glyphs, so it tracks whatever size
    /// `minimumScaleFactor` settled on — which is the whole reason the word is
    /// a single `Text` now. Half the glyph width, half the shift.
    func testTheShiftScalesWithTheGlyph() {
        let full = RSVPView.orpOffset(prefixCount: 3, suffixCount: 9, glyphWidth: 28)
        let scaled = RSVPView.orpOffset(prefixCount: 3, suffixCount: 9, glyphWidth: 14)
        XCTAssertEqual(scaled, full / 2, accuracy: 1e-9)
        XCTAssertEqual(RSVPView.orpOffset(prefixCount: 3, suffixCount: 9, glyphWidth: 0), 0, accuracy: 1e-9)
    }

    /// The centring identity the offset is derived from: the ORP's own centre
    /// sits `(prefix − suffix)/2` glyphs from the word's centre, so shifting by
    /// the negative of that puts it on the marker exactly.
    func testTheShiftPutsTheORPOnTheWordsCentre() {
        let glyph = 12.0
        for (prefix, suffix) in [(0, 0), (1, 4), (3, 9), (2, 0), (3, 1)] {
            let total = Double(prefix + 1 + suffix)
            // Where the ORP's centre is, measured from the left edge of a word
            // that starts at 0.
            let orpCentre = (Double(prefix) + 0.5) * glyph
            let wordCentre = total * glyph / 2
            let shift = RSVPView.orpOffset(prefixCount: prefix, suffixCount: suffix, glyphWidth: glyph)
            XCTAssertEqual(orpCentre + shift, wordCentre, accuracy: 1e-9,
                           "prefix \(prefix), suffix \(suffix)")
        }
    }
}
