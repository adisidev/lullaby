import Foundation
import XCTest
@testable import Hearsay

/// `m{a–z}` / `'{a–z}` storage (v1.4 §1, phase 3). Marks ride on the `Book`
/// model as a JSON blob so CloudKit mirrors them with everything else, which
/// makes the encoding the thing worth testing.
final class BookMarksTests: XCTestCase {

    // MARK: - Encoding

    func testMarksRoundTripThroughData() {
        let marks = ["a": 0, "q": 12_345, "z": 999_999]
        guard let data = BookMarks.encode(marks) else { return XCTFail("nothing encoded") }
        XCTAssertEqual(BookMarks.decode(data), marks)
    }

    func testEncodingNothingStoresNothing() {
        XCTAssertNil(BookMarks.encode([:]), "an empty dictionary should leave the attribute nil")
    }

    func testDecodingNilOrGarbageIsEmptyRatherThanFatal() {
        XCTAssertEqual(BookMarks.decode(nil), [:])
        XCTAssertEqual(BookMarks.decode(Data()), [:])
        XCTAssertEqual(BookMarks.decode(Data("not json".utf8)), [:])
        XCTAssertEqual(BookMarks.decode(Data(#"{"a":"twelve"}"#.utf8)), [:])
    }

    /// A blob edited by hand or arriving from a future version must not be
    /// able to create a slot the reader has no key for.
    func testSlotsOutsideAToZAreDropped() {
        let data = Data(#"{"a":10,"A":20,"ab":30,"1":40,"é":50,"b":-1}"#.utf8)
        XCTAssertEqual(BookMarks.decode(data), ["a": 10])
    }

    func testKeyValidation() {
        XCTAssertEqual(BookMarks.key(for: "a"), "a")
        XCTAssertEqual(BookMarks.key(for: "z"), "z")
        XCTAssertNil(BookMarks.key(for: "A"))
        XCTAssertNil(BookMarks.key(for: "4"))
        XCTAssertNil(BookMarks.key(for: "é"))
    }

    // MARK: - The Book accessors

    func testSettingAndReadingAMark() {
        let book = Book(title: "Moby Dick")
        XCTAssertNil(book.offset(forMark: "a"))

        book.setMark("a", offset: 4_200)
        XCTAssertEqual(book.offset(forMark: "a"), 4_200)
        XCTAssertNotNil(book.marksData, "the mark has to reach the stored attribute")
    }

    func testAMarkIsOverwrittenInPlace() {
        let book = Book()
        book.setMark("c", offset: 10)
        book.setMark("c", offset: 20)
        XCTAssertEqual(book.marks, ["c": 20])
    }

    func testAllTwentySixSlotsAreIndependent() {
        let book = Book()
        for (index, letter) in "abcdefghijklmnopqrstuvwxyz".enumerated() {
            book.setMark(letter, offset: index * 100)
        }
        XCTAssertEqual(book.marks.count, 26)
        XCTAssertEqual(book.offset(forMark: "a"), 0)
        XCTAssertEqual(book.offset(forMark: "z"), 2_500)
    }

    func testInvalidSlotsAndOffsetsAreRefused() {
        let book = Book()
        book.setMark("A", offset: 10)
        book.setMark("7", offset: 10)
        book.setMark("a", offset: -5)
        XCTAssertEqual(book.marks, [:])
        XCTAssertNil(book.marksData)
    }

    func testClearingAMarkLeavesTheOthers() {
        let book = Book()
        book.setMark("a", offset: 1)
        book.setMark("b", offset: 2)
        book.clearMark("a")
        XCTAssertNil(book.offset(forMark: "a"))
        XCTAssertEqual(book.offset(forMark: "b"), 2)

        book.clearMark("b")
        XCTAssertNil(book.marksData, "the last mark leaving should empty the attribute")
    }

    /// The whole point of the `Data` attribute: a book restored from storage
    /// (or from another device) still has its marks.
    func testMarksSurviveBeingRebuiltFromTheStoredAttribute() {
        let original = Book(title: "Sophist")
        original.setMark("s", offset: 77)
        original.setMark("e", offset: 4_096)

        let restored = Book(title: original.title, marksData: original.marksData)
        XCTAssertEqual(restored.offset(forMark: "s"), 77)
        XCTAssertEqual(restored.offset(forMark: "e"), 4_096)
        XCTAssertNil(restored.offset(forMark: "x"))
    }
}
