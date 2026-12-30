import BerryDriverKit
import BerryDriverMySQL
import BerryDriverPostgres
import BerryDriverSQLServer
import BerryDriverTestKit
import Foundation
import Testing

@testable import BerryCore

extension AlterationFixture {
    /// Reads a plan for `edits`, expects nothing to be refused, and runs it.
    fileprivate func comment(_ edits: [CommentEdit]) async throws {
        let plan = try await CommentPlan.read(edits, on: session)
        #expect(plan.refused.isEmpty, "\(plan.refused)")
        #expect(try await plan.run(on: session) == plan.statements.count)
        let after = try await CommentPlan.read(edits, on: session)
        #expect(after.statements.isEmpty && after.refused.isEmpty, "what was saved is read as it was wanted: \(after)")
    }

    /// Reads a plan, runs `meanwhile`, and expects the run to change nothing.
    fileprivate func expectStop(_ edits: [CommentEdit], meanwhile: String, at table: TableRef) async throws {
        let plan = try await CommentPlan.read(edits, on: session)
        #expect(plan.statements.count == edits.count)
        try await rows(meanwhile)
        let error = await #expect(throws: TableChangedError.self) { try await plan.run(on: session) }
        #expect(error?.table == table)
        #expect(plan.outcome(endedBy: error) == .init(saved: [], unknown: [], missingRight: nil))
        // The first edit was still possible, and was not made.
        let after = try await CommentPlan.read([edits[0]], on: session)
        #expect(after.edits.map(\.old) == [plan.edits[0].old])
    }

    /// Runs `holding` in another session, whose transaction keeps the lock.
    /// The run gives up, leaves the limit of the session as it was, and can be
    /// tried again when that transaction is over.
    fileprivate func expectLock(
        _ edit: CommentEdit, on server: TestServer, begin: String, holding: String, limit: String
    ) async throws {
        let driver = session.config.driver, before = try await rows(limit)
        let plan = try await CommentPlan.read([edit], on: session)
        try await AlterationFixture.run(AlterationFixture.config(driver, server), setup: [], cleanup: []) { other in
            for sql in [begin, holding] { try await other.rows(sql) }
            let error = await #expect(throws: UndoneApplyError.self) { try await plan.run(on: session) }
            #expect(plan.outcome(endedBy: error) == .init(saved: [], unknown: [], missingRight: nil, isLocked: true), "\(String(describing: error))")
            #expect(try await rows(limit) == before)
            try await other.rows("ROLLBACK")
        }
        #expect(try await plan.run(on: session) == 1)
        #expect(try await rows(limit) == before)
    }
}

private let awkward = "It's \\ a \"comment\"\nof two lines, é"

@Suite("Comment plan on Postgres", .serialized, .enabled(if: !TestServer.postgresFamily.isEmpty))
struct PostgresCommentPlanTests {
    private func withSchema(_ server: TestServer, _ body: (AlterationFixture, _ schema: String) async throws -> Void) async throws {
        DriverRegistry.register(PostgresDriver.self)
        let schema = AlterationFixture.uniqueName("berry_comments")
        try await AlterationFixture.run(AlterationFixture.config(.postgres, server), setup: [
            "CREATE SCHEMA \(schema)", "CREATE TABLE \(schema).orders (id int, note text)",
            "CREATE VIEW \(schema).open AS SELECT id FROM \(schema).orders",
            "CREATE MATERIALIZED VIEW \(schema).sums AS SELECT count(*) AS total FROM \(schema).orders",
            "COMMENT ON COLUMN \(schema).orders.note IS 'Old'",
        ], cleanup: ["RESET ROLE", "DROP SCHEMA IF EXISTS \(schema) CASCADE"]) { try await body($0, schema) }
    }

