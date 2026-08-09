import os
import SwiftData
import SwiftUI

@main
struct HearsayApp: App {
    @State private var appState = AppState()
    /// One recorder for the whole app: `SpeechEngine` takes it by default,
    /// `AppState` reports RSVP into it, and the achievement banner reads its
    /// queue out of the environment.
    @State private var stats = StatsRecorder.shared
    /// Books arriving from outside the app (Finder's Open With, the iOS share
    /// sheet, a double-clicked PDF) go through the same importer the library's
    /// picker uses — it already does duplicate detection, so opening a book
    /// that is already on the shelf re-uses the row and its reading position.
    @State private var openURLImporter = ImportController()

    private static let logger = Logger(subsystem: "zip.adi.hearsay", category: "OpenURL")

    var body: some Scene {
        WindowGroup {
            LibraryView()
                .environment(appState)
                .environment(stats)
                .environment(openURLImporter)
                // Fires on both platforms for the document types declared in
                // `project.yml`'s `CFBundleDocumentTypes`, and for anything
                // handed over while the app is already running.
                .onOpenURL { url in
                    open(url)
                }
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
                .environment(stats)
                .frame(width: 420)
        }
        .modelContainer(Persistence.container)
        #endif
    }

    /// Imports a file the system handed us.
    ///
    /// The URL may be security-scoped (an iOS share-sheet item, a sandboxed
    /// Mac's Open With) — `FileStore` takes and releases the scope around every
    /// read it does, so nothing else has to be held here. Non-book URLs are
    /// passed through too: `ImportController` counts and reports them rather
    /// than failing loudly, which is the right answer for a stray `.txt`
    /// dropped on the Dock icon.
    private func open(_ url: URL) {
        guard url.isFileURL else {
            Self.logger.notice("Ignoring a non-file URL handed to the app.")
            return
        }
        Task {
            await openURLImporter.importFiles([url],
                                              into: nil,
                                              context: Persistence.container.mainContext)
        }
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
                    Text(RateMapper.formatWPM(RateMapper.wpm(for: appState.speedMultiplier)))
                        .foregroundStyle(.secondary)
                        .monospacedDigit()
                }
                Slider(value: Binding(get: { RateMapper.wpm(for: appState.speedMultiplier) },
                                      set: { appState.speedMultiplier = RateMapper.multiplier(forWPM: $0) }),
                       in: RateMapper.minWPM...RateMapper.maxWPM,
                       step: 5)
                HStack {
                    Text("Voice")
                    Spacer()
                    Text(VoiceCatalog.option(for: appState.voiceIdentifier)?.name ?? "System default")
                        .foregroundStyle(.secondary)
                }
                Text("""
                    Very fast rates depend on the voice. The compact voices that ship with the \
                    system start to garble a few hundred words per minute below the top of the \
                    slider; Enhanced and Premium voices stay intelligible much longer. Download \
                    them in Settings ▸ Accessibility ▸ Spoken Content ▸ Voices.
                    """)
                    .font(.footnote)
                    .foregroundStyle(.secondary)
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
                Text("Applies to reflowed text. PDFs are shown as their own pages, at their own size.")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                Toggle("Rich formatting", isOn: $appState.richFormattingEnabled)
                Text("""
                    Shows the emphasis an EPUB carried — italics, bold, code — in the reflowed \
                    text. The voice is unaffected: system speech has no emphasis to give.
                    """)
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }

            Section("Storage") {
                LabeledContent("Library", value: appState.storageMode.rawValue)
                LabeledContent("Book files", value: appState.fileStorageDescription)
                Text(appState.storageMode.explanation)
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }

            Section("About") {
                LabeledContent("hearsay", value: Self.versionString)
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
