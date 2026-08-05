import XCTest
@testable import Hearsay

/// v1.3 §5: what the estimator measured for a voice has to survive being put
/// away and taken out again at a different speed.
final class VoiceCalibrationTests: XCTestCase {

    private let voice = "com.apple.voice.premium.en-GB.Serena"

    func testRecordNormalizesToOneTimes() {
        var table = VoiceCalibrationTable()
        // 0.15 s per word at 2× is 0.30 s per word at 1×.
        table.record(secondsPerWord: 0.15, multiplier: 2.0, voice: voice)
        XCTAssertEqual(table.entries[voice] ?? 0, 0.30, accuracy: 1e-9)
    }

    func testLookupScalesBackToTheCurrentSpeed() {
        var table = VoiceCalibrationTable()
        table.record(secondsPerWord: 0.15, multiplier: 2.0, voice: voice)

        XCTAssertEqual(table.secondsPerWord(voice: voice, multiplier: 1.0) ?? 0, 0.30, accuracy: 1e-9)
        XCTAssertEqual(table.secondsPerWord(voice: voice, multiplier: 2.0) ?? 0, 0.15, accuracy: 1e-9)
        XCTAssertEqual(table.secondsPerWord(voice: voice, multiplier: 4.2) ?? 0, 0.30 / 4.2, accuracy: 1e-9)
    }

    func testUnknownVoiceHasNoCalibration() {
        var table = VoiceCalibrationTable()
        table.record(secondsPerWord: 0.2, multiplier: 1.0, voice: voice)
        XCTAssertNil(table.secondsPerWord(voice: "some.other.voice", multiplier: 1.0))
    }

    func testTheSystemDefaultVoiceGetsItsOwnSlot() {
        var table = VoiceCalibrationTable()
        table.record(secondsPerWord: 0.25, multiplier: 1.0, voice: nil)
        XCTAssertEqual(table.secondsPerWord(voice: nil, multiplier: 1.0) ?? 0, 0.25, accuracy: 1e-9)
        XCTAssertEqual(table.entries[VoiceCalibrationTable.systemVoiceKey] ?? 0, 0.25, accuracy: 1e-9)
        // An empty identifier is the same choice, not a different voice.
        XCTAssertEqual(table.secondsPerWord(voice: "", multiplier: 1.0) ?? 0, 0.25, accuracy: 1e-9)
    }

    func testImplausibleMeasurementsAreRejected() {
        var table = VoiceCalibrationTable()
        table.record(secondsPerWord: 0, multiplier: 1.0, voice: voice)
        table.record(secondsPerWord: .nan, multiplier: 1.0, voice: voice)
        table.record(secondsPerWord: .infinity, multiplier: 1.0, voice: voice)
        table.record(secondsPerWord: 0.2, multiplier: 0, voice: voice)
        table.record(secondsPerWord: 900, multiplier: 1.0, voice: voice)     // a stalled clock
        table.record(secondsPerWord: 0.0001, multiplier: 1.0, voice: voice)  // 600k wpm
        XCTAssertTrue(table.entries.isEmpty)
    }

    func testJSONRoundTrip() {
        var table = VoiceCalibrationTable()
        table.record(secondsPerWord: 0.15, multiplier: 2.0, voice: voice)
        table.record(secondsPerWord: 0.4, multiplier: 1.0, voice: nil)

        let restored = VoiceCalibrationTable(json: table.json)
        XCTAssertEqual(restored, table)
        XCTAssertEqual(restored.secondsPerWord(voice: voice, multiplier: 3.0) ?? 0,
                       0.30 / 3.0, accuracy: 1e-9)
    }

    func testGarbledJSONYieldsAnEmptyTable() {
        XCTAssertTrue(VoiceCalibrationTable(json: "").entries.isEmpty)
        XCTAssertTrue(VoiceCalibrationTable(json: "not json").entries.isEmpty)
        XCTAssertTrue(VoiceCalibrationTable(json: "[1,2,3]").entries.isEmpty)
        // Nonsense values are dropped even when the JSON itself parses.
        XCTAssertTrue(VoiceCalibrationTable(json: "{\"a\":-1}").entries.isEmpty)
    }

    func testTableStopsGrowing() {
        var table = VoiceCalibrationTable()
        for index in 0..<(VoiceCalibrationTable.maxEntries + 20) {
            table.record(secondsPerWord: 0.2 + Double(index) / 1000, multiplier: 1.0, voice: "voice-\(index)")
        }
        XCTAssertEqual(table.entries.count, VoiceCalibrationTable.maxEntries)
    }

    // MARK: - The UserDefaults shell

    func testStorePersistsAcrossInstances() throws {
        let suite = "VoiceCalibrationTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }

        let store = VoiceCalibrationStore(defaults: defaults)
        XCTAssertNil(store.secondsPerWord(voice: voice, multiplier: 1.0))
        store.record(secondsPerWord: 0.15, multiplier: 2.0, voice: voice)

        let reopened = VoiceCalibrationStore(defaults: defaults)
        XCTAssertEqual(reopened.secondsPerWord(voice: voice, multiplier: 1.0) ?? 0, 0.30, accuracy: 1e-9)
    }

    // MARK: - Seeding the estimator

    func testEstimatorAdoptsAStoredValue() {
        let estimator = TimeRemainingEstimator(multiplier: 2.0)
        XCTAssertFalse(estimator.isCalibrated)

        estimator.adopt(secondsPerWord: 0.15)
        XCTAssertEqual(estimator.secondsPerWord, 0.15, accuracy: 1e-9)
        XCTAssertTrue(estimator.isCalibrated, "a restored measurement counts as calibrated")

        // And it stays open to live samples, rescaling rather than resetting.
        estimator.setMultiplier(1.0)
        XCTAssertEqual(estimator.secondsPerWord, 0.30, accuracy: 1e-9)
    }

    func testEstimatorIgnoresNonsenseSeeds() {
        let estimator = TimeRemainingEstimator(multiplier: 1.0)
        let seed = estimator.secondsPerWord
        estimator.adopt(secondsPerWord: 0)
        estimator.adopt(secondsPerWord: -1)
        estimator.adopt(secondsPerWord: .nan)
        XCTAssertEqual(estimator.secondsPerWord, seed, accuracy: 1e-9)
        XCTAssertFalse(estimator.isCalibrated)
    }
}