    @Test(arguments: TestServer.postgresFamily)
    func everyKindOfPlaceTakesAComment(server: TestServer) async throws {
        try await withSchema(server) { fixture, schema in
            let orders = TableRef(database: schema, name: "orders"), open = TableRef(database: schema, name: "open")
            let sums = TableRef(database: schema, name: "sums")
            try await fixture.comment([
                CommentEdit(object: orders, kind: .table, new: awkward), CommentEdit(object: orders, kind: .table, column: "id", new: "Key"),
                CommentEdit(object: orders, kind: .table, column: "note"), CommentEdit(object: open, kind: .view, new: "Open"),
                CommentEdit(object: open, kind: .view, column: "id", new: "Key"),
                // The caller cannot tell it from a view.
                CommentEdit(object: sums, kind: .view, new: "Sums"), CommentEdit(object: sums, kind: .view, column: "total", new: "Total"),
            ])
            let stored = try await fixture.rows("""
                SELECT obj_description('\(schema).orders'::regclass, 'pg_class'), col_description('\(schema).orders'::regclass, 2),
                       obj_description('\(schema).sums'::regclass, 'pg_class'), col_description('\(schema).sums'::regclass, 1)
                """)
            #expect(stored == [[.text(awkward), .null, .text("Sums"), .text("Total")]])
        }
    }

    @Test(arguments: TestServer.postgresFamily)
    func commentChangedMeanwhileStopsTheRun(server: TestServer) async throws {
        try await withSchema(server) { fixture, schema in
            let orders = TableRef(database: schema, name: "orders")
            try await fixture.expectStop([
                CommentEdit(object: orders, kind: .table, new: "Orders"), CommentEdit(object: orders, kind: .table, column: "note", new: "New"),
            ], meanwhile: "COMMENT ON COLUMN \(schema).orders.note IS 'Written by another'", at: orders)
        }
    }

    @Test(arguments: TestServer.postgresFamily)
    func aLockEndsTheRun(server: TestServer) async throws {
        try await withSchema(server) { fixture, schema in
            let edit = CommentEdit(object: TableRef(database: schema, name: "orders"), kind: .table, new: "New")
            try await fixture.expectLock(
                edit, on: server, begin: "BEGIN", holding: "COMMENT ON TABLE \(schema).orders IS 'Theirs'", limit: "SHOW lock_timeout"
            )
        }
    }

    /// Only the owner may comment, whatever else a role may do.
    @Test(arguments: TestServer.postgresFamily)
    func missingRightIsNamed(server: TestServer) async throws {
        try await withSchema(server) { fixture, schema in
            let role = AlterationFixture.uniqueName("berry_role")
            let edit = CommentEdit(object: TableRef(database: schema, name: "orders"), kind: .table, new: "Orders")
            var failure: (any Error)?
            do {
                for sql in ["CREATE ROLE \(role)", "GRANT ALL ON SCHEMA \(schema) TO \(role)", "GRANT ALL ON \(schema).orders TO \(role)"] {
                    try await fixture.rows(sql)
                }
                let owned = try await CommentPlan.read([edit], on: fixture.session)
                try await fixture.rows("SET ROLE \(role)")
                let plan = try await CommentPlan.read([edit], on: fixture.session)
                #expect(plan.refused.map(\.obstacle) == [.notOwner] && plan.statements.isEmpty)
                // What was possible when it was read is looked at again.
                await #expect(throws: TableChangedError.self) { try await owned.run(on: fixture.session) }
            } catch {
                failure = error
            }
            for sql in ["RESET ROLE", "DROP OWNED BY \(role)", "DROP ROLE \(role)"] { _ = try? await fixture.rows(sql) }
            if let failure { throw failure }
        }
    }

    /// The read must not cost the user the transaction that is open.
    @Test(arguments: TestServer.postgresFamily)
    func anOpenTransactionStays(server: TestServer) async throws {
        try await withSchema(server) { fixture, schema in
            let orders = TableRef(database: schema, name: "orders")
            try await fixture.rows("BEGIN")
            let plan = try await CommentPlan.read([
                CommentEdit(object: orders, kind: .table, new: "Orders"),
                CommentEdit(object: TableRef(database: schema, name: "gone"), kind: .table, new: "Gone"),
            ], on: fixture.session)
            #expect(plan.refused.map(\.obstacle) == [.notFound])
            #expect(try await plan.run(on: fixture.session) == 1)
            try await fixture.rows("ROLLBACK")
            #expect(try await CommentPlan.read(plan.edits, on: fixture.session).edits.map(\.old) == [nil])
        }
    }
}

