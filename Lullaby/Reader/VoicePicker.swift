import AVFoundation
import SwiftUI

/// Every installed `AVSpeechSynthesisVoice`, grouped by language, with the
/// quality label the system reports (Default / Enhanced / Premium).
struct VoicePicker: View {
    @Binding var selection: String?
    var onSelect: (String?) -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var groups: [(language: String, voices: [VoiceOption])] = []
    @State private var search = ""

    var body: some View {
        NavigationStack {
            List {
                Section {
                    Button {
                        selection = nil
                        onSelect(nil)
                        dismiss()
                    } label: {
                        row(title: "System default",
                            subtitle: VoiceCatalog.option(for: VoiceCatalog.defaultIdentifier)?.name ?? "Automatic",
                            quality: nil,
                            isSelected: selection == nil)
                    }
                    .buttonStyle(.plain)
                }

                ForEach(filteredGroups, id: \.language) { group in
                    Section(group.language) {
                        ForEach(group.voices) { voice in
                            Button {
                                selection = voice.id
                                onSelect(voice.id)
                                dismiss()
                            } label: {
                                row(title: voice.name,
                                    subtitle: voice.language,
                                    quality: voice.quality,
                                    isSelected: selection == voice.id)
                            }
                            .buttonStyle(.plain)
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
        .task { groups = VoiceCatalog.grouped() }
        #if os(macOS)
        .frame(minWidth: 420, minHeight: 480)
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
