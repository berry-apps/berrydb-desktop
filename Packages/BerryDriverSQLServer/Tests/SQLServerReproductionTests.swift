import BerryDriverKit
import BerryDriverTestKit
import Foundation
import Testing

@testable import BerryDriverSQLServer

/// How a real SQL Server from `BERRYDB_TEST_SQLSERVER` answers statements the
/// app sends or has sent. The SQL is fixed text sent straight to the driver,
/// so the tests keep recording the server's behaviour after the app stops
/// sending it. Each test asserts the outcome Microsoft's T-SQL reference leads
/// to expect, cited at the test; a failure means the server answers
/// otherwise, and the log lines it prints say how.
///
/// The EXPLAIN prefix is why the driver reports no EXPLAIN capability, so the
/// app no longer sends it. A plain `BEGIN` is why `SQLServerDialect` opens a
/// transaction with `BEGIN TRANSACTION`, which grid edits, table
/// alterations, table and login creation, CSV import and the editor's
/// transaction toolbar now send; `SQLServerAppTransactionTests` runs those
/// paths on a real server.
///
/// `.serialized`: FreeTDS DB-Library's error and message handlers are
/// process-global C function pointers, the reason `SQLServerConformanceTests`
/// runs its tests one at a time.
@Suite("SQL Server statement reproduction", .serialized, .enabled(if: TestServer.sqlServer != nil))
struct SQLServerReproductionTests {
    /// The text `SQLServerDialect.explainPrefix(analyze:)` returns, copied
    /// verbatim so these tests send the same bytes after that method changes
    /// or is removed.
    static let showplanPrefix = "SET SHOWPLAN_XML ON;\n-- BerryDB: SQL Server's plan output needs a multi-statement SET/run/SET sequence, not a text prefix — see SQLServerDialect.explainPrefix's doc comment. This EXPLAIN is a known v1 gap."

    // MARK: - SHOWPLAN

    /// The prefix ends in a `--` comment line, so a statement appended on the
    /// same line is commented out and the batch holds only
    /// `SET SHOWPLAN_XML ON`. With that option on, the server returns the
    /// plan of each later statement as XML and does not run it
    /// (https://learn.microsoft.com/en-us/sql/t-sql/statements/set-showplan-xml-transact-sql).
    /// Expected: the next statement on the connection comes back as one XML
    /// column, not as the column `answer`.
    @Test func showplanPrefixOnOneLineStatementLeavesSessionInShowplanMode() async throws {
        let connection = try await SQLServerRepro.connect()
        var failure: (any Error)?
        do {
            let probe = try await SQLServerRepro.run(connection, Self.showplanPrefix + " SELECT 1 AS probe")
            print("SQLServerReproductionTests one-line prefix: columns \(probe.columns), rows \(probe.rows.count)")
            let next = try await SQLServerRepro.run(connection, "SELECT 42 AS answer")
            let text = next.rows.first?.first.map(SQLServerRepro.text(of:)) ?? ""
            print("SQLServerReproductionTests one-line prefix, next statement: columns \(next.columns), value \(text.prefix(160))")
            #expect(next.columns != ["answer"])
            #expect(text.contains("ShowPlanXML"))
        } catch {
            failure = error
        }
        _ = try? await SQLServerRepro.run(connection, "SET SHOWPLAN_XML OFF")
        await connection.close()
        if let failure { throw failure }
    }

    /// When the statement continues on a second line, the batch is
    /// `SET SHOWPLAN_XML ON` followed by `AS probe`. A `SET SHOWPLAN_XML`
    /// statement must be the only statement in its batch (same page as
    /// above), and `AS probe` alone does not parse, so the whole batch is
    /// rejected before it runs. Expected: an error, and the next statement
    /// runs normally.
    @Test func showplanPrefixOnMultiLineStatementFailsWithoutSwitchingMode() async throws {
        let connection = try await SQLServerRepro.connect()
        var failure: (any Error)?
        do {
            var prefixError: (any Error)?
            do {
                _ = try await SQLServerRepro.run(connection, Self.showplanPrefix + " SELECT 1\nAS probe")
            } catch {
                prefixError = error
            }
            print("SQLServerReproductionTests multi-line prefix: error \(prefixError.map { "\($0)" } ?? "none")")
            #expect(prefixError != nil)
            let next = try await SQLServerRepro.run(connection, "SELECT 42 AS answer")
            print("SQLServerReproductionTests multi-line prefix, next statement: columns \(next.columns), rows \(next.rows)")
            #expect(next.columns == ["answer"])
            #expect(next.rows == [[.int(42)]])
        } catch {
            failure = error
        }
        _ = try? await SQLServerRepro.run(connection, "SET SHOWPLAN_XML OFF")
        await connection.close()
        if let failure { throw failure }
    }

    // MARK: - BEGIN without TRANSACTION

    /// T-SQL opens a transaction with `BEGIN { TRAN | TRANSACTION }`
    /// (https://learn.microsoft.com/en-us/sql/t-sql/language-elements/begin-transaction-transact-sql).
    /// A plain `BEGIN` starts a `BEGIN…END` block
    /// (https://learn.microsoft.com/en-us/sql/t-sql/language-elements/begin-end-transact-sql),
    /// which needs a statement and an `END`. Expected: a syntax error and no
    /// open transaction.
    @Test func bareBeginIsRejected() async throws {
        let connection = try await SQLServerRepro.connect()
        var failure: (any Error)?
        do {
            var beginError: (any Error)?
            do {
                _ = try await SQLServerRepro.run(connection, "BEGIN")
            } catch {
                beginError = error
            }
            let count = try await SQLServerRepro.tranCount(connection)
            print("SQLServerReproductionTests bare BEGIN: error \(beginError.map { "\($0)" } ?? "none"), @@TRANCOUNT \(count)")
            #expect(beginError != nil)
            #expect(count == 0)
        } catch {
            failure = error
        }
        _ = try? await SQLServerRepro.run(connection, "IF @@TRANCOUNT > 0 ROLLBACK TRANSACTION")
        await connection.close()
        if let failure { throw failure }
    }

