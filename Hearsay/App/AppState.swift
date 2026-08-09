import Foundation
import Observation
import SwiftUI

/// Global, user-facing preferences. Backed by `UserDefaults` (deliberately
/// not synced — speed and voice are device-local choices).
@MainActor
@Observable
final class AppState {
    private enum Key {
        static let speed = "speedMultiplier"
        static let voice = "voiceIdentifier"
        static let rsvp = "rsvpEnabled"
        static let fontSize = "readerFontSize"
        static let librarySort = "librarySort"
        static let richFormatting = "richFormattingEnabled"
    }

    private let defaults: UserDefaults
    /// RSVP time is an achievement criterion, so the recorder has to know when
    /// the mode is on. Injected rather than reached for statically so a test
    /// can hand in its own.
    private let stats: StatsRecorder

    var speedMultiplier: Double {
        didSet { defaults.set(speedMultiplier, forKey: Key.speed) }
    }

    var voiceIdentifier: String? {
        didSet { defaults.set(voiceIdentifier, forKey: Key.voice) }
    }

    var rsvpEnabled: Bool {
        didSet {
            defaults.set(rsvpEnabled, forKey: Key.rsvp)
            stats.setRSVPEnabled(rsvpEnabled)
        }
    }

    var readerFontSize: Double {
        didSet { defaults.set(readerFontSize, forKey: Key.fontSize) }
    }

    /// Show the emphasis an EPUB carried — bold, italic, code, underline —
    /// in the reflowed text (v1.6 §4). On by default: a book that italicises a
    /// title means it. Off gives the plain single-face reading the app had
    /// before. Never affects PDFs (shown as their own pages) or the voice
    /// (`AVSpeechUtterance` has no emphasis to give).
    var richFormattingEnabled: Bool {
        didSet { defaults.set(richFormattingEnabled, forKey: Key.richFormatting) }
    }

    /// The library grid's order (v1.5 §G4). A window-level preference rather
    /// than a per-folder one: there is one grid.
    var librarySort: LibrarySort {
        didSet { defaults.set(librarySort.rawValue, forKey: Key.librarySort) }
    }

    init(defaults: UserDefaults = .standard, stats: StatsRecorder = .shared) {
        self.defaults = defaults
        self.stats = stats
        let storedSpeed = defaults.double(forKey: Key.speed)
        self.speedMultiplier = storedSpeed > 0 ? RateMapper.clampMultiplier(storedSpeed) : 1.0
        self.voiceIdentifier = defaults.string(forKey: Key.voice) ?? VoiceCatalog.defaultIdentifier
        self.rsvpEnabled = defaults.bool(forKey: Key.rsvp)
        let storedFont = defaults.double(forKey: Key.fontSize)
        self.readerFontSize = storedFont > 0 ? storedFont : 19
        self.librarySort = defaults.string(forKey: Key.librarySort)
            .flatMap(LibrarySort.init(rawValue:)) ?? .recent
        // Defaults to on, so `bool(forKey:)`'s "false when absent" is wrong
        // here and the key has to be asked for by hand.
        self.richFormattingEnabled = defaults.object(forKey: Key.richFormatting) as? Bool ?? true
        // `didSet` doesn't fire from an initializer.
        stats.setRSVPEnabled(self.rsvpEnabled)
    }

    var storageMode: Persistence.Mode { Persistence.mode }

    var fileStorageDescription: String {
        FileStore.shared.isUsingiCloud ? "iCloud Drive" : "This device"
    }
}