@Suite("Comment plan on MySQL", .serialized, .enabled(if: !TestServer.mysqlFamily.isEmpty))
struct MySQLCommentPlanTests {
    /// A table with an attribute of each kind that a MODIFY has to repeat.
    private func withTable(
        _ server: TestServer, _ body: (AlterationFixture, TableRef) async throws -> Void
    ) async throws {
        DriverRegistry.register(MySQLDriver.self)
        let database = try #require(server.database)
        let table = TableRef(database: database, name: AlterationFixture.uniqueName("berry_comments"))
        try await AlterationFixture.run(AlterationFixture.config(.mysql, server), setup: ["""
            CREATE TABLE `\(table.name)` (
                id int unsigned NOT NULL AUTO_INCREMENT PRIMARY KEY COMMENT 'Key',
                at timestamp(3) NULL DEFAULT CURRENT_TIMESTAMP(3) ON UPDATE CURRENT_TIMESTAMP(3),
                code varchar(9) CHARACTER SET latin1 COLLATE latin1_bin NOT NULL DEFAULT 'x,)''y',
                hidden int INVISIBLE DEFAULT 1,
                doc json,
                kind enum('a','it''s') DEFAULT 'a',
                twice int GENERATED ALWAYS AS (kind = 'a') VIRTUAL,
                made varchar(20) GENERATED ALWAYS AS (concat(code, '-')) STORED,
                KEY by_made (made)
            ) ENGINE = InnoDB COMMENT = 'Old'
            """], cleanup: ["DROP TABLE IF EXISTS `\(table.name)`"]) { try await body($0, table) }
    }

    private func definition(_ table: TableRef, _ fixture: AlterationFixture) async throws -> String {
        try await fixture.session.connection.introspector.ddl(of: SchemaObject(kind: .table, name: table.name, database: table.database))
    }

    private static let columns = ["id", "at", "code", "hidden", "doc", "kind", "twice"]

    /// The first run gives every column a comment, and the second one takes
    /// them away again.
    @Test(arguments: TestServer.mysqlFamily)
    func modifyKeepsEveryAttribute(server: TestServer) async throws {
        try await withTable(server) { fixture, table in
            func edits(_ text: String?) -> [CommentEdit] {
                Self.columns.map { CommentEdit(object: table, kind: .table, column: $0, new: text) }
            }
            // `id` starts with one.
            let bare = try await definition(table, fixture).replacingOccurrences(of: " COMMENT 'Key'", with: "")

            try await fixture.comment(edits("New"))
            let commented = try await definition(table, fixture)
            #expect(commented.components(separatedBy: " COMMENT 'New'").count == Self.columns.count + 1)
            #expect(commented.replacingOccurrences(of: " COMMENT 'New'", with: "") == bare)

            try await fixture.comment(edits(nil))
            #expect(try await definition(table, fixture) == bare)
        }
    }

    /// MariaDB, and MySQL since 9.7, write no comment of such a column in place.
    @Test(arguments: TestServer.mysqlFamily, ["made", "twice"])
    func aComputedColumnIsWrittenOrNeedsACopy(server: TestServer, column: String) async throws {
        try await withTable(server) { fixture, table in
            let before = try await definition(table, fixture)
            let plan = try await CommentPlan.read([CommentEdit(object: table, kind: .table, column: column, new: "New")], on: fixture.session)
            #expect(plan.statements.count == 1)
            do {
                _ = try await plan.run(on: fixture.session)
                #expect(try await definition(table, fixture).replacingOccurrences(of: " COMMENT 'New'", with: "") == before)
            } catch {
                #expect(plan.outcome(endedBy: error) == .init(saved: [], unknown: [], missingRight: nil, needsCopy: true), "\(error)")
                #expect(try await definition(table, fixture) == before)
            }
        }
    }

