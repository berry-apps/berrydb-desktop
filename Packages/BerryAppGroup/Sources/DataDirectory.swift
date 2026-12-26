import Foundation
import Synchronization

/// The folder that holds the app's data: the store, `known_hosts`,
/// `license.blob`, the MCP audit log, `backups/`, `skills/` and `Samples/`,
/// where the sample database is built.
///
/// A sandboxed process reaches only its own containers, so the data moves
/// into the application group container the app shares with the
/// berrydb-mcp helper
/// (https://developer.apple.com/documentation/bundleresources/entitlements/com.apple.security.application-groups).
/// A build without the application-groups entitlement, such as a debug
/// build, keeps using `Application Support/BerryDB`.
public enum DataDirectory {
    /// Written into the group container by `DataDirectoryMigration` once the
    /// legacy data is all there, and the last thing it writes.
    public static let migrationMarkerName = ".migrated-from-legacy"

    /// The folder this build reads and writes. Computed without creating
    /// anything, on the first call, and the same for the rest of the
    /// process: a marker written later must not move half of the app's files
    /// to another folder. The app runs `DataDirectoryMigration` before
    /// anything asks.
    public static func current() -> URL {
        resolved.value { resolve(groupContainer: AppGroup.containerURL(), legacy: legacy()) }
    }

    /// Whether `current()` has been answered in this process.
    public static var isResolved: Bool { resolved.isResolved }

    private static let resolved = ResolvedOnce()

    /// `Application Support/BerryDB`, where every earlier version kept its
    /// data. In a sandboxed process FileManager answers the Application
    /// Support folder inside the app's container, where macOS moves the
    /// folder from the home folder on the sandboxed app's first launch
    /// (deploy/container-migration.plist says why and how that was
    /// observed). From then on the original folder no longer exists, so an
    /// older, unsandboxed version opened after a downgrade starts without
    /// that data.
    public static func legacy() -> URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("BerryDB", isDirectory: true)
    }

    /// A folder looked up on first use and kept.
    final class ResolvedOnce: Sendable {
        private let url = Mutex<URL?>(nil)

        var isResolved: Bool { url.withLock { $0 != nil } }

        func value(_ resolve: () -> URL) -> URL {
            url.withLock { stored in
                if let known = stored { return known }
                let found = resolve()
                stored = found
                return found
            }
        }
    }

    /// The group container only once the migration has finished there. A
    /// launch whose migration failed keeps using the legacy folder, where
    /// the data still is, rather than starting an empty store in the group
    /// container that the next migration would have to treat as the user's.
    static func resolve(groupContainer: URL?, legacy: URL) -> URL {
        guard let groupContainer,
              FileManager.default.fileExists(atPath: groupContainer.appendingPathComponent(migrationMarkerName).path)
        else { return legacy }
        return groupContainer
    }
}
