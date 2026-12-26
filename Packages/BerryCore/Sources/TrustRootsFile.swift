import Foundation

/// Lifetime of the PEM files `writePEMFile(in:)` writes: `ToolRunFile`
/// creates, locks and sweeps them.
extension KeychainTrustRoots {
    /// An unlocked file younger than a day is kept. A child started with
    /// Foundation's Process keeps running after its parent is killed
    /// (verified on macOS 27.2: `/bin/sleep` started with Process was
    /// reparented to launchd after `kill -9` of the parent), so psql or
    /// pg_restore started by a run that crashed can outlive the lock and
    /// still open the file when it reconnects. A leftover file costs disk
    /// space only, as it holds public root certificates.
    static let fileKind = ToolRunFile.Kind(
        namePrefix: "berrydb-trust-roots-", nameSuffix: ".pem", staleAge: 24 * 60 * 60
    )

    /// Sweeps stale files from `directory`, then creates a new file there
    /// holding `contents`, readable by its owner only, and keeps it locked
    /// until `removeFile(_:)`.
    static func writeLockedFile(_ contents: Data, in directory: URL) throws -> URL {
        try ToolRunFile.write(contents, kind: fileKind, in: directory)
    }

    /// Removes a file a run is done with, then releases its lock.
    public static func removeFile(_ url: URL) {
        ToolRunFile.remove(url)
    }

    /// Removes the files this type wrote in `directory` that no process
    /// holds locked and that are older than `minimumAge`.
    static func removeStaleFiles(in directory: URL, olderThan minimumAge: TimeInterval, now: Date = Date()) {
        ToolRunFile.removeStale(kind: fileKind, in: directory, olderThan: minimumAge, now: now)
    }
}