    @Test(arguments: TestServer.mysqlFamily)
    func theTextIsKeptInEveryMode(server: TestServer) async throws {
        try await withTable(server) { fixture, table in
            for mode in ["STRICT_TRANS_TABLES", "NO_BACKSLASH_ESCAPES", "ANSI_QUOTES", ""] {
                try await fixture.rows("SET SESSION sql_mode = '\(mode)'")
                try await fixture.comment([
                    CommentEdit(object: table, kind: .table, new: awkward + mode),
                    CommentEdit(object: table, kind: .table, column: "kind", new: "It's of the mode '\(mode)'"),
                ])
            }
            // A column whose text cannot be repeated in that mode is refused.
            try await fixture.comment([CommentEdit(object: table, kind: .table, column: "kind", new: awkward)])
            try await fixture.rows("SET SESSION sql_mode = 'NO_BACKSLASH_ESCAPES'")
            let plan = try await CommentPlan.read([CommentEdit(object: table, kind: .table, column: "kind", new: "New")], on: fixture.session)
            #expect(plan.refused.map(\.obstacle) == [.column(.columnHas("NO_BACKSLASH_ESCAPES"))])
        }
    }

    /// MariaDB leaves AUTO_INCREMENT out of SHOW CREATE TABLE there. The mode
    /// of MySQL has no effect on it.
    @Test(arguments: TestServer.mysqlFamily)
    func theModeANSILosesNoAttribute(server: TestServer) async throws {
        try await withTable(server) { fixture, table in
            let before = try await definition(table, fixture)
            try await fixture.rows("SET SESSION sql_mode = 'ANSI'")
            let plan = try await CommentPlan.read([CommentEdit(object: table, kind: .table, column: "id", new: "New")], on: fixture.session)
            #expect(plan.refused.allSatisfy { $0.obstacle == .column(.columnHas("sql_mode = ANSI")) })
            _ = try await plan.run(on: fixture.session)
            try await fixture.rows("SET SESSION sql_mode = 'STRICT_TRANS_TABLES'")
            let after = try await definition(table, fixture).replacingOccurrences(of: "COMMENT 'New'", with: "COMMENT 'Key'")
            #expect(after == before)
        }
    }

    @Test(arguments: TestServer.mysqlFamily)
    func commentChangedMeanwhileStopsTheRun(server: TestServer) async throws {
        try await withTable(server) { fixture, table in
            let edits = [CommentEdit(object: table, kind: .table, new: "New"), CommentEdit(object: table, kind: .table, column: "kind", new: "Kind")]
            let name = "`\(table.name)`"
            try await fixture.expectStop(edits, meanwhile: "ALTER TABLE \(name) MODIFY kind enum('a','it''s') DEFAULT 'a' COMMENT 'x'", at: table)
            // Another definition under the same comment.
            try await fixture.expectStop(edits, meanwhile: "ALTER TABLE \(name) MODIFY kind enum('a','it''s','b') DEFAULT 'a' COMMENT 'x'", at: table)
        }
    }

    /// A transaction that has only read the table keeps its definition as it
    /// is (https://dev.mysql.com/doc/refman/8.4/en/metadata-locking.html).
    @Test(arguments: TestServer.mysqlFamily)
    func aLockEndsTheRun(server: TestServer) async throws {
        try await withTable(server) { fixture, table in
            try await fixture.expectLock(
                CommentEdit(object: table, kind: .table, new: "New"), on: server, begin: "START TRANSACTION",
                holding: "SELECT * FROM `\(table.name)`", limit: "SELECT @@SESSION.lock_wait_timeout"
            )
        }
    }