    /// The control case for the test above: the documented spelling opens a
    /// transaction, and `@@TRANCOUNT` counts it
    /// (https://learn.microsoft.com/en-us/sql/t-sql/functions/trancount-transact-sql).
    @Test func beginTransactionOpensATransaction() async throws {
        let connection = try await SQLServerRepro.connect()
        var failure: (any Error)?
        do {
            _ = try await SQLServerRepro.run(connection, "BEGIN TRANSACTION")
            let count = try await SQLServerRepro.tranCount(connection)
            print("SQLServerReproductionTests BEGIN TRANSACTION: @@TRANCOUNT \(count)")
            #expect(count == 1)
            _ = try await SQLServerRepro.run(connection, "ROLLBACK TRANSACTION")
        } catch {
            failure = error
        }
        _ = try? await SQLServerRepro.run(connection, "IF @@TRANCOUNT > 0 ROLLBACK TRANSACTION")
        await connection.close()
        if let failure { throw failure }
    }

    /// How the server answers the fixed sequence `BEGIN`, `INSERT`, `COMMIT`,
    /// which grid edits sent before `SQLServerDialect` had transaction
    /// statements of its own. Each statement runs whatever the one before
    /// it returned, so the log tells "fails at the start" apart from "the
    /// write committed on its own and then COMMIT failed".
    /// Expected, from the two tests above: `BEGIN` fails, the `INSERT` runs
    /// in autocommit mode and stays, and `COMMIT` fails because no
    /// transaction is open
    /// (https://learn.microsoft.com/en-us/sql/t-sql/language-elements/commit-transaction-transact-sql).
    @Test func bareBeginInsertCommitSequence() async throws {
        let connection = try await SQLServerRepro.connect()
        var failure: (any Error)?
        do {
            _ = try await SQLServerRepro.run(connection, "CREATE TABLE #berry_repro (id INT)")
            var failed: [String: Bool] = [:]
            var counts: [String: Int] = [:]
            for (step, sql) in [("BEGIN", "BEGIN"), ("INSERT", "INSERT INTO #berry_repro (id) VALUES (1)"), ("COMMIT", "COMMIT")] {
                var stepError: (any Error)?
                do {
                    _ = try await SQLServerRepro.run(connection, sql)
                } catch {
                    stepError = error
                }
                failed[step] = stepError != nil
                counts[step] = try await SQLServerRepro.tranCount(connection)
                print("SQLServerReproductionTests BEGIN/INSERT/COMMIT: \(step) error \(stepError.map { "\($0)" } ?? "none"), @@TRANCOUNT \(counts[step] ?? -1)")
            }
            let rows = try await SQLServerRepro.run(connection, "SELECT COUNT(*) FROM #berry_repro").rows
            print("SQLServerReproductionTests BEGIN/INSERT/COMMIT: rows in table \(rows)")
            #expect(failed == ["BEGIN": true, "INSERT": false, "COMMIT": true])
            #expect(counts == ["BEGIN": 0, "INSERT": 0, "COMMIT": 0])
            #expect(rows == [[.int(1)]])
        } catch {
            failure = error
        }
        _ = try? await SQLServerRepro.run(connection, "IF @@TRANCOUNT > 0 ROLLBACK TRANSACTION")
        await connection.close()
        if let failure { throw failure }
    }
}

/// Shared by the reproduction suites of this target.
enum SQLServerRepro {
    static func connect() async throws -> SQLServerConnection {
        let server = try #require(TestServer.sqlServer)
        return try await SQLServerConnection(config: ConnectionConfig(
            driver: .sqlserver,
            name: "repro",
            host: server.host,
            port: server.port,
            username: server.username,
            password: server.password,
            database: server.database
        ))
    }

    /// The last result set's column names and every row of the batch.
    static func run(_ connection: SQLServerConnection, _ sql: String) async throws -> (columns: [String], rows: [[BerryValue]]) {
        var columns: [String] = []
        var rows: [[BerryValue]] = []
        for try await event in connection.execute(sql) {
            switch event {
            case .columns(let metas): columns = metas.map(\.name)
            case .rows(let batch): rows.append(contentsOf: batch)
            case .complete: break
            }
        }
        return (columns, rows)
    }

    static func tranCount(_ connection: SQLServerConnection) async throws -> Int {
        let rows = try await run(connection, "SELECT @@TRANCOUNT").rows
        guard case .int(let count) = rows.first?.first else {
            throw ConformanceFailure("@@TRANCOUNT returned \(rows)")
        }
        return Int(count)
    }

    /// The driver decodes only character types as text. A column of any
    /// other type, such as the XML of a plan, arrives as raw bytes. Bytes
    /// holding a NUL are read as UTF-16LE, the others as UTF-8: UTF-16LE text
    /// of ASCII characters is also valid UTF-8, with a NUL after each
    /// character, so a UTF-8 decode alone would not find a word in it.
    static func text(of value: BerryValue) -> String {
        switch value {
        case .text(let string): return string
        case .unknown(let raw, _), .bytes(let raw):
            let encoding: String.Encoding = raw.contains(0) ? .utf16LittleEndian : .utf8
            return String(data: raw, encoding: encoding) ?? ""
        default: return value.displayString ?? ""
        }
    }
}
