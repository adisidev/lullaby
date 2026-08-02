import SwiftUI

/// Cover (or a generated placeholder), title, author, progress bar and
/// "% · ~time left".
struct BookCard: View {
    let book: Book
    let speedMultiplier: Double

    private var coverImage: PlatformImage? {
        guard let data = book.coverData else { return nil }
        return CoverImage.image(from: data)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            cover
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

                Text(subtitle)
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .monospacedDigit()
                    .lineLimit(1)
            }
        }
        .padding(8)
        .contentShape(Rectangle())
        .accessibilityElement(children: .combine)
        .accessibilityLabel("\(book.displayTitle). \(subtitle)")
    }

    private var subtitle: String {
        let percent = "\(book.progressPercent)%"
        guard book.totalWords > 0 else { return percent }
        if book.progress >= 0.999 { return "\(percent) · finished" }
        let remaining = book.estimatedSecondsRemaining(multiplier: speedMultiplier)
        return "\(percent) · \(DurationFormatter.timeLeft(remaining))"
    }

    @ViewBuilder
    private var cover: some View {
        if let coverImage {
            Image(platformImage: coverImage)
                .resizable()
                .aspectRatio(contentMode: .fill)
        } else {
            PlaceholderCover(book: book)
        }
    }
}

/// Deterministic generated cover for files that carry no artwork.
struct PlaceholderCover: View {
    let book: Book

    private var hue: Double {
        let hash = abs(book.displayTitle.hashValue % 360)
        return Double(hash) / 360.0
    }

    var body: some View {
        ZStack(alignment: .topLeading) {
            Rectangle()
                .fill(Color(hue: hue, saturation: 0.32, brightness: 0.46))
            VStack(alignment: .leading, spacing: 6) {
                Text(book.displayTitle)
                    .font(.callout.weight(.bold))
                    .foregroundStyle(.white)
                    .lineLimit(4)
                    .minimumScaleFactor(0.7)
                if !book.author.isBlank {
                    Text(book.author)
                        .font(.caption2)
                        .foregroundStyle(.white.opacity(0.8))
                        .lineLimit(2)
                }
                Spacer(minLength: 0)
                Text(book.bookFormat.displayName)
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(.white.opacity(0.7))
            }
            .padding(10)
        }
    }
}