    /// The definition was read before the other session changed it, which is
    /// what an ALTER TABLE that is still running looks like. Taking a type or
    /// a value of an ENUM away again would need a copy of the table.
    @Test(arguments: TestServer.mysqlFamily)
    func aTypeOfAnotherSessionIsNotTakenBack(server: TestServer) async throws {
        try await withTable(server) { fixture, table in
            try await AlterationFixture.run(AlterationFixture.config(.mysql, server), setup: [], cleanup: []) { other in
                for (column, changed) in [
                    ("hidden", "`hidden` bigint INVISIBLE DEFAULT 1"), ("kind", "`kind` enum('a','it''s','b') DEFAULT 'a'"),
                ] {
                    let plan = try await CommentPlan.read([CommentEdit(object: table, kind: .table, column: column, new: "New")], on: fixture.session)
                    let error = await #expect(throws: UndoneApplyError.self, "\(column)") {
                        try await plan.run(on: fixture.session) { _ in
                            do { try await other.rows("ALTER TABLE `\(table.name)` MODIFY \(changed)") } catch { Issue.record(error) }
                        }
                    }
                    // Not supported, without and with the reason
                    // (https://dev.mysql.com/doc/mysql-errors/8.4/en/server-error-reference.html).
                    if case .queryFailed(_, let code, _)? = error?.failedAt.error as? DriverError {
                        #expect(code == 1845 || code == 1846, "\(column): \(code ?? 0)")
                    } else {
                        Issue.record("\(column): \(String(describing: error))")
                    }
                    #expect(plan.outcome(endedBy: error) == .init(saved: [], unknown: [], missingRight: nil, needsCopy: true))
                }
                let after = try await definition(table, fixture)
                #expect(after.contains("`hidden` bigint") && after.contains("enum('a','it''s','b')"), "\(after)")
            }
        }
    }

    /// The column `n` of a table made of `text`, before and after a comment.
    private func comments(on server: TestServer, _ text: String) async throws -> (before: String, after: String) {
        DriverRegistry.register(MySQLDriver.self)
        let database = try #require(server.database)
        let table = TableRef(database: database, name: AlterationFixture.uniqueName("berry_comments"))
        var texts = (before: "", after: "")
        try await AlterationFixture.run(
            AlterationFixture.config(.mysql, server), setup: ["CREATE TABLE `\(table.name)` \(text)"],
            cleanup: ["DROP TABLE IF EXISTS `\(table.name)`"]
        ) { fixture in
            texts.before = try await definition(table, fixture)
            try await fixture.comment([CommentEdit(object: table, kind: .table, column: "n", new: "New")])
            texts.after = try await definition(table, fixture)
        }
        return texts
    }

    /// None of them has to be copied for a comment.
    @Test(arguments: TestServer.mysqlFamily, [
        "(n int DEFAULT (1 + 1))", "(n int, m int, CHECK (n > 0 AND m > 0))", "(n int CHECK (n > 0))",
        "(id int AUTO_INCREMENT PRIMARY KEY, n int) ENGINE = MyISAM", "(n int) ENGINE = MyISAM", "(n int) PARTITION BY HASH (n) PARTITIONS 2",
    ])
    func everyKindOfTableTakesAComment(server: TestServer, text: String) async throws {
        let (before, after) = try await comments(on: server, text)
        #expect(after != before && after.replacingOccurrences(of: " COMMENT 'New'", with: "") == before, "\(after)")
    }

    /// By its source MySQL takes these columns in a check for changed, though
    /// they are not, and refuses to work in place
    /// (`is_any_check_constraints_evaluation_required` in
    /// https://github.com/mysql/mysql-server/blob/8.4/sql/sql_table.cc).
    /// MariaDB looks at a check only when it is added.
    @Test(arguments: TestServer.mysqlFamily, ["(n int, day datetime, CHECK (day > '2000-01-01'))", "(n int, kind enum('a','b'), CHECK (kind = 'a'))"])
    func aCheckOfADateOrAnEnum(server: TestServer, text: String) async throws {
        guard !server.label.contains("MARIADB") else {
            #expect(try await comments(on: server, text).after.contains("COMMENT 'New'"))
            return
        }
        let error = await #expect(throws: UndoneApplyError.self) { _ = try await comments(on: server, text) }
        guard case .queryFailed(_, 1845?, _)? = error?.failedAt.error as? DriverError else {
            Issue.record("\(String(describing: error))")
            return
        }
    }

    /// https://mariadb.com/docs/server/reference/sql-structure/temporal-tables/system-versioned-tables
    @Test(arguments: TestServer.mysqlFamily.filter { $0.label.contains("MARIADB") })
    func aTableWithItsHistory(server: TestServer) async throws {
        DriverRegistry.register(MySQLDriver.self)
        let database = try #require(server.database)
        let table = TableRef(database: database, name: AlterationFixture.uniqueName("berry_comments"))
        try await AlterationFixture.run(
            AlterationFixture.config(.mysql, server),
            setup: ["CREATE TABLE `\(table.name)` (n int, m int WITHOUT SYSTEM VERSIONING) WITH SYSTEM VERSIONING"],
            cleanup: ["DROP TABLE IF EXISTS `\(table.name)`"]
        ) { fixture in
            let columns = ["n", "m"].map { CommentEdit(object: table, kind: .table, column: $0, new: "New") }
            let plan = try await CommentPlan.read(columns, on: fixture.session)
            #expect(plan.refused.map(\.obstacle) == columns.map { _ in .column(.columnHas("system_versioning_alter_history = ERROR")) })
            try await fixture.comment([CommentEdit(object: table, kind: .table, new: "New")])
            let before = try await definition(table, fixture)
            try await fixture.rows("SET SESSION system_versioning_alter_history = KEEP")
            try await fixture.comment(columns)
            #expect(try await definition(table, fixture).replacingOccurrences(of: " COMMENT 'New'", with: "") == before)
        }
    }

    /// Each statement is saved for itself. The login may change the first
    /// table and not the second.
    @Test(arguments: TestServer.mysqlFamily)
    func missingRightIsNamed(server: TestServer) async throws {
        try await withTable(server) { fixture, table in
            let other = TableRef(database: table.database, name: table.name + "_b"), user = AlterationFixture.uniqueName("berry_ro")
            let database = try #require(table.database)
            var failure: (any Error)?
            do {
                for sql in [
                    "CREATE TABLE `\(other.name)` (id int)", "CREATE USER '\(user)'@'%' IDENTIFIED BY '\(server.password)'",
                    "GRANT SELECT ON `\(database)`.* TO '\(user)'@'%'",
                    "GRANT ALTER, CREATE, INSERT ON `\(database)`.`\(table.name)` TO '\(user)'@'%'",
                ] { try await fixture.rows(sql) }
                try await AlterationFixture.run(AlterationFixture.config(.mysql, server, username: user), setup: [], cleanup: []) { limited in
                    let plan = try await CommentPlan.read([
                        CommentEdit(object: table, kind: .table, new: "New"), CommentEdit(object: other, kind: .table, new: "New"),
                    ], on: limited.session)
                    #expect(plan.statements.count == 2)
                    let error = await #expect(throws: PartialApplyError.self) { try await plan.run(on: limited.session) }
                    let outcome = plan.outcome(endedBy: error)
                    #expect(outcome.saved.map(\.object) == [table] && outcome.unknown.isEmpty)
                    #expect(outcome.missingRight == .missingPrivilege("ALTER ON `\(database)`.`\(other.name)`"))
                }
                #expect(try await CommentPlan.read([CommentEdit(object: table, kind: .table, new: "New")], on: fixture.session).edits.isEmpty)
            } catch {
                failure = error
            }
            _ = try? await fixture.rows("DROP USER '\(user)'@'%'")
            _ = try? await fixture.rows("DROP TABLE IF EXISTS `\(other.name)`")
            if let failure { throw failure }
        }
    }

    /// The server would store "?" for the last one, and without strict mode
    /// cut the others.
    @Test(arguments: TestServer.mysqlFamily)
    func tooLongIsSaidBeforeTheReview(server: TestServer) async throws {
        try await withTable(server) { fixture, table in
            try await fixture.comment([
                CommentEdit(object: table, kind: .table, new: String(repeating: "é", count: 2_048)),
                CommentEdit(object: table, kind: .table, column: "kind", new: String(repeating: "é", count: 1_024)),
            ])
            let plan = try await CommentPlan.read([
                CommentEdit(object: table, kind: .table, new: String(repeating: "é", count: 2_049)),
                CommentEdit(object: table, kind: .table, column: "kind", new: String(repeating: "é", count: 1_025)),
                CommentEdit(object: table, kind: .table, column: "id", new: "😀"),
            ], on: fixture.session)
            #expect(plan.refused.map(\.obstacle) == [
                .tooLong(limit: 2_048, isBytes: false), .tooLong(limit: 1_024, isBytes: false), .characterNotSupported,
            ])
        }
    }
}

