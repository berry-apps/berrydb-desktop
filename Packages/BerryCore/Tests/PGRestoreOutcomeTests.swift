import Foundation
import Testing
@testable import BerryCore

/// The stderr fixtures are taken from pg_restore 19.0 run with LC_ALL=C
/// against a PostgreSQL 16.16 server; the ignored-errors fixture keeps three
/// of its six errors and the unchanged summary line.
@Suite("pg_restore outcome and log handling")
struct PGRestoreOutcomeTests {
    static let cleanWithoutIfExists = """
        pg_restore: error: could not execute query: ERROR:  unrecognized configuration parameter "transaction_timeout"
        Command was: SET transaction_timeout = 0;
        pg_restore: error: could not execute query: ERROR:  relation "public.workspaces" does not exist
        Command was: ALTER TABLE ONLY public.workspaces DROP CONSTRAINT "workspaces_ownerId_fkey";
        pg_restore: error: could not execute query: ERROR:  table "workspaces" does not exist
        Command was: DROP TABLE public.workspaces;
        pg_restore: warning: errors ignored on restore: 6
        """

    static let connectionRefused = """
        pg_restore: error: connection to server at "127.0.0.1", port 1 failed: Connection refused
        \tIs the server running on that host and accepting TCP/IP connections?
        """

    @Test("Exit status 0 is a success")
    func testSuccess() {
        #expect(PGRestoreOutcome(exitStatus: 0, stderr: "") == .succeeded)
    }

    @Test("Errors pg_restore skipped past are reported with their count, not as a failure")
    func testIgnoredErrors() {
        let outcome = PGRestoreOutcome(exitStatus: 1, stderr: Self.cleanWithoutIfExists)
        #expect(outcome == .completedWithIgnoredErrors(count: 6))
    }

    @Test("A connection failure has no ignored-errors summary and is a failure")
    func testConnectionFailure() {
        #expect(PGRestoreOutcome(exitStatus: 1, stderr: Self.connectionRefused) == .failed)
    }

    @Test("A non-zero exit without a parseable count is a failure")
    func testUnparseableSummary() {
        let stderr = "pg_restore: warning: errors ignored on restore: many"
        #expect(PGRestoreOutcome(exitStatus: 1, stderr: stderr) == .failed)
    }

    @Test("Clean adds --if-exists so objects missing from the target are not errors")
    func testCleanAddsIfExists() {
        let args = SQLCLIImporter.buildArguments(
            for: .pg_restore,
            fileURL: URL(fileURLWithPath: "/tmp/dump.pgdump"),
            host: "localhost",
            port: 5432,
            database: "testdb",
            user: "pguser",
            clean: true
        )
        let clean = args.firstIndex(of: "--clean")
        let ifExists = args.firstIndex(of: "--if-exists")
        #expect(clean != nil && ifExists != nil)
        #expect(args.last == "/tmp/dump.pgdump")
    }

    @Test("Without clean neither flag is passed")
    func testNoCleanFlagsByDefault() {
        let args = SQLCLIImporter.buildArguments(
            for: .pg_restore,
            fileURL: URL(fileURLWithPath: "/tmp/dump.pgdump"),
            host: nil,
            port: nil,
            database: "testdb",
            user: nil
        )
        #expect(!args.contains("--clean"))
        #expect(!args.contains("--if-exists"))
        #expect(!args.contains("--no-owner"))
        #expect(!args.contains("--no-privileges"))
    }

    @Test("Skipping ownership and privileges passes --no-owner and --no-privileges before the archive")
    func testSkipOwnershipAndPrivileges() {
        let args = SQLCLIImporter.buildArguments(
            for: .pg_restore,
            fileURL: URL(fileURLWithPath: "/tmp/dump.pgdump"),
            host: "localhost",
            port: 5432,
            database: "testdb",
            user: "pguser",
            clean: true,
            skipOwnershipAndPrivileges: true
        )
        #expect(args.contains("--no-owner"))
        #expect(args.contains("--no-privileges"))
        #expect(args.contains("--clean"))
        #expect(args.last == "/tmp/dump.pgdump")
    }

    @Test("Other clients never get the pg_restore ownership flags")
    func testSkipOwnershipIgnoredOutsidePGRestore() {
        let args = SQLCLIImporter.buildArguments(
            for: .psql,
            fileURL: URL(fileURLWithPath: "/tmp/dump.sql"),
            host: nil,
            port: nil,
            database: "testdb",
            user: nil,
            skipOwnershipAndPrivileges: true
        )
        #expect(!args.contains("--no-owner"))
        #expect(!args.contains("--no-privileges"))
    }

    @Test("A short log is kept whole")
    func testShortLogUnchanged() {
        #expect(RestoreLog.truncated(Self.cleanWithoutIfExists, maxLines: 50) == Self.cleanWithoutIfExists)
    }

    @Test("A long log keeps its head and the summary line, and says how much was cut")
    func testLongLogTruncated() {
        let body = (1...1000).map { "pg_restore: error: line \($0)" }
        let log = (body + ["pg_restore: warning: errors ignored on restore: 1000"]).joined(separator: "\n")
        let truncated = RestoreLog.truncated(log, maxLines: 10)
        let lines = truncated.components(separatedBy: "\n")
        #expect(lines.count == 11)
        #expect(lines.first == "pg_restore: error: line 1")
        #expect(lines[9].contains("991"))
        #expect(lines.last == "pg_restore: warning: errors ignored on restore: 1000")
    }
}
