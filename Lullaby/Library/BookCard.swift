import SwiftUI

/// Cover (or a generated placeholder), title, author, progress bar and
/// "% · ~time left".
struct BookCard: View {
    let book: Book
    let speedMultiplier: Double

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            CoverThumb(book: book)
                .aspectRatio(2.0 / 3.0, contentMode: .fit)
                .frame(maxWidth: .infinity)
                .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .strokeBorder(.primary.opacity(0.08))
                )
                .shadow(color: .black.opacity(0.16), radius: 6, x: 0, y: 3)

            VStack(alignment: .leading, spacing: 3) {
                Text(book.displayTitle)
                    .font(.subheadline.weight(.semibold))
                    .lineLimit(2)
                    .multilineTextAlignment(.leading)

                if !book.author.isBlank {
                    Text(book.author)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }

                ProgressView(value: book.progress)
                    .progressViewStyle(.linear)
                    .tint(.accentColor)
                    .padding(.top, 2)
                    // The bar, the percentage and the time left are one fact,
                    // and the card states it once in its own label.
                    .accessibilityHidden(true)

                Text(subtitle)
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .monospacedDigit()
                    .lineLimit(1)
            }
        }
        .padding(8)
        .contentShape(Rectangle())
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(ReadingLabels.card(title: book.displayTitle,
                                               author: book.author,
                                               subtitle: spokenSubtitle))
        .accessibilityAddTraits(.isButton)
    }

    private var subtitle: String {
        let percent = "\(book.progressPercent)%"
        guard book.totalWords > 0 else { return percent }
        if book.progress >= 0.999 { return "\(percent) · finished" }
        let remaining = book.estimatedSecondsRemaining(multiplier: speedMultiplier)
        return "\(percent) · \(DurationFormatter.timeLeft(remaining))"
    }

    /// The same figures with the punctuation and the abbreviations spelled out
    /// — "42 percent, about 3 hours 10 minutes left" rather than
    /// "42% · ~3h 10m left" (v1.5 §G5).
    private var spokenSubtitle: String {
        let percent = "\(book.progressPercent) percent"
        guard book.totalWords > 0 else { return percent }
        if book.progress >= 0.999 { return "\(percent), finished" }
        let remaining = book.estimatedSecondsRemaining(multiplier: speedMultiplier)
        return "\(percent), about \(DurationFormatter.spoken(remaining)) left"
    }
}

/// One book's artwork: the embedded cover when the file carried one, a
/// deterministic generated cover otherwise. Shared by `BookCard` and the
/// folder card's 2×2 mini-grid, which is why it is its own view.
struct CoverThumb: View {
    let book: Book
    /// Set for the folder mini-grid, where the generated cover is a quarter of
    /// its usual size and the full title/author/format stack doesn't fit.
    var compact = false

    private var coverImage: PlatformImage? {
        guard let data = book.coverData else { return nil }
        return CoverImage.image(from: data)
    }

    var body: some View {
        if let coverImage {
            Image(platformImage: coverImage)
                .resizable()
                .aspectRatio(contentMode: .fill)
        } else {
            PlaceholderCover(book: book, compact: compact)
        }
    }
}

/// Deterministic generated cover for files that carry no artwork.
struct PlaceholderCover: View {
    let book: Book
    var compact = false

    private var hue: Double { Self.hue(forTitle: book.displayTitle) }

    /// `String.hashValue` is seeded per process, so the same book had a
    /// different cover colour on every launch. FNV-1a over the scalars is
    /// stable across launches, devices and OS versions.
    static func hue(forTitle title: String) -> Double {
        Double(fnv1a(title) % 360) / 360.0
    }

    /// Textbook FNV-1a over the UTF-8 bytes (offset basis and prime as
    /// published, so the standard test vectors apply).
    static func fnv1a(_ text: String) -> UInt64 {
        var hash: UInt64 = 0xcbf2_9ce4_8422_2325
        for byte in text.utf8 {
            hash ^= UInt64(byte)
            hash = hash &* 0x0000_0100_0000_01B3
        }
        return hash
    }

    var body: some View {
        ZStack(alignment: .topLeading) {
            Rectangle()
                .fill(Color(hue: hue, saturation: 0.32, brightness: 0.46))
            VStack(alignment: .leading, spacing: compact ? 2 : 6) {
                Text(book.displayTitle)
                    .font(compact ? .caption2.weight(.semibold) : .callout.weight(.bold))
                    .foregroundStyle(.white)
                    .lineLimit(compact ? 3 : 4)
                    .minimumScaleFactor(0.7)
                if !compact, !book.author.isBlank {
                    Text(book.author)
                        .font(.caption2)
                        .foregroundStyle(.white.opacity(0.8))
                        .lineLimit(2)
                }
                Spacer(minLength: 0)
                if !compact {
                    Text(book.bookFormat.displayName)
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(.white.opacity(0.7))
                }
            }
            .padding(compact ? 5 : 10)
        }
    }
}