@Suite("Comment plan on SQL Server", .serialized, .enabled(if: !TestServer.sqlServerFamily.isEmpty))
struct SQLServerCommentPlanTests {
    private func withTable(
        _ server: TestServer, _ body: (AlterationFixture, TableRef) async throws -> Void
    ) async throws {
        DriverRegistry.register(SQLServerDriver.self)
        let table = TableRef(database: "dbo", name: AlterationFixture.uniqueName("berry_comments"))
        try await AlterationFixture.run(AlterationFixture.config(.sqlserver, server), setup: [
            "CREATE TABLE dbo.\(table.name) (id int, note nvarchar(20), day date)",
            "CREATE VIEW dbo.\(table.name)_v AS SELECT id FROM dbo.\(table.name)",
        ], cleanup: ["DROP VIEW IF EXISTS dbo.\(table.name)_v", "DROP TABLE IF EXISTS dbo.\(table.name)"]) { try await body($0, table) }
    }

    private func property(_ procedure: String, _ value: String?, on table: TableRef, column: String) -> String {
        "EXEC sys.\(procedure) @name = N'MS_Description'\(value.map { ", @value = \($0)" } ?? ""), @level0type = N'SCHEMA', "
            + "@level0name = N'dbo', @level1type = N'TABLE', @level1name = N'\(table.name)', @level2type = N'COLUMN', @level2name = N'\(column)'"
    }

