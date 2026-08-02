import Foundation
import SwiftUI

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
