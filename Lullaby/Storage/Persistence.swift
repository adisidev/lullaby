import Foundation
import Security
import SwiftData
import os

/// Builds the SwiftData container, preferring CloudKit and degrading
/// gracefully all the way down to an in-memory store so the app always
/// launches — including verification builds made with
/// `CODE_SIGNING_ALLOWED=NO`, where the iCloud entitlement is absent.
enum Persistence {
    enum Mode: String {
        case cloudKit = "iCloud"
        case local = "On this device"
        case memory = "Temporary (in-memory)"

        var explanation: String {
            switch self {
            case .cloudKit:
                return "Library, folders and reading positions sync with iCloud."
            case .local:
                return "iCloud is unavailable, so your library is stored on this device only."
            case .memory:
                return "The on-disk store couldn't be opened; this session won't be saved."
            }
        }
    }

    static let cloudKitContainerIdentifier = "iCloud.zip.adi.lullaby"

    private static let logger = Logger(subsystem: "zip.adi.lullaby", category: "Persistence")

    /// Adding entities to a CloudKit-mirrored schema is safe (they simply
    /// appear as new record types); the v1.4 stats models join the same
    /// container so they inherit the same three-step degradation.
    static let schema = Schema([Book.self, Folder.self, ListeningDay.self, AchievementState.self])

    /// Resolved once at launch.
    static let shared: (container: ModelContainer, mode: Mode) = make()

    static var container: ModelContainer { shared.container }
    static var mode: Mode { shared.mode }

    /// `ModelContainer(cloudKitDatabase: .private(...))` happily *constructs*
    /// without the iCloud entitlement and then traps inside CoreData's
    /// CloudKit mirroring a moment later, on a background queue — so
    /// `try`/`catch` alone cannot save us. We therefore refuse to ask for
    /// CloudKit unless the running binary genuinely carries the entitlement.
    ///
    /// On macOS that is checked directly against the code signature (this is
    /// what makes `CODE_SIGNING_ALLOWED=NO` verification builds fall back to
    /// a local store instead of crashing). `SecTask` is macOS-only, so on
    /// iOS we use the ubiquity identity token, which is nil both without the
    /// entitlement and when the user is signed out of iCloud.
    static var isCloudKitAvailable: Bool {
        #if os(macOS)
        guard let task = SecTaskCreateFromSelf(nil) else { return false }
        guard let value = SecTaskCopyValueForEntitlement(task,
                                                         "com.apple.developer.icloud-services" as CFString,
                                                         nil) else { return false }
        guard let services = value as? [String] else { return false }
        return services.contains("CloudKit") && FileManager.default.ubiquityIdentityToken != nil
        #else
        return FileManager.default.ubiquityIdentityToken != nil
        #endif
    }

    private static func make() -> (ModelContainer, Mode) {
        // 1. CloudKit-backed store.
        if isCloudKitAvailable {
            do {
                let configuration = ModelConfiguration(
                    "Lullaby",
                    schema: schema,
                    cloudKitDatabase: .private(cloudKitContainerIdentifier)
                )
                let container = try ModelContainer(for: schema, configurations: [configuration])
                logger.info("SwiftData container running in CloudKit mode.")
                return (container, .cloudKit)
            } catch {
                logger.notice("CloudKit container unavailable (\(error.localizedDescription, privacy: .public)); falling back to a local store.")
            }
        } else {
            logger.notice("No iCloud entitlement or account — using a local store.")
        }

        // 2. Local-only on-disk store.
        do {
            let configuration = ModelConfiguration("Lullaby", schema: schema, cloudKitDatabase: .none)
            let container = try ModelContainer(for: schema, configurations: [configuration])
            logger.info("SwiftData container running in local mode.")
            return (container, .local)
        } catch {
            logger.error("Local store unavailable (\(error.localizedDescription, privacy: .public)); falling back to memory.")
        }

        // 3. Last resort — never crash on launch.
        do {
            let configuration = ModelConfiguration(schema: schema, isStoredInMemoryOnly: true)
            let container = try ModelContainer(for: schema, configurations: [configuration])
            return (container, .memory)
        } catch {
            fatalError("Unable to create any SwiftData container: \(error)")
        }
    }
}
