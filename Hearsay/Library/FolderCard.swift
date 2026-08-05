import SwiftUI

/// A folder in the library grid (v1.3 §4), Books-app style: a 2×2 stack of up
/// to four covers, the folder's name, how many books are in it and how long
/// they would take to finish at the current speed.
struct FolderCard: View {
    let folder: Folder
    let speedMultiplier: Double

    private var covers: [Book] { Array(folder.sortedBooks.prefix(4)) }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            miniGrid
                .aspectRatio(2.0 / 3.0, contentMode: .fit)
                .frame(maxWidth: .infinity)
                .background(.quaternary.opacity(0.5))
                .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .strokeBorder(.primary.opacity(0.08))
                )
                .shadow(color: .black.opacity(0.16), radius: 6, x: 0, y: 3)

            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 4) {
                    Image(systemName: "folder.fill")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                    Text(folder.displayName)
                        .font(.subheadline.weight(.semibold))
                        .lineLimit(2)
                        .multilineTextAlignment(.leading)
                }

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
        .accessibilityLabel("\(folder.displayName), folder. \(spokenSubtitle)")
        .accessibilityAddTraits(.isButton)
    }

    /// Two rows of two. Missing covers leave their slot empty rather than
    /// stretching the remaining ones, so a two-book folder still reads as a
    /// stack rather than as one wide cover.
    private var miniGrid: some View {
        GeometryReader { geometry in
            let spacing: CGFloat = 5
            let inset: CGFloat = 7
            let width = max(0, (geometry.size.width - inset * 2 - spacing) / 2)
            let height = max(0, (geometry.size.height - inset * 2 - spacing) / 2)

            if covers.isEmpty {
                emptyPlaceholder
                    .frame(width: geometry.size.width, height: geometry.size.height)
            } else {
                VStack(spacing: spacing) {
                    ForEach(0..<2, id: \.self) { row in
                        HStack(spacing: spacing) {
                            ForEach(0..<2, id: \.self) { column in
                                slot(at: row * 2 + column)
                                    .frame(width: width, height: height)
                            }
                        }
                    }
                }
                .padding(inset)
            }
        }
    }

    @ViewBuilder
    private func slot(at index: Int) -> some View {
        if covers.indices.contains(index) {
            CoverThumb(book: covers[index], compact: true)
                .clipShape(RoundedRectangle(cornerRadius: 3, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: 3, style: .continuous)
                        .strokeBorder(.primary.opacity(0.06))
                )
        } else {
            RoundedRectangle(cornerRadius: 3, style: .continuous)
                .fill(.primary.opacity(0.05))
        }
    }

    private var emptyPlaceholder: some View {
        VStack(spacing: 6) {
            Image(systemName: "folder")
                .font(.system(size: 26))
                .foregroundStyle(.tertiary)
            Text("Empty")
                .font(.caption2)
                .foregroundStyle(.tertiary)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private var subtitle: String {
        let count = folder.bookCount
        guard count > 0 else { return "No books" }
        let books = count == 1 ? "1 book" : "\(count) books"
        let remaining = folder.estimatedSecondsRemaining(multiplier: speedMultiplier)
        guard remaining > 0 else { return books }
        return "\(books) · \(DurationFormatter.timeLeft(remaining))"
    }

    /// "3 books, about 9 hours 40 minutes left" (v1.5 §G5).
    private var spokenSubtitle: String {
        let count = folder.bookCount
        guard count > 0 else { return "No books" }
        let books = count == 1 ? "1 book" : "\(count) books"
        let remaining = folder.estimatedSecondsRemaining(multiplier: speedMultiplier)
        guard remaining > 0 else { return books }
        return "\(books), about \(DurationFormatter.spoken(remaining)) left"
    }
}
