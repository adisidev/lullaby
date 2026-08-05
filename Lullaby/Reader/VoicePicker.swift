import AVFoundation
import SwiftUI

/// Every installed `AVSpeechSynthesisVoice`, grouped by language, with the
/// quality label the system reports (Default / Enhanced / Premium) and a
/// speaker button that plays one sentence in it (v1.5 §G2).
struct VoicePicker: View {
    @Binding var selection: String?
    /// The rate the reader is set to, so a preview sounds like the book will.
    var multiplier: Double = 1.0
    var onSelect: (String?) -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var groups: [(language: String, voices: [VoiceOption])] = []
    @State private var search = ""
    /// True when a voice is selected that this device no longer has — the book
    /// synced from a Mac with Premium voices installed, or the voice was
    /// deleted in Settings. Without this the picker showed *no* checkmark
    /// anywhere and looked broken.
    @State private var selectionIsMissing = false
    /// Its own synthesizer: previewing must not disturb the reading engine or
    /// the duration model's renderer.
    @State private var previewer = VoicePreviewer()

    var body: some View {
        NavigationStack {
            List {
                if selectionIsMissing {
                    Section {
                        row(title: "Previously selected voice is unavailable",
                            subtitle: "It isn't installed on this device — pick another below",
                            quality: nil,
                            isSelected: true)
                    }
                }

                Section {
                    voiceRow(title: "System default",
                             subtitle: VoiceCatalog.option(for: VoiceCatalog.defaultIdentifier)?.name ?? "Automatic",
                             quality: nil,
                             identifier: nil,
                             isSelected: selection == nil && !selectionIsMissing)
                }

                ForEach(filteredGroups, id: \.language) { group in
                    Section(group.language) {
                        ForEach(group.voices) { voice in
                            voiceRow(title: voice.name,
                                     subtitle: voice.language,
                                     quality: voice.quality,
                                     identifier: voice.id,
                                     isSelected: selection == voice.id)
                        }
                    }
                }
            }
            .searchable(text: $search, prompt: "Search voices")
            .navigationTitle("Voice")
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Done") { dismiss() }
                }
            }
        }
        .task {
            groups = VoiceCatalog.grouped()
            selectionIsMissing = selection != nil && VoiceCatalog.option(for: selection) == nil
        }
        .onChange(of: selection) { _, _ in
            selectionIsMissing = selection != nil && VoiceCatalog.option(for: selection) == nil
        }
        // Leaving the picker must never leave a sample talking over the book.
        .onDisappear { previewer.stop() }
        #if os(macOS)
        .frame(minWidth: 460, minHeight: 480)
        #endif
    }

    private var filteredGroups: [(language: String, voices: [VoiceOption])] {
        guard !search.isBlank else { return groups }
        let needle = search.lowercased()
        return groups.compactMap { group in
            let matches = group.voices.filter {
                $0.name.lowercased().contains(needle) || group.language.lowercased().contains(needle)
            }
            return matches.isEmpty ? nil : (language: group.language, voices: matches)
        }
    }

    /// The selection button and the preview button are *siblings*, not nested:
    /// a button inside another button's label is not independently tappable on
    /// either platform.
    private func voiceRow(title: String,
                          subtitle: String,
                          quality: String?,
                          identifier: String?,
                          isSelected: Bool) -> some View {
        HStack(spacing: 8) {
            Button {
                previewer.stop()
                selection = identifier
                onSelect(identifier)
                dismiss()
            } label: {
                row(title: title, subtitle: subtitle, quality: quality, isSelected: isSelected)
            }
            .buttonStyle(.plain)
            .accessibilityLabel("\(title), \(subtitle)\(quality.map { ", \($0) quality" } ?? "")")
            .accessibilityValue(isSelected ? "Selected" : "")

            previewButton(title: title, identifier: identifier)
        }
    }

    private func previewButton(title: String, identifier: String?) -> some View {
        let isSpeaking = previewer.isSpeaking(voiceIdentifier: identifier)
        return Button {
            if isSpeaking {
                previewer.stop()
            } else {
                previewer.play(voiceIdentifier: identifier, multiplier: multiplier)
            }
        } label: {
            Image(systemName: isSpeaking ? "speaker.wave.2.fill" : "speaker.wave.2")
                .foregroundStyle(isSpeaking ? Color.accentColor : Color.secondary)
                .frame(width: 34, height: 34)
                .contentShape(Rectangle())
        }
        .buttonStyle(.borderless)
        .help("Hear a sample of \(title)")
        .accessibilityLabel(isSpeaking ? "Stop the sample of \(title)" : "Hear a sample of \(title)")
    }

    private func row(title: String, subtitle: String, quality: String?, isSelected: Bool) -> some View {
        HStack(spacing: 10) {
            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                Text(subtitle)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            Spacer()
            if let quality {
                Text(quality)
                    .font(.caption2.weight(.medium))
                    .padding(.horizontal, 7)
                    .padding(.vertical, 3)
                    .background(qualityTint(quality).opacity(0.16), in: Capsule())
                    .foregroundStyle(qualityTint(quality))
            }
            Image(systemName: "checkmark")
                .foregroundStyle(Color.accentColor)
                .opacity(isSelected ? 1 : 0)
        }
        .contentShape(Rectangle())
    }

    private func qualityTint(_ quality: String) -> Color {
        switch quality {
        case "Premium": return .purple
        case "Enhanced": return .blue
        default: return .secondary
        }
    }
}
