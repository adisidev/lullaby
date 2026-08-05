import SwiftUI

/// The inline field `/` opens, pinned to the top of the reader over whatever
/// is behind it (text, PDF pages or RSVP).
///
/// While it is up, `ReaderView` takes its whole bare-key layer down and
/// `ReaderPDFView`'s handler refuses everything: typing has to be typing, so
/// there is no interpreter in the loop at all. Return runs the search and
/// closes; Esc closes without moving.
struct ReaderSearchBar: View {
    @Binding var query: String
    var onSubmit: () -> Void
    var onCancel: () -> Void

    @FocusState private var isFocused: Bool

    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: "magnifyingglass")
                .font(.caption)
                .foregroundStyle(.secondary)

            TextField("Find in book", text: $query)
                .textFieldStyle(.plain)
                .focused($isFocused)
                .submitLabel(.search)
                .onSubmit(onSubmit)
                #if os(iOS)
                .autocorrectionDisabled()
                .textInputAutocapitalization(.never)
                #endif

            if !query.isEmpty {
                Button {
                    query = ""
                    isFocused = true
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .foregroundStyle(.tertiary)
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Clear")
            }

            Button("Done", action: onCancel)
                .buttonStyle(.plain)
                .font(.caption.weight(.medium))
                .foregroundStyle(.secondary)
                .keyboardShortcut(.cancelAction)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 9)
        .frame(maxWidth: 420)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous)
            .strokeBorder(.primary.opacity(0.08)))
        .shadow(radius: 10, y: 4)
        .padding(.top, 10)
        .padding(.horizontal, 16)
        .onAppear { isFocused = true }
        .transition(.move(edge: .top).combined(with: .opacity))
    }
}

/// The one-word aside the reader uses for "wrapped", "not found" and
/// "mark a" — loud enough to notice, quiet enough to ignore.
struct ReaderHintPill: View {
    let text: String

    var body: some View {
        Text(text)
            .font(.caption.weight(.medium))
            .monospacedDigit()
            .padding(.horizontal, 10)
            .padding(.vertical, 6)
            .background(.regularMaterial, in: Capsule())
            .overlay(Capsule().strokeBorder(.primary.opacity(0.08)))
            .foregroundStyle(.secondary)
            .shadow(radius: 6, y: 2)
            .padding(.top, 12)
            .padding(.trailing, 16)
            .transition(.opacity)
            .accessibilityHidden(true)
    }
}
