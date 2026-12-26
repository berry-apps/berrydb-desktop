import BerryDriverKit
import BerryDriverPostgres
import BerryDriverTestKit
import Foundation
import Testing
@testable import BerryCore

/// Restores archives written by `pg_dump -Fc -Z lz4` and `-Fc -Z zstd` with
/// the pg_restore the app ships, given the arguments the restore sheet
/// builds.
///
/// pg_restore reads the data of such an archive only when it was built with
/// lz4 and zstd. pg_restore 19.0 from Homebrew's libpq formula, which links
/// neither, listed an lz4 archive's contents and exited 0, then refused the
/// restore itself: "cannot restore from compressed archive (this build does
/// not support compression with lz4)". So the archive is restored, not only
/// listed, and the rows are compared afterwards.
///
/// The archive is written at test time by the test server's own pg_dump, so
/// it matches what that server release writes and no binary fixture is
/// committed. `COPY ... TO PROGRAM` runs the command on the server host as
/// the server's operating system user, which a superuser may do
/// (https://www.postgresql.org/docs/current/sql-copy.html), and
/// `pg_read_binary_file` returns the file
/// (https://www.postgresql.org/docs/current/functions-admin.html#FUNCTIONS-ADMIN-GENFILE).
/// The servers of Tests/docker/compose.yml make their user a superuser and
/// accept socket connections inside the container without a password, as
/// the image's documentation describes (https://hub.docker.com/_/postgres);
/// verified with postgres:16-alpine and postgres:19.0-alpine.
@Suite("pg_restore of lz4 and zstd archives", .enabled(if: !TestServer.postgresFamily.isEmpty))
struct PGRestoreCompressedArchiveTests {
    /// The pg_restore make_app.sh copies into Contents/Helpers: the build of
    /// scripts/build-pg-tools.sh for the release deploy/postgresql-version.txt
    /// pins, below BERRYDB_PG_TOOLS_DIR as for that script. Under `swift
    /// test` the main bundle is not the app, so `SQLCLIImporter.findExecutable`
    /// would find whatever pg_restore the machine has instead.
    /// BERRYDB_TEST_PG_RESTORE names another copy of the shipped binary, such
    /// as one taken out of a built app.
    static func shippedPGRestore(environment: [String: String] = ProcessInfo.processInfo.environment) throws -> URL {
        if let path = environment["BERRYDB_TEST_PG_RESTORE"], !path.isEmpty {
            return URL(fileURLWithPath: path)
        }
        let root = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent()
        let pin = try String(contentsOf: root.appendingPathComponent("deploy/postgresql-version.txt"), encoding: .utf8)
        let version = try #require(
            pin.split(whereSeparator: \.isNewline)
                .first { !$0.hasPrefix("#") && !$0.allSatisfy(\.isWhitespace) }?
                .split(separator: " ").first.map(String.init)
        )
        let base = environment["BERRYDB_PG_TOOLS_DIR"].map { URL(fileURLWithPath: $0) }
            ?? root.appendingPathComponent(".build-pg-tools")
        return base.appendingPathComponent("\(version)/bin/pg_restore")
    }

    @Test(arguments: TestServer.postgresFamily, ["lz4", "zstd"])
    func restoresCompressedArchive(server: TestServer, compression: String) async throws {
        let pgRestore = try Self.shippedPGRestore()
        try #require(
            FileManager.default.isExecutableFile(atPath: pgRestore.path),
            "no pg_restore at \(pgRestore.path): run scripts/build-pg-tools.sh, or set BERRYDB_TEST_PG_RESTORE"
        )
        DriverRegistry.register(PostgresDriver.self)
        let schema = "berrydb_restore_\(compression)_\(UUID().uuidString.prefix(8).lowercased())"
        let serverFile = "/tmp/\(schema).dump"
        let manager = ConnectionManager()
        let session = try await manager.open(ConnectionConfig(
            driver: .postgres, name: "restore", host: server.host, port: server.port,
            username: server.username, password: server.password, database: server.database
        ))
        // Cleaned up before returning: a deferred Task would not run before
        // the test process exits.
        var failure: (any Error)?
        do {
            try await Self.dumpAndRestore(
                schema: schema, compression: compression, serverFile: serverFile,
                server: server, pgRestore: pgRestore, session: session
            )
        } catch {
            failure = error
        }
        _ = try? await Self.rows("DROP SCHEMA IF EXISTS \(schema) CASCADE", on: session)
        _ = try? await Self.rows("COPY (SELECT 1 WHERE false) TO PROGRAM 'rm -f \(serverFile)'", on: session)
        await manager.close(session.id)
        if let failure { throw failure }
    }

    private static func dumpAndRestore(
        schema: String, compression: String, serverFile: String,
        server: TestServer, pgRestore: URL, session: Session
    ) async throws {
        // Repetitive text, so each compressor has something to shrink.
        _ = try await rows("CREATE SCHEMA \(schema)", on: session)
        _ = try await rows("""
            CREATE TABLE \(schema).t AS
            SELECT g AS id, repeat(md5(g::text), 8) AS v FROM generate_series(1, 2000) AS g
            """, on: session)
        let fingerprint = "SELECT count(*), sum(id), md5(string_agg(v, ',' ORDER BY id)) FROM \(schema).t"
        let before = try await rows(fingerprint, on: session)

        let database = try #require(server.database)
        _ = try await rows("""
            COPY (SELECT 1 WHERE false) TO PROGRAM
            'pg_dump -w -Fc -Z \(compression) -U \(server.username) -d \(database) -n \(schema) -f \(serverFile)'
            """, on: session)
        guard case .bytes(let archive) = try await rows("SELECT pg_read_binary_file('\(serverFile)')", on: session).first?.first else {
            Issue.record("pg_read_binary_file returned no bytes for \(serverFile)")
            return
        }
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("\(schema).dump")
        try archive.write(to: file)
        defer { try? FileManager.default.removeItem(at: file) }

        // The archive header names the method, so a pg_dump that fell back
        // to another one cannot pass as this case.
        let listing = try run(pgRestore, ["-l", file.path], environment: [:])
        #expect(listing.output.contains("Compression: \(compression)"), "\(listing.output)")

        // The count the restore's confirmation shows, read by the same run
        // of `--list` the app makes: the schema holds one table with rows
        // and no index.
        let contents = await PGRestoreListing.estimate(
            of: file, executableURL: pgRestore, dropsObjectsFirst: false,
            inheritedEnvironment: ProcessInfo.processInfo.environment, launcher: ProcessToolLauncher()
        )
        #expect(contents == ArchiveEstimate(tables: 1, tablesWithData: 1, indexes: 0), "\(listing.output)")

        _ = try await rows("DROP SCHEMA \(schema) CASCADE", on: session)
        let invocation = try session.cliInvocation(
            for: .pg_restore, fileURL: file, mysqlClient: nil,
            inheritedEnvironment: ProcessInfo.processInfo.environment,
            systemTrustRoots: { throw UnexpectedTrustRootExport() }
        )
        defer { invocation.removeTemporaryFiles() }
        let restore = try run(pgRestore, invocation.arguments, environment: invocation.environment)
        let outcome = PGRestoreOutcome(exitStatus: restore.status, stderr: restore.output)
        // pg_restore 17 and later start every restore with
        // `SET transaction_timeout = 0`, a setting servers before 17 lack, so
        // on those that one statement fails and is counted as ignored
        // (https://www.postgresql.org/message-id/f05029addfa34fab9c06140779f38fc9@combit.net).
        // Seen with pg_restore 19.0 against PostgreSQL 16.16; any other
        // failed statement still fails the case.
        guard case .int(let serverVersion) = try await rows("SELECT current_setting('server_version_num')::int", on: session).first?.first else {
            Issue.record("server_version_num is not an integer")
            return
        }
        if serverVersion < 170_000 {
            #expect(outcome == .completedWithIgnoredErrors(count: 1), "pg_restore exited \(restore.status): \(restore.output)")
            #expect(restore.output.contains(#"unrecognized configuration parameter "transaction_timeout""#), "\(restore.output)")
        } else {
            #expect(outcome == .succeeded, "pg_restore exited \(restore.status): \(restore.output)")
        }
        #expect(try await rows(fingerprint, on: session) == before)
    }

    /// The compose servers take connections without TLS, so the invocation
    /// never needs the keychain's roots; exporting them would be a bug.
    private struct UnexpectedTrustRootExport: Error {}

    /// Runs `executable` and returns its exit status with its standard output
    /// and standard error together.
    private static func run(_ executable: URL, _ arguments: [String], environment: [String: String]) throws -> (status: Int32, output: String) {
        let process = Process()
        process.executableURL = executable
        process.arguments = arguments
        process.environment = environment
        process.standardInput = FileHandle.nullDevice
        let output = Pipe()
        process.standardOutput = output
        process.standardError = output
        try process.run()
        let data = output.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        return (process.terminationStatus, String(decoding: data, as: UTF8.self))
    }

    private static func rows(_ sql: String, on session: Session) async throws -> [[BerryValue]] {
        var rows: [[BerryValue]] = []
        for try await event in QueryService.execute(sql, on: session, autoLimit: nil, recordHistory: false) {
            if case .rows(let batch) = event { rows += batch }
        }
        return rows
    }
}
