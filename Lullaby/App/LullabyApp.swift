import SwiftData
import SwiftUI

@main
struct LullabyApp: App {
    @State private var appState = AppState()

    var body: some Scene {
        WindowGroup {
            LibraryView()
                .environment(appState)
        }
        .modelContainer(Persistence.container)
        .defaultSize(width: 1080, height: 720)
        .commands {
            CommandGroup(replacing: .newItem) {}
        }

        #if os(macOS)
        Settings {
            SettingsView()
                .environment(appState)
                .frame(width: 420)
        }
        .modelContainer(Persistence.container)
        #endif
    }
}

/// Shown as a sheet on iOS and as the Settings scene on macOS. Surfaces
/// which storage mode actually resolved at launch (spec: "log which mode is
/// active; surface it subtly").
struct SettingsView: View {
    @Environment(AppState.self) private var appState
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        @Bindable var appState = appState

        Form {
            Section("Playback") {
                HStack {
                    Text("Default speed")
                    Spacer()
                    Text(RateMapper.format(appState.speedMultiplier))
                        .foregroundStyle(.secondary)
                        .monospacedDigit()
                }
                Slider(value: $appState.speedMultiplier,
                       in: RateMapper.minMultiplier...RateMapper.maxMultiplier,
                       step: 0.05)
                HStack {
                    Text("Voice")
                    Spacer()
                    Text(VoiceCatalog.option(for: appState.voiceIdentifier)?.name ?? "System default")
                        .foregroundStyle(.secondary)
                }
            }

            Section("Reader") {
                HStack {
                    Text("Text size")
                    Spacer()
                    Text("\(Int(appState.readerFontSize)) pt")
                        .foregroundStyle(.secondary)
                        .monospacedDigit()
                }
                Slider(value: $appState.readerFontSize, in: 14...32, step: 1)
            }

            Section("Storage") {
                LabeledContent("Library", value: appState.storageMode.rawValue)
                LabeledContent("Book files", value: appState.fileStorageDescription)
                Text(appState.storageMode.explanation)
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }

            Section("About") {
                LabeledContent("Lullaby", value: Self.versionString)
            }
        }
        .formStyle(.grouped)
        #if os(iOS)
        .navigationTitle("Settings")
        .toolbar {
            ToolbarItem(placement: .confirmationAction) {
                Button("Done") { dismiss() }
            }
        }
        #endif
    }

    static var versionString: String {
        let info = Bundle.main.infoDictionary
        let version = info?["CFBundleShortVersionString"] as? String ?? "1.0"
        let build = info?["CFBundleVersion"] as? String ?? "1"
        return "\(version) (\(build))"
    }
}