    @Test(arguments: TestServer.sqlServerFamily)
    func aLockEndsTheRun(server: TestServer) async throws {
        try await withTable(server) { fixture, table in
            try await fixture.expectLock(
                CommentEdit(object: table, kind: .table, new: "New"), on: server, begin: "BEGIN TRANSACTION",
                holding: "SELECT * FROM dbo.\(table.name) WITH (TABLOCKX, HOLDLOCK)", limit: "SELECT @@LOCK_TIMEOUT"
            )
        }
    }

    @Test(arguments: TestServer.sqlServerFamily)
    func anEmptyPropertyIsUpdated(server: TestServer) async throws {
        try await withTable(server) { fixture, table in
            try await fixture.rows(property("sp_addextendedproperty", "N''", on: table, column: "id"))
            try await fixture.rows(property("sp_addextendedproperty", "NULL", on: table, column: "note"))
            let view = TableRef(database: "dbo", name: table.name + "_v")
            func edits(_ text: String?) -> [CommentEdit] {
                [
                    CommentEdit(object: table, kind: .table, new: text), CommentEdit(object: table, kind: .table, column: "id", new: text),
                    CommentEdit(object: table, kind: .table, column: "note", new: text), CommentEdit(object: view, kind: .view, new: text),
                    CommentEdit(object: view, kind: .view, column: "id", new: text),
                ]
            }
            #expect(try await CommentPlan.read(edits("New"), on: fixture.session).edits.map(\.old) == [nil, "", "", nil, nil])
            for text in [awkward, "Second", nil] { try await fixture.comment(edits(text)) }
        }
    }

