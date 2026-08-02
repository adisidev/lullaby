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
    }

    private let defaults: UserDefaults

    var speedMultiplier: Double {
        didSet { defaults.set(speedMultiplier, forKey: Key.speed) }
    }

    var voiceIdentifier: String? {
        didSet { defaults.set(voiceIdentifier, forKey: Key.voice) }
    }

    var rsvpEnabled: Bool {
        didSet { defaults.set(rsvpEnabled, forKey: Key.rsvp) }
    }

    var readerFontSize: Double {
        didSet { defaults.set(readerFontSize, forKey: Key.fontSize) }
    }

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        let storedSpeed = defaults.double(forKey: Key.speed)
        self.speedMultiplier = storedSpeed > 0 ? RateMapper.clampMultiplier(storedSpeed) : 1.0
        self.voiceIdentifier = defaults.string(forKey: Key.voice) ?? VoiceCatalog.defaultIdentifier
        self.rsvpEnabled = defaults.bool(forKey: Key.rsvp)
        let storedFont = defaults.double(forKey: Key.fontSize)
        self.readerFontSize = storedFont > 0 ? storedFont : 19
    }

    var storageMode: Persistence.Mode { Persistence.mode }

    var fileStorageDescription: String {
        FileStore.shared.isUsingiCloud ? "iCloud Drive" : "This device"
    }
}
