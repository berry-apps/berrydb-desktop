import BerryAppGroup
import BerryDriverKit
import BerryStore
import Darwin
import Foundation
import SQLite3

/// The SQLite files behind "Open Sample Database": a small fictional store a
/// new install can explore before it has a database of its own, and the same
/// store one version of its schema later.
///
/// The files live in the app's own data folder, so a sandboxed build opens
/// them without a file the user picked. They are built from scripts kept as
/// readable text, so the data can be reviewed in the repository; no prebuilt
/// database file is committed.
enum SampleDatabase {
    enum Edition: CaseIterable, Sendable {
        /// The store, built from `SampleDatabase.sql`. It comes with a
        /// recorded schema history.
        case store
        /// The store with a new column, a changed type and one index less:
        /// `SampleDatabaseLater.sql` run after the first script.
        case later

        /// The number tells the first file from "BerryDB Sample.sqlite", the
        /// store of four tables that version 1.2.2 built. That file may hold
        /// changes a person made, so it stays as it is and keeps its
        /// connection.
        var fileName: String {
            switch self {
            case .store: "BerryDB Sample 2.sqlite"
            case .later: "BerryDB Sample 2 Later.sqlite"
            }
        }

        /// The name in the connection list, different for each edition.
        var profileName: String {
            switch self {
            case .store: L("Sample Database")
            case .later: L("Sample Database (Next Schema Version)")
            }
        }
    }

    static let folderName = "Samples"
    static let scriptName = "SampleDatabase"
    static let laterScriptName = "SampleDatabaseLater"

    struct BuildError: Error, LocalizedError, Equatable {
        let message: String
        var errorDescription: String? { message }
    }

    /// Where a sample file is kept inside `dataDirectory`, the folder that
    /// holds `store.sqlite`.
    static func fileURL(_ edition: Edition = .store, in dataDirectory: URL = DataDirectory.current()) -> URL {
        dataDirectory
            .appendingPathComponent(folderName, isDirectory: true)
            .appendingPathComponent(edition.fileName, isDirectory: false)
    }

    /// The edition whose file in `dataDirectory` is the one `profile` opens,
    /// or nil for every other connection. Only such a file is ever built
    /// again: a reset never takes its target from the path a profile stores.
    ///
    /// The file name is compared first, because the menu of every connection
    /// asks and resolving the links of a path reads the disk.
    static func edition(of profile: ConnectionProfile, in dataDirectory: URL = DataDirectory.current()) -> Edition? {
        guard let name = profile.filePath.map({ URL(fileURLWithPath: $0).lastPathComponent }),
              let edition = Edition.allCases.first(where: { $0.fileName == name }),
              existingProfile(for: fileURL(edition, in: dataDirectory), in: [profile]) != nil
        else { return nil }
        return edition
    }

    /// The bundled build script of an edition.
    static func script(_ edition: Edition = .store) throws -> String {
        let names = edition == .store ? [scriptName] : [scriptName, laterScriptName]
        return try names.map { name in
            guard let url = berryModuleBundle.url(forResource: name, withExtension: "sql") else {
                throw BuildError(message: L("The sample database script is missing from the app."))
            }
            return try String(contentsOf: url, encoding: .utf8)
        }.joined(separator: "\n")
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
        if FileManager.default.fileExists(atPath: url.path) { return }
        try install(at: url, script: script, replacing: false)
    }

    /// Builds the sample file at `url` again from `script`, in place of the
    /// one that is there, which goes with every change made in it. The new
    /// file is complete before it takes the name, as in `ensureFile`. The
    /// caller closes its connections to the file first.
    static func rebuildFile(at url: URL, script: String) throws {
        try install(at: url, script: script, replacing: true)
    }

    private static func install(at url: URL, script: String, replacing: Bool) throws {
        let fileManager = FileManager.default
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
        if replacing {
            // A journal or write-ahead log left beside the old file belongs
            // to the old file. SQLite would apply it to the new one
            // (https://www.sqlite.org/howtocorrupt.html, "Mispairing
            // database files and hot journals").
            for suffix in ["-journal", "-wal", "-shm"] { try? fileManager.removeItem(atPath: url.path + suffix) }
            guard rename(temporary.path, url.path) == 0 else { throw BuildError(message: String(cString: strerror(errno))) }
        } else if renamex_np(temporary.path, url.path, UInt32(RENAME_EXCL)) != 0 {
            let code = errno
            if code == EEXIST { return }
            throw BuildError(message: String(cString: strerror(code)))
        }
    }

    /// Runs `script` into the database at `url`, which is created when it is
    /// not there, in one transaction, with foreign keys enforced unless told
    /// otherwise. The file stays in SQLite's default rollback journal mode: a
    /// write-ahead log would leave `-wal` and `-shm` files beside the
    /// temporary name that the rename does not carry along.
    static func build(at url: URL, script: String, enforcingForeignKeys: Bool = true) throws {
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
        try run("PRAGMA foreign_keys = \(enforcingForeignKeys ? "ON" : "OFF")")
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
        profiles.first { profile in
            guard profile.driver == .sqlite, let path = profile.filePath else { return false }
            return isFile(at: url, named: path)
        }
    }

    /// Whether `path` names the file at `url`, with the links of both
    /// resolved: the data folder is reached through a link in a sandboxed
    /// build.
    static func isFile(at url: URL, named path: String) -> Bool {
        URL(fileURLWithPath: path).standardizedFileURL.resolvingSymlinksInPath().path
            == url.standardizedFileURL.resolvingSymlinksInPath().path
    }
}
