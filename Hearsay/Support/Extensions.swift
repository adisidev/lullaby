import Foundation
import os
import SwiftData
import SwiftUI

// MARK: - Persistence

extension ModelContext {
    private static let logger = Logger(subsystem: "zip.adi.hearsay", category: "Library")

    /// `save()` for the small library edits (rename, move, delete, new
    /// folder). A failure there isn't worth an alert, but it must not vanish
    /// silently either — SwiftData will otherwise drop the edit on the next
    /// launch with no trace of why.
    @discardableResult
    func saveOrLog(_ what: String) -> Bool {
        do {
            try save()
            return true
        } catch {
            Self.logger.error("Couldn't save after \(what, privacy: .public): \(error.localizedDescription, privacy: .public)")
            return false
        }
    }
}

// MARK: - Text normalisation

extension String {
    /// Collapses every run of whitespace (including newlines) into a single
    /// space and trims the ends. Used everywhere in the parsing pipeline so
    /// that extracted text reflows cleanly in the reader.
    var collapsingWhitespace: String {
        let scalars = unicodeScalars
        var out = String.UnicodeScalarView()
        out.reserveCapacity(scalars.count)
        var pendingSpace = false
        var wroteAny = false
        for scalar in scalars {
            if CharacterSet.whitespacesAndNewlines.contains(scalar) {
                if wroteAny { pendingSpace = true }
            } else {
                if pendingSpace { out.append(" ") ; pendingSpace = false }
                out.append(scalar)
                wroteAny = true
            }
        }
        return String(out)
    }

    var isBlank: Bool {
        trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }
}

// MARK: - Duration formatting

enum DurationFormatter {
    /// "~2h 05m left" / "~7m left" / "~1m left".
    static func timeLeft(_ seconds: TimeInterval) -> String {
        guard seconds.isFinite, seconds > 0 else { return "done" }
        let total = Int(seconds.rounded())
        let hours = total / 3600
        let minutes = (total % 3600) / 60
        if hours > 0 {
            return String(format: "~%dh %02dm left", hours, minutes)
        }
        if minutes >= 1 {
            return "~\(minutes)m left"
        }
        return "~1m left"
    }

    /// "2h 05m" / "7m" — used where the word "left" would read oddly.
    static func compact(_ seconds: TimeInterval) -> String {
        guard seconds.isFinite, seconds > 0 else { return "0m" }
        let total = Int(seconds.rounded())
        let hours = total / 3600
        let minutes = (total % 3600) / 60
        if hours > 0 { return String(format: "%dh %02dm", hours, minutes) }
        return "\(max(1, minutes))m"
    }

    /// "1 hour 10 minutes" — the same figure spelled out, because "2h 05m" is
    /// read aloud as "two h zero five m" (v1.5 §G5). Every accessibility value
    /// that carries a duration goes through here.
    static func spoken(_ seconds: TimeInterval) -> String {
        guard seconds.isFinite, seconds > 0 else { return "no time" }
        let total = Int(seconds.rounded())
        let hours = total / 3600
        let minutes = (total % 3600) / 60
        var parts: [String] = []
        if hours > 0 { parts.append(hours == 1 ? "1 hour" : "\(hours) hours") }
        if minutes > 0 { parts.append(minutes == 1 ? "1 minute" : "\(minutes) minutes") }
        if parts.isEmpty { return "less than a minute" }
        return parts.joined(separator: " ")
    }
}

// MARK: - Accessibility phrasing

/// The spoken versions of the reader's two numeric readouts (v1.5 §G5). Pure
/// and separate from the views so the wording can be tested.
enum ReadingLabels {
    /// The progress slider's value: "42 percent, 1 hour 10 minutes left".
    static func progressValue(progress: Double, secondsRemaining: TimeInterval) -> String {
        let percent = Int((min(1, max(0, progress)) * 100).rounded())
        guard secondsRemaining.isFinite, secondsRemaining > 0 else { return "\(percent) percent" }
        return "\(percent) percent, \(DurationFormatter.spoken(secondsRemaining)) left"
    }

    /// A library card: "Moby Dick, by Herman Melville. 42% · ~3h 10m left".
    static func card(title: String, author: String, subtitle: String) -> String {
        let head = author.isBlank ? title : "\(title), by \(author)"
        return subtitle.isBlank ? head : "\(head). \(subtitle)"
    }
}

// MARK: - Small view helpers

extension View {
    @ViewBuilder
    func hidden(_ condition: Bool) -> some View {
        if condition { self.hidden() } else { self }
    }
}

extension NSRange {
    var upperBoundExclusive: Int { location + length }

    func contains(offset: Int) -> Bool {
        offset >= location && offset < location + max(length, 1)
    }
}
