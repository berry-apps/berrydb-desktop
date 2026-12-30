import AppKit
import BerryAppGroup
import BerryCore
import BerryCredentials
import BerryStore
import Foundation
import os

/// Moves the app's data into the application group container before
/// anything opens the store.
enum DataDirectoryLaunch {
    private static let log = Logger(subsystem: "dev.berrydb", category: "data-directory")

    /// Runs synchronously at the start of `BerryDBApp.init()`: `StoreUpgrade`
    /// looks at the store right after it, the workspace opens the store when
    /// the scene body is first evaluated at the earliest, and the relay
    /// and the settings panes open it later still. Once the migration is
    /// done, the cost of a launch is two entitlement checks and three file
    /// lookups: the migration marker, and the import request and plan of a
    /// sandboxed build. A build without the application-groups entitlement has no
    /// group container and keeps its data in Application Support.
    static func migrate() {
        // `DataDirectory.current()` keeps its first answer for the process,
        // so a lookup before this point would pin the legacy folder for this
        // launch even after a successful migration.
        if DataDirectory.isResolved {
            log.fault("The data folder was looked up before the data migration ran")
        }
        guard let group = AppGroup.containerURL() else { return }
        do {
            let outcome = try DataDirectoryMigration.runIfNeeded(
                legacy: DataDirectory.legacy(), target: group, copyStore: BerryStore.copyStore(from:to:)
            )
            if case .migrated(let movedAside) = outcome, !movedAside.isEmpty {
                log.notice("Data migration moved the group container's earlier copies aside as .<name>.pre-migration: \(movedAside.joined(separator: ", "), privacy: .public)")
            }
            // The import is for sandboxed builds, which cannot read the home
            // folder's Application Support; `group` is the folder
            // `LegacyDataImport.folder()` answers there.
            if AppGroup.isSandboxed() {
                if outcome == .nothingToMigrate { LegacyDataImport.recordOffer(in: group) }
                if LegacyDataImport.hasPendingWork(in: group) {
                    // Before the import, so that one cut short after its last
                    // step does not leave the passwords behind.
                    KeychainService.forgetMoveFromLoginKeychain()
                    importRequestedFolder(into: group)
                }
            }
        } catch {
            // `DataDirectory.current()` answers the legacy folder until the
            // migration finishes, so this launch runs on the data where it is
            // and the next launch tries again. The error names file paths,
            // which hold the user name, so it keeps the default redaction.
            log.error("Data migration failed; using the legacy folder: \(error.localizedDescription)")
        }
    }

    /// Imports a folder chosen in "Import Data from an Earlier Version…",
    /// which saved it as a bookmark and quit, so that no store is open.
    ///
    /// Another running instance may still have the store open: one that is
    /// quitting keeps it for up to 3 seconds while its sessions close, and a
    /// second copy of the app installed elsewhere can run beside this one.
    /// `runPendingRequest` asks once it holds the import lock, and the
    /// import then waits for a later launch rather than replace files under
    /// an open connection. Returning only after that lock was released is
    /// what keeps this instance from opening the store while another one
    /// imports.
    private static func importRequestedFolder(into folder: URL) {
        let ownID = ProcessInfo.processInfo.processIdentifier
        let bundleID = Bundle.main.bundleIdentifier
        let outcome = LegacyDataImport.runPendingRequest(
            in: folder,
            otherInstanceRunning: {
                guard let bundleID else { return false }
                return NSRunningApplication.runningApplications(withBundleIdentifier: bundleID)
                    .contains { $0.processIdentifier != ownID }
            },
            open: { bookmark in
                var isStale = false
                let url = try URL(
                    resolvingBookmarkData: bookmark, options: [.withSecurityScope, .withoutUI],
                    relativeTo: nil, bookmarkDataIsStale: &isStale
                )
                // Resolution succeeds for stale data too, and reports it so
                // that a new bookmark can be made from the URL
                // (https://developer.apple.com/documentation/foundation/url/init(resolvingbookmarkdata:options:relativeto:bookmarkdataisstale:)).
                // This one is used once and then removed, so it is not
                // renewed.
                guard url.startAccessingSecurityScopedResource() else { throw CocoaError(.fileReadNoPermission) }
                return (url, { url.stopAccessingSecurityScopedResource() })
            },
            checkStore: DataDirectoryMigration.quickCheck,
            copyStore: BerryStore.copyStore(from:to:)
        )
        if case .imported(let movedAside) = outcome {
            log.notice("Imported the data folder of an earlier version; earlier copies moved aside as .<name>.pre-import: \(movedAside.joined(separator: ", "), privacy: .public)")
        }
    }
}
