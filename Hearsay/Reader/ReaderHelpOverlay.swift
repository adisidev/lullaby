import SwiftUI

/// The `?` panel, generated entirely from `ReaderKeyCommands` so it cannot
/// drift from the table that actually dispatches the keys.
///
/// Dismissed by `?` again, by Esc, or by clicking anywhere outside it.
struct ReaderHelpOverlay: View {
    var onDismiss: () -> Void

    private let sections = ReaderKeyCommands.helpSections

    var body: some View {
        ZStack {
            // Click-away. Behind the panel, above everything else.
            Color.black.opacity(0.28)
                .ignoresSafeArea()
                .contentShape(Rectangle())
                .onTapGesture(perform: onDismiss)

            panel
                .padding(24)
        }
        .transition(.opacity)
    }

    private var panel: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                Text("Keyboard")
                    .font(.headline)
                Spacer(minLength: 12)
                Button(action: onDismiss) {
                    Image(systemName: "xmark.circle.fill")
                        .font(.title3)
                        .foregroundStyle(.tertiary)
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Close keyboard help")
            }
            .padding(.horizontal, 20)
            .padding(.top, 18)
            .padding(.bottom, 12)

            Divider()

            ScrollView {
                LazyVStack(alignment: .leading, spacing: 18) {
                    ForEach(sections) { section in
                        VStack(alignment: .leading, spacing: 6) {
                            Text(section.title.uppercased())
                                .font(.caption2.weight(.semibold))
                                .foregroundStyle(.secondary)
                                .padding(.bottom, 2)
                            ForEach(section.rows) { row in
                                HStack(alignment: .firstTextBaseline, spacing: 12) {
                                    Text(row.keys)
                                        .font(.system(.footnote, design: .monospaced).weight(.semibold))
                                        // Wide enough for the longest key
                                        // label the table can produce, which is
                                        // the ⌥⌘-arrow row, not a bare key.
                                        .frame(width: 82, alignment: .leading)
                                    Text(row.detail)
                                        .font(.footnote)
                                        .foregroundStyle(.secondary)
                                    Spacer(minLength: 0)
                                }
                            }
                        }
                    }

                    Divider()
                        .padding(.top, 2)

                    VStack(alignment: .leading, spacing: 6) {
                        ForEach(ReaderKeyCommands.helpFootnotes, id: \.self) { note in
                            Text(note)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                    }
                }
                .padding(.horizontal, 20)
                .padding(.vertical, 18)
            }
        }
        .frame(maxWidth: 460, maxHeight: 560)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 16, style: .continuous)
            .strokeBorder(.primary.opacity(0.08)))
        .shadow(radius: 24, y: 8)
    }
}