    /// Not a text, so it would be lost.
    @Test(arguments: TestServer.sqlServerFamily)
    func aPropertyOfAnotherTypeStays(server: TestServer) async throws {
        try await withTable(server) { fixture, table in
            try await fixture.rows(property("sp_addextendedproperty", "42", on: table, column: "day"))
            let plan = try await CommentPlan.read([CommentEdit(object: table, kind: .table, column: "day", new: "Day")], on: fixture.session)
            #expect(plan.refused.map(\.obstacle) == [.notRead])
        }
    }

    @Test(arguments: TestServer.sqlServerFamily)
    func commentChangedMeanwhileStopsTheRun(server: TestServer) async throws {
        try await withTable(server) { fixture, table in
            try await fixture.expectStop([
                CommentEdit(object: table, kind: .table, new: "New"), CommentEdit(object: table, kind: .table, column: "id", new: "Key"),
            ], meanwhile: property("sp_addextendedproperty", "N'Written by another'", on: table, column: "id"), at: table)
        }
    }

    @Test(arguments: TestServer.sqlServerFamily)
    func missingRightIsNamed(server: TestServer) async throws {
        try await withTable(server) { fixture, table in
            let user = AlterationFixture.uniqueName("berry_user")
            let edit = CommentEdit(object: table, kind: .table, new: "New")
            var failure: (any Error)?
            do {
                for sql in ["CREATE USER \(user) WITHOUT LOGIN", "GRANT SELECT ON dbo.\(table.name) TO \(user)", "EXECUTE AS USER = '\(user)'"] {
                    try await fixture.rows(sql)
                }
                let refused = try await CommentPlan.read([edit], on: fixture.session).refused
                #expect(refused.map(\.obstacle) == [.missingPrivilege("ALTER ON [dbo].[\(table.name)]")])
                for sql in ["REVERT", "GRANT ALTER ON dbo.\(table.name) TO \(user)", "EXECUTE AS USER = '\(user)'"] {
                    try await fixture.rows(sql)
                }
                try await fixture.comment([edit])
            } catch {
                failure = error
            }
            for sql in ["REVERT", "DROP USER \(user)"] { _ = try? await fixture.rows(sql) }
            if let failure { throw failure }
        }
    }

    /// In a database of its own, and not on SQL Server 2025, for the reasons
    /// given at `SQLServerTransactionScopeTests.memoryOptimizedObjectsAreDropped`.
    @Test(arguments: TestServer.sqlServerFamily.filter { $0.label != "BERRYDB_TEST_MSSQL2025" })
    func memoryOptimizedTableIsRefused(server: TestServer) async throws {
        DriverRegistry.register(SQLServerDriver.self)
        let database = AlterationFixture.uniqueName("berry_comments_mem")
        try await AlterationFixture.run(AlterationFixture.config(.sqlserver, server), setup: [
            "CREATE DATABASE \(database)", "ALTER DATABASE \(database) ADD FILEGROUP mem CONTAINS MEMORY_OPTIMIZED_DATA",
            "ALTER DATABASE \(database) ADD FILE (NAME = 'mem', FILENAME = '/var/opt/mssql/data/\(database)') TO FILEGROUP mem",
            "USE \(database)", "CREATE TABLE dbo.fast (id INT NOT NULL PRIMARY KEY NONCLUSTERED) WITH (MEMORY_OPTIMIZED = ON)",
        ], cleanup: [
            "USE \(server.database ?? "master")", "ALTER DATABASE \(database) SET SINGLE_USER WITH ROLLBACK IMMEDIATE", "DROP DATABASE \(database)",
        ]) { fixture in
            let fast = TableRef(database: "dbo", name: "fast")
            let plan = try await CommentPlan.read([
                CommentEdit(object: fast, kind: .table, new: "New"), CommentEdit(object: fast, kind: .table, column: "id", new: "Key"),
            ], on: fixture.session)
            #expect(plan.refused.map(\.obstacle) == [.memoryOptimized, .memoryOptimized] && plan.statements.isEmpty)
        }
    }
}
