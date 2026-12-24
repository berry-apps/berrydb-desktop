import BerryAppGroup
import BerryDriverKit
import BerryStore
import Darwin
import Foundation
import SQLite3

/// The SQLite file behind "Open Sample Database": a small fictional store a
/// new install can explore before it has a database of its own.
///
/// The file lives in the app's own data folder, so a sandboxed build opens it
/// without a file the user picked. It is built from `SampleDatabase.sql`, a
/// script kept as readable text so the data can be reviewed in the
/// repository; no prebuilt database file is committed.
enum SampleDatabase {
    static let folderName = "Samples"
    /// The number tells the file from "BerryDB Sample.sqlite", the store of
    /// four tables that version 1.2.2 built. That file may hold changes a
    /// person made, so it stays as it is and keeps its connection.
    static let fileName = "BerryDB Sample 2.sqlite"
    static let scriptName = "SampleDatabase"

    struct BuildError: Error, LocalizedError, Equatable {
        let message: String
        var errorDescription: String? { message }
    }

    /// Where the sample file is kept inside `dataDirectory`, the folder that
    /// holds `store.sqlite`.
    static func fileURL(in dataDirectory: URL = DataDirectory.current()) -> URL {
        dataDirectory
            .appendingPathComponent(folderName, isDirectory: true)
            .appendingPathComponent(fileName, isDirectory: false)
    }

    /// The bundled build script.
    static func script() throws -> String {
        guard let url = berryModuleBundle.url(forResource: scriptName, withExtension: "sql") else {
            throw BuildError(message: L("The sample database script is missing from the app."))
        }
        return try String(contentsOf: url, encoding: .utf8)
    }

    /// Builds the sample file at `url` from `script` unless a file is there
    /// already, so changes made to an earlier copy are kept.
    ///
    /// The script runs into a temporary file in the same folder, which is
    /// renamed into place only once complete: a failed or interrupted build
    /// never leaves a partial database under the final name. The rename uses
    /// `RENAME_EXCL`, so a file another window created in the meantime is
    /// kept rather than replaced (rename(2) on the same volume is atomic;
    /// `renamex_np` and `RENAME_EXCL` are described in its macOS man page).
    static func ensureFile(at url: URL, script: String) throws {
        let fileManager = FileManager.default
        if fileManager.fileExists(atPath: url.path) { return }
        let folder = url.deletingLastPathComponent()
        try fileManager.createDirectory(at: folder, withIntermediateDirectories: true)
        let temporary = folder.appendingPathComponent(".\(url.lastPathComponent).\(UUID().uuidString).building")
        defer {
            // The rollback journal is removed by a successful commit; both
            // are removed here after a failure.
            try? fileManager.removeItem(at: temporary)
            try? fileManager.removeItem(atPath: temporary.path + "-journal")
        }
        try build(at: temporary, script: script)
        if renamex_np(temporary.path, url.path, UInt32(RENAME_EXCL)) != 0 {
            let code = errno
            if code == EEXIST { return }
            throw BuildError(message: String(cString: strerror(code)))
        }
    }

    /// Runs `script` into a new database at `url`, in one transaction with
    /// foreign keys enforced. The file stays in SQLite's default rollback
    /// journal mode: a write-ahead log would leave `-wal` and `-shm` files
    /// beside the temporary name that the rename does not carry along.
    private static func build(at url: URL, script: String) throws {
        var db: OpaquePointer?
        defer { sqlite3_close(db) }
        guard sqlite3_open_v2(url.path, &db, SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE, nil) == SQLITE_OK else {
            throw BuildError(message: db.map { String(cString: sqlite3_errmsg($0)) } ?? L("The sample database could not be created."))
        }
        func run(_ sql: String) throws {
            var message: UnsafeMutablePointer<CChar>?
            guard sqlite3_exec(db, sql, nil, nil, &message) == SQLITE_OK else {
                let text = message.map { String(cString: $0) } ?? String(cString: sqlite3_errmsg(db))
                sqlite3_free(message)
                throw BuildError(message: text)
            }
        }
        try run("PRAGMA foreign_keys = ON")
        try run("BEGIN")
        do {
            try run(script)
            try run("COMMIT")
        } catch {
            try? run("ROLLBACK")
            throw error
        }
    }

    /// The saved SQLite profile whose file is `url`, if any. Paths are
    /// compared through symlinks: a temporary or container path can be
    /// stored as `/var/...` and resolve to `/private/var/...`.
    static func existingProfile(for url: URL, in profiles: [ConnectionProfile]) -> ConnectionProfile? {
        let target = url.standardizedFileURL.resolvingSymlinksInPath().path
        return profiles.first { profile in
            guard profile.driver == .sqlite, let path = profile.filePath else { return false }
            return URL(fileURLWithPath: path).standardizedFileURL.resolvingSymlinksInPath().path == target
        }
    }
}
