import BerryDriverKit
import BerryDriverMySQL
import BerryDriverTestKit
import Foundation
import Testing

@testable import BerryCore

/// The query whose plan is shown for a write on a read-only connection to
/// MySQL or MariaDB.
@Suite("Query in place of a write")
struct ReadOfWriteTests {
    private static let reads: [(write: String, read: String)] = [
        ("UPDATE t SET a = 1 WHERE id = 2;", "SELECT * FROM t WHERE id = 2"),
        ("update low_priority ignore t set a = 1 order by id limit 5", "SELECT * FROM t order by id limit 5"),
        ("UPDATE t SET a = 1", "SELECT * FROM t"),
        ("UPDATE t JOIN u USING (id) SET t.a = u.a, t.b = 2 WHERE u.c > 3", "SELECT * FROM t JOIN u USING (id) WHERE u.c > 3"),
        ("UPDATE t SET a = 1, b = (SELECT MAX(c) FROM u) + 1 WHERE id = 2", "SELECT * , (SELECT MAX(c) FROM u) + 1 FROM t WHERE id = 2"),
        ("UPDATE t SET `where` = 1, t.limit = 2 WHERE id = 2", "SELECT * FROM t WHERE id = 2"),
        ("UPDATE t USE INDEX FOR ORDER BY (i) SET a = 1", "SELECT * FROM t USE INDEX FOR ORDER BY (i)"),
        ("UPDATE /*+ NO_MERGE(d) */ t SET a = 1", "SELECT  /*+ NO_MERGE(d) */  * FROM t"),
        ("UPDATE -- all of it\nt SET a = 1", "SELECT  -- all of it\n * FROM t"),
        ("WITH c AS (SELECT id FROM u) UPDATE t SET a = 1 WHERE id IN (SELECT id FROM c)",
         "WITH c AS (SELECT id FROM u) SELECT * FROM t WHERE id IN (SELECT id FROM c)"),
        ("DELETE FROM t WHERE id = 2", "SELECT * FROM t WHERE id = 2"),
        ("DELETE QUICK IGNORE FROM t AS a PARTITION (p0) LIMIT 3", "SELECT * FROM t PARTITION (p0) AS a LIMIT 3"),
        ("DELETE FROM db.t a PARTITION (p0, p1) WHERE a.id = 2", "SELECT * FROM db.t PARTITION (p0, p1) a WHERE a.id = 2"),
        ("DELETE FROM t PARTITION (p0) WHERE id = 2", "SELECT * FROM t PARTITION (p0) WHERE id = 2"),
        ("UPDATE cake SET portion = 2", "SELECT * FROM cake"),
        // Backslashes that end no string anywhere.
        (#"UPDATE t SET path = 'C:\\dir\n' WHERE name = 'a\\'"#, #"SELECT * FROM t WHERE name = 'a\\'"#),
        ("DELETE t, db.u.* FROM t JOIN db.u USING (id) WHERE t.a = 1", "SELECT t.*, db.u.* FROM t JOIN db.u USING (id) WHERE t.a = 1"),
        ("DELETE FROM t USING t JOIN u ON t.id = u.id", "SELECT t.* FROM t JOIN u ON t.id = u.id"),
        ("DELETE history FROM history JOIN u USING (id)", "SELECT history.* FROM history JOIN u USING (id)"),
        ("INSERT INTO t (a, b) SELECT a, b FROM u WHERE c = 1", "SELECT a, b FROM u WHERE c = 1"),
        ("INSERT IGNORE INTO t SELECT * FROM u ON DUPLICATE KEY UPDATE a = 1", "SELECT * FROM u"),
        ("INSERT INTO t (a) (SELECT a FROM u)", "(SELECT a FROM u)"),
        ("REPLACE INTO t WITH c AS (SELECT 1) SELECT * FROM c", "WITH c AS (SELECT 1) SELECT * FROM c"),
        ("INSERT INTO t SELECT * FROM u FOR UPDATE", "SELECT * FROM u"),
        ("SELECT * FROM t WHERE id = 2 FOR UPDATE SKIP LOCKED", "SELECT * FROM t WHERE id = 2"),
        ("SELECT * FROM (SELECT * FROM t FOR UPDATE) d WHERE a = 1", "SELECT * FROM (SELECT * FROM t ) d WHERE a = 1"),
        ("EXPLAIN FORMAT=JSON DELETE FROM t WHERE id = 2", "SELECT * FROM t WHERE id = 2"),
        ("DESC UPDATE t SET a = 1", "SELECT * FROM t"),
    ]

    @Test(arguments: reads)
    func theQueryFindsTheRows(write: String, read: String) {
        #expect(ReadOfWrite(write)?.sql == read)
    }

    /// Whatever is sent in place of a write is a read to every check there is.
    @Test(arguments: reads)
    func theQueryIsARead(write: String, read: String) throws {
        let sql = try #require(ReadOfWrite(write)).sql
        #expect(DangerGuard.classify(sql, driver: .mysql).map(\.effect) == [.read])
        for prefix in ["EXPLAIN", "EXPLAIN FORMAT=JSON"] {
            #expect(ReadOnlyMode.refusal(of: "\(prefix) \(sql)", driver: .mysql) == nil)
            #expect(!PlanRouter.plansWrite("\(prefix) \(sql)"))
        }
        #expect(ReadOfWrite(sql) == nil)
    }

    @Test(arguments: [
        // Nothing to find.
        "INSERT INTO t VALUES (1)", "INSERT INTO t VALUES ((SELECT 1))", "INSERT INTO t SET a = (SELECT 1)", "REPLACE INTO t (a) VALUE (1)",
        // Nothing written or locked.
        "SELECT * FROM t", "SELECT t.update FROM t", "WITH c AS (SELECT 1) SELECT * FROM c", "EXPLAIN SELECT 1", "DESC t", "",
        // Something MariaDB adds, and what one server reads and another skips.
        "DELETE FROM t WHERE id = 1 RETURNING id", "DELETE HISTORY FROM t", "UPDATE t FOR PORTION OF p FROM 1 TO 2 SET a = 1",
        "UPDATE t SET a = 1 /*!80000 WHERE id = 1 */",
        // Where a string ends, or a name in double quotes, depends on the
        // `sql_mode`. Read with escapes, the last three are whole and have no
        // WHERE.
        #"UPDATE t SET path = 'C:\' WHERE id = 1"#, #"DELETE FROM t WHERE path = 'C:\' AND id = 1"#,
        #"UPDATE t SET path = 'C:\' WHERE id = 1 -- it's"#, #"UPDATE t SET path = "C:\" WHERE id = 1 -- 5""#,
        #"UPDATE t SET "a\" = 1 WHERE id = 1 -- 5""#,
        // More than one statement, or more than a plan.
        "DELETE FROM t; DELETE FROM u", "EXPLAIN ANALYZE DELETE FROM t", "EXPLAIN FOR SCHEMA s DELETE FROM t",
        "EXPLAIN INTO @plan DELETE FROM t", "SELECT * FROM t FOR UPDATE INTO OUTFILE '/tmp/t'",
        // Not whole.
        "UPDATE", "UPDATE t", "UPDATE t SET", "UPDATE t SET WHERE id = 1", "DELETE", "DELETE FROM", "UPDATE SET a = 1", "TRUNCATE t", "CALL f()",
    ])
    func anythingElseHasNone(statement: String) {
        #expect(ReadOfWrite(statement) == nil)
    }

    /// The query goes through the same check as one that was typed.
    @Test func aQueryThatMayNotRunIsStillRefused() throws {
        let sql = try #require(ReadOfWrite("DELETE FROM t WHERE a = GET_LOCK('a', 1)")).sql
        #expect(ReadOnlyMode.refusal(of: "EXPLAIN \(sql)", driver: .mysql) == .change)
    }

    /// A bare `?` is counted by its place, which is another one in the query.
    @Test func theValuesFollowTheirParameters() throws {
        func value(_ name: String, _ number: Int64) -> TypedParameter { TypedParameter(name: name, type: .integer, value: .int(number)) }
        let bare = try #require(ReadOfWrite("UPDATE t SET a = ?, b = ? WHERE id = ? AND c > ?"))
        #expect(bare.sql == "SELECT * FROM t WHERE id = ? AND c > ?")
        let given = (1...4).map { value("?\($0)", Int64($0)) }
        #expect(bare.binding(from: given) == [value("?1", 3), value("?2", 4)])

        let named = try #require(ReadOfWrite("UPDATE t SET a = :a, b = :id WHERE id = :id"))
        #expect(named.binding(from: [value(":a", 1), value(":id", 2)]) == [value(":id", 2)])
        #expect(named.binding(from: []).isEmpty)
    }

    // MARK: On a session

    private func session(_ driver: DriverID, isReadOnly: Bool) -> Session {
        Session(
            id: UUID(), profileID: nil, protection: ConnectionProtection(isReadOnly: isReadOnly),
            config: ConnectionConfig(driver: driver, name: "shop"), connection: RecordedConnection(matching: .contains),
            capabilities: Capabilities(explain: true), dialect: MySQLDialect(), driverDisplayName: "Recorded", tunnel: nil,
            recordHistory: false
        )
    }

    /// PostgreSQL and SQLite plan a write in read-only mode, and so does
    /// every server outside of it.
    @Test func onlyAReadOnlyConnectionToMySQLNeedsTheQuery() throws {
        let write = "DELETE FROM t WHERE id = 1"
        #expect(try QueryService.readToPlan(insteadOf: write, on: session(.mysql, isReadOnly: true))?.sql == "SELECT * FROM t WHERE id = 1")
        #expect(try QueryService.readToPlan(insteadOf: "SELECT 1", on: session(.mysql, isReadOnly: true)) == nil)
        #expect(try QueryService.readToPlan(insteadOf: write, on: session(.mysql, isReadOnly: false)) == nil)
        for driver in [DriverID.postgres, .sqlite, .sqlserver] {
            #expect(try QueryService.readToPlan(insteadOf: write, on: session(driver, isReadOnly: true)) == nil)
        }
        for write in ["INSERT INTO t VALUES (1)", #"UPDATE t SET path = 'C:\' WHERE id = 1 -- it's"#] {
            #expect(throws: PlanRequestRefused.onlyWrites) {
                _ = try QueryService.readToPlan(insteadOf: write, on: session(.mysql, isReadOnly: true))
            }
        }
    }
}
