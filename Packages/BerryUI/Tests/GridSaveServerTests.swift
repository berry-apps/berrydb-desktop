import BerryDriverKit
import BerryDriverMySQL
import BerryDriverPostgres
import BerryDriverSQLServer
import BerryDriverTestKit
import Foundation
import Testing

@testable import BerryCore
@testable import BerryUI

/// A grid saves its edits on a real server and shows what the server made of
/// them. The tables are read and changed behind the grid's back through a
/// connection of their own.
@MainActor
private struct GridOnServer {
    /// How an engine spells the parts of the two tables that differ.
    struct Spelling {
        let driver: any DatabaseDriver.Type
        /// A column the server fills with `name` in capitals.
        let upperName: String
        let generatedKey: String
    }

    let session: Session
    let observer: any DriverConnection
    /// `(code, name, upper_name, c)` keyed by the text `code`; `c` has the
    /// default 'x'. Holds the rows a, b and c.
    let texts: String
    /// `(id, name)` where the server numbers the rows. Holds one row.
    let numbered: String

    /// - Parameter login: signs the grid in, and not the observer, as this new
    ///   login of a SQL Server whose language is British, which reads the day
    ///   of a date first.
    static func with(
        _ spelling: Spelling, _ server: TestServer, login: String? = nil, _ body: (GridOnServer) async throws -> Void
    ) async throws {
        DriverRegistry.register(spelling.driver)
        let config = ConnectionConfig(
            driver: spelling.driver.id, name: "grid", host: server.host, port: server.port,
            username: server.username, password: server.password, database: server.database
        )
        let observer = try await spelling.driver.init().connect(config)
        let manager = ConnectionManager()
        var gridConfig = config
        if let login {
            _ = try await rows(observer.execute(
                "CREATE LOGIN \(login) WITH PASSWORD = '\(server.password)', DEFAULT_LANGUAGE = British"
            ))
            _ = try await rows(observer.execute("ALTER SERVER ROLE sysadmin ADD MEMBER \(login)"))
            gridConfig = ConnectionConfig(
                driver: spelling.driver.id, name: "grid", host: server.host, port: server.port,
                username: login, password: server.password, database: server.database
            )
        }
        let session = try await manager.open(gridConfig)
        let suffix = UUID().uuidString.prefix(8).lowercased()
        let grid = GridOnServer(
            session: session, observer: observer, texts: "berry_grid_\(suffix)", numbered: "berry_numbered_\(suffix)"
        )
        // Held until the tables are dropped.
        var failure: (any Error)?
        do {
            for sql in [
                """
                CREATE TABLE \(grid.texts) (code VARCHAR(20) NOT NULL PRIMARY KEY, name VARCHAR(50) NULL,
                upper_name \(spelling.upperName), c VARCHAR(20) NULL DEFAULT 'x')
                """,
                "INSERT INTO \(grid.texts) (code, name) VALUES ('a', 'one'), ('b', 'two'), ('c', 'three')",
                "CREATE TABLE \(grid.numbered) (id \(spelling.generatedKey), name VARCHAR(50) NULL)",
                "INSERT INTO \(grid.numbered) (name) VALUES ('one')",
            ] { try await grid.behindTheGrid(sql) }
            try await body(grid)
        } catch {
            failure = error
        }
        await manager.close(session.id)
        for table in [grid.texts, grid.numbered] { _ = try? await grid.behindTheGrid("DROP TABLE \(table)") }
        if let login { _ = try? await grid.behindTheGrid("DROP LOGIN \(login)") }
        await observer.close()
        if let failure { throw failure }
    }

    @discardableResult
    func behindTheGrid(_ sql: String) async throws -> [[BerryValue]] {
        try await Self.rows(observer.execute(sql))
    }

    private static func rows(_ stream: AsyncThrowingStream<ResultEvent, Error>) async throws -> [[BerryValue]] {
        var rows: [[BerryValue]] = []
        for try await event in stream {
            if case .rows(let batch) = event { rows += batch }
        }
        return rows
    }

    private func open(_ table: String) async throws -> TableTabState {
        let catalog = SchemaCatalog(session: session)
        let object = try #require(try await catalog.objects().first { $0.name == table })
        let grid = TableTabState(object: object)
        grid.load(session: session, catalog: catalog)
        await grid.buffer.waitUntilFinished()
        while !grid.detailLoaded { try await Task.sleep(for: .milliseconds(5)) }
        #expect(grid.canEdit)
        return grid
    }

    private func row(_ key: BerryValue, in grid: TableTabState) throws -> Int {
        try #require(grid.buffer.rows.firstIndex { $0[0] == key }, "\(key) in \(grid.buffer.rows)")
    }

    // MARK: What each engine is asked

    /// The changed and the new row show the column the server computes. The
    /// row that was not touched is not read, so it still shows what it did.
    func savedRowsAreReadBack() async throws {
        let grid = try await open(texts)
        grid.stageEdit(row: try row(.text("a"), in: grid), column: 1, text: "first")
        grid.stageDeleteRows([try row(.text("b"), in: grid)])
        grid.addInsertRow()
        // Typed digits in a text key: the server stores and compares text.
        grid.stageEdit(row: grid.buffer.rowCount, column: 0, text: "42")
        grid.stageEdit(row: grid.buffer.rowCount, column: 1, text: "new")
        try await behindTheGrid("UPDATE \(texts) SET name = 'elsewhere' WHERE code = 'c'")

        await grid.save(on: session)

        #expect(grid.applyError == nil)
        #expect(grid.staging.savedRowsNote == nil)
        #expect(grid.pendingCount == 0)
        #expect(Set(grid.buffer.rows) == [
            [.text("a"), .text("first"), .text("FIRST"), .text("x")],
            [.text("c"), .text("three"), .text("THREE"), .text("x")],
            [.text("42"), .text("new"), .text("NEW"), .text("x")],
        ])
        #expect(Set(try await behindTheGrid("SELECT code, name FROM \(texts)")) == [
            [.text("a"), .text("first")], [.text("c"), .text("elsewhere")], [.text("42"), .text("new")],
        ])
    }

    /// Only the server knows the key of the new row, so all rows are read.
    func aRowTheServerNumberedIsReadBack() async throws {
        let grid = try await open(numbered)
        grid.addInsertRow()
        grid.stageEdit(row: grid.buffer.rowCount, column: 1, text: "two")
        await grid.save(on: session)
        #expect(grid.applyError == nil)
        #expect(grid.staging.savedRowsNote == nil)
        let added = try #require(grid.buffer.rows.firstIndex { $0[1] == .text("two") })
        #expect(!grid.buffer.rows[added][0].isNull)

        // The new row has its key, so it can be changed right away.
        grid.stageEdit(row: added, column: 1, text: "changed")
        await grid.save(on: session)
        #expect(grid.applyError == nil)
        #expect(Set(try await behindTheGrid("SELECT name FROM \(numbered)")) == [[.text("one")], [.text("changed")]])
    }

    /// A changed, a deleted and an added row, and one that the server had
    /// numbered: the tables hold what they did before.
    func aSaveIsUndone() async throws {
        let read = "SELECT code, name, c FROM \(texts)", readNumbered = "SELECT id, name FROM \(numbered)"
        try await behindTheGrid("UPDATE \(texts) SET c = 'kept' WHERE code = 'b'")
        let before = Set(try await behindTheGrid(read)), numberedBefore = try await behindTheGrid(readNumbered)

        let grid = try await open(texts)
        grid.stageEdit(row: try row(.text("a"), in: grid), column: 1, text: "first")
        grid.stageDeleteRows([try row(.text("b"), in: grid)])
        grid.addInsertRow()
        grid.stageEdit(row: grid.buffer.rowCount, column: 0, text: "42")
        await grid.save(on: session)
        try await undo(grid)
        #expect(Set(try await behindTheGrid(read)) == before)

        let counted = try await open(numbered)
        counted.stageDeleteRows([0])
        counted.addInsertRow()
        counted.stageEdit(row: counted.buffer.rowCount, column: 1, text: "two")
        await counted.save(on: session)
        #expect(try await behindTheGrid(readNumbered) != numberedBefore)
        try await undo(counted)
        #expect(try await behindTheGrid(readNumbered) == numberedBefore)
        // The session still numbers new rows itself.
        counted.addInsertRow()
        counted.stageEdit(row: counted.buffer.rowCount, column: 1, text: "three")
        await counted.save(on: session)
        #expect(counted.applyError == nil)
    }

    /// A type, a stored value as SQL, what is typed over it, and the column as
    /// the server itself shows it, `{c}` being its name.
    typealias KeptValue = (type: String, stored: String, typed: String, shown: String)

    /// A deleted row and edited cells hold the same as before the save, down
    /// to what the driver could have rounded.
    func everyValueComesBack(_ columns: [KeptValue]) async throws {
        let definitions = columns.enumerated().map { "c\($0.offset) \($0.element.type) NULL" }.joined(separator: ", ")
        try await withTable("_v", definitions) { table in
            let values = columns.map(\.stored).joined(separator: ", ")
            try await behindTheGrid("INSERT INTO \(table) VALUES (1, \(values)), (2, \(values))")
            let shown = columns.enumerated().map { $0.element.shown.replacingOccurrences(of: "{c}", with: "c\($0.offset)") }
            let read = "SELECT id, \(shown.joined(separator: ", ")) FROM \(table) ORDER BY id"
            let before = try await behindTheGrid(read)

            let grid = try await open(table)
            let edited = try row(.int(2), in: grid)
            grid.stageDeleteRows([try row(.int(1), in: grid)])
            for (index, column) in columns.enumerated() {
                grid.stageEdit(row: edited, column: index + 1, text: column.typed)
                #expect(grid.editError == nil, "\(column.type)")
            }
            await grid.save(on: session)
            #expect(try await behindTheGrid(read) != before)
            try await undo(grid)
            #expect(try await behindTheGrid(read) == before)
        }
    }

    private func undo(_ grid: TableTabState) async throws {
        #expect(grid.applyError == nil)
        await grid.openUndo(session: session)?.value
        let review = try #require(grid.staging.review, "\(grid.applyError ?? "")")
        #expect(review.leftOut.map(\.reason) == [])
        await grid.staging.commitReview()
        #expect(grid.staging.review == nil, "\(review.error ?? grid.applyError ?? "")")
        grid.staging.review = nil
    }

    /// What a delete did in another table and a trigger of a delete, each with
    /// `{t}` for the table. The other rows of the save are undone.
    func whatADeleteTookWithItIsNamed(trigger: [String], cleanUp: [String] = []) async throws {
        try await withTable("_p", "name VARCHAR(20) NULL") { table in
            let child = table + "_child"
            func filled(_ sql: String) -> String { sql.replacingOccurrences(of: "{t}", with: table) }
            try await behindTheGrid("INSERT INTO \(table) VALUES (1, 'one'), (2, 'two'), (3, 'three')")
            try await behindTheGrid("""
                CREATE TABLE \(child) (n INT NOT NULL PRIMARY KEY, p INT NULL,
                FOREIGN KEY (p) REFERENCES \(table)(id) ON DELETE CASCADE)
                """)
            do {
                try await behindTheGrid("INSERT INTO \(child) VALUES (1, 1), (2, NULL)")
                let grid = try await open(table)
                grid.stageDeleteRows([0, 1])
                await grid.save(on: session)
                await grid.openUndo(session: session)?.value
                let review = try #require(grid.staging.review)
                #expect(review.leftOut.map(\.name) == ["id = 1"])
                #expect(review.leftOut.first?.reason.contains(child) == true)
                await grid.staging.commitReview()
                #expect(try await behindTheGrid("SELECT id FROM \(table) ORDER BY id") == [[.int(2)], [.int(3)]])

                for sql in trigger { try await behindTheGrid(filled(sql)) }
                grid.stageDeleteRows([try row(.int(3), in: grid)])
                await grid.save(on: session)
                await grid.openUndo(session: session)?.value
                #expect(grid.staging.review?.leftOut.first?.reason.contains("\(table)_gone") == true)
                grid.staging.review = nil
            } catch {
                _ = try? await behindTheGrid("DROP TABLE \(child)")
                throw error
            }
            try await behindTheGrid("DROP TABLE \(child)")
            for sql in cleanUp { try await behindTheGrid(filled(sql)) }
        }
    }

    /// A policy hides the rows of the table that refers to this one, `{c}`
    /// in `hide` and `cleanUp`, with `{t}` for this one.
    func aHiddenRowThatFollowsIsNotRisked(hide: [String], signIn: String?, cleanUp: [String]) async throws {
        try await withTable("_p", "name VARCHAR(20) NULL") { table in
            let child = table + "_child"
            func filled(_ sql: String) -> String {
                sql.replacingOccurrences(of: "{t}", with: table).replacingOccurrences(of: "{c}", with: child)
            }
            try await behindTheGrid("INSERT INTO \(table) VALUES (1, 'one'), (2, 'two')")
            try await behindTheGrid("""
                CREATE TABLE \(child) (n INT NOT NULL PRIMARY KEY, p INT NULL,
                FOREIGN KEY (p) REFERENCES \(table)(id) ON DELETE CASCADE)
                """)
            var failure: (any Error)?
            do {
                for sql in hide { try await behindTheGrid(filled(sql)) }
                if let signIn { _ = try await Self.rows(session.connection.execute(filled(signIn))) }
                let grid = try await open(table)
                grid.stageDeleteRows([try row(.int(2), in: grid)])
                grid.addInsertRow()
                grid.stageEdit(row: grid.buffer.rowCount, column: 0, text: "3")
                await grid.save(on: session)
                #expect(grid.applyError == nil)
                await grid.openUndo(session: session)?.value
                let review = try #require(grid.staging.review)
                #expect(review.statements.isEmpty)
                #expect(Set(review.leftOut.map(\.name)) == ["id = 2", "id = 3"])
                grid.staging.review = nil
            } catch {
                failure = error
            }
            for sql in cleanUp + ["DROP TABLE {c}"] { _ = try? await behindTheGrid(filled(sql)) }
            if let failure { throw failure }
        }
    }

    /// Somebody adds a row that refers to the added one while the review is
    /// open, the second time beside a transaction that read before that.
    func aRowThatRefersMeanwhileStopsTheUndo() async throws {
        try await withTable("_p", "name VARCHAR(20) NULL") { table in
            let child = table + "_child"
            try await behindTheGrid("INSERT INTO \(table) VALUES (1, 'one')")
            try await behindTheGrid("""
                CREATE TABLE \(child) (n INT NOT NULL PRIMARY KEY, p INT NULL,
                FOREIGN KEY (p) REFERENCES \(table)(id) ON DELETE CASCADE)
                """)
            do {
                for (id, isInTransaction) in [(2, false), (3, true)] {
                    let grid = try await open(table)
                    grid.addInsertRow()
                    grid.stageEdit(row: grid.buffer.rowCount, column: 0, text: "\(id)")
                    await grid.save(on: session)
                    let transaction = TransactionController(session: session)
                    if isInTransaction { #expect(await transaction.begin(session: session)) }
                    await grid.openUndo(session: session)?.value
                    let review = try #require(grid.staging.review)
                    #expect(review.leftOut.isEmpty)
                    try await behindTheGrid("INSERT INTO \(child) VALUES (\(id), \(id))")
                    await grid.staging.commitReview()
                    #expect(review.error?.contains(child) == true, "\(review.error ?? "")")
                    if isInTransaction { #expect(await transaction.rollback(session: session)) }
                    #expect(try await behindTheGrid("SELECT p FROM \(child) WHERE n = \(id)") == [[.int(Int64(id))]])
                    grid.staging.review = nil
                }
            } catch {
                _ = try? await behindTheGrid("DROP TABLE \(child)")
                throw error
            }
            try await behindTheGrid("DROP TABLE \(child)")
        }
    }

    /// The transaction that added a row referring to the edited one is still
    /// open. `limit` ends a wait for its lock with an error.
    func anEditPassesRowsThatReferToIt(limit: String) async throws {
        try await withTable("_p", "name VARCHAR(20) NULL") { table in
            let child = table + "_child"
            try await behindTheGrid("INSERT INTO \(table) VALUES (1, 'one')")
            try await behindTheGrid("CREATE TABLE \(child) (n INT NOT NULL PRIMARY KEY, p INT NULL, FOREIGN KEY (p) REFERENCES \(table)(id))")
            let grid = try await open(table)
            _ = try await Self.rows(session.connection.execute(limit))
            try await behindTheGrid("BEGIN")
            try await behindTheGrid("INSERT INTO \(child) VALUES (1, 1)")
            grid.stageEdit(row: 0, column: 1, text: "new")
            await grid.save(on: session)
            #expect(grid.applyError == nil)
            #expect(try await behindTheGrid("SELECT name FROM \(table)") == [[.text("new")]])
            try await undo(grid)
            try await behindTheGrid("ROLLBACK")
            #expect(try await behindTheGrid("SELECT name FROM \(table)") == [[.text("one")]])
            try await behindTheGrid("DROP TABLE \(child)")
        }
    }

    /// The trigger of a partition, and a rule.
    func whatRunsBesideADeleteIsNamed() async throws {
        let table = texts + "_parts"
        try await behindTheGrid("CREATE TABLE \(table) (id INT PRIMARY KEY, name TEXT) PARTITION BY RANGE (id)")
        do {
            try await behindTheGrid("CREATE TABLE \(table)_1 PARTITION OF \(table) FOR VALUES FROM (0) TO (100)")
            try await behindTheGrid("INSERT INTO \(table) VALUES (1, 'one'), (2, 'two')")
            try await behindTheGrid("CREATE FUNCTION \(table)_f() RETURNS trigger LANGUAGE plpgsql AS 'BEGIN RETURN OLD; END'")
            try await behindTheGrid("CREATE TRIGGER \(table)_gone AFTER DELETE ON \(table)_1 FOR EACH ROW EXECUTE FUNCTION \(table)_f()")
            try await behindTheGrid("CREATE RULE \(table)_also AS ON DELETE TO \(table) DO ALSO NOTIFY \(table)_gone")
            let grid = try await open(table)
            grid.stageDeleteRows([0])
            await grid.save(on: session)
            await grid.openUndo(session: session)?.value
            let reason = try #require(grid.staging.review?.leftOut.first?.reason)
            #expect(reason.contains("\(table)_gone") && reason.contains("\(table)_also"), "\(reason)")
        } catch {
            _ = try? await behindTheGrid("DROP TABLE \(table)")
            _ = try? await behindTheGrid("DROP FUNCTION \(table)_f()")
            throw error
        }
        try await behindTheGrid("DROP TABLE \(table)")
        try await behindTheGrid("DROP FUNCTION \(table)_f()")
    }

    /// The account may write the table and not read the one it refers to,
    /// which the server does for it when it checks the foreign key.
    func aTableThatMayNotBeReadIsNamed() async throws {
        try await withTable("_p", "name VARCHAR(20) NULL") { parent in
            let table = parent + "_child", role = parent + "_role"
            try await behindTheGrid("CREATE TABLE \(table) (id INT PRIMARY KEY, p INT REFERENCES \(parent) (id))")
            var failure: (any Error)?
            do {
                try await behindTheGrid("INSERT INTO \(parent) VALUES (1, 'one')")
                try await behindTheGrid("INSERT INTO \(table) VALUES (1, 1), (2, NULL)")
                try await behindTheGrid("CREATE ROLE \(role)")
                try await behindTheGrid("GRANT SELECT, INSERT, UPDATE, DELETE ON \(table) TO \(role)")
                _ = try await Self.rows(session.connection.execute("SET ROLE \(role)"))
                let grid = try await open(table)
                grid.stageDeleteRows([0, 1])
                await grid.save(on: session)
                #expect(grid.applyError == nil)
                await grid.openUndo(session: session)?.value
                let review = try #require(grid.staging.review, "\(grid.applyError ?? "")")
                #expect(review.leftOut.map(\.name) == ["id = 1"])
                #expect(review.leftOut.first?.reason.contains(parent) == true)
                await grid.staging.commitReview()
                #expect(try await behindTheGrid("SELECT id FROM \(table)") == [[.int(2)]])
            } catch {
                failure = error
            }
            for sql in ["DROP TABLE \(table)", "DROP OWNED BY \(role)", "DROP ROLE \(role)"] { _ = try? await behindTheGrid(sql) }
            if let failure { throw failure }
        }
    }

    /// The deleted row is one of the table that inherits, with a column of its
    /// own.
    func aRowOfAnInheritingTableStaysDeleted() async throws {
        try await withTable("_p", "name VARCHAR(20) NULL") { table in
            let child = table + "_child"
            try await behindTheGrid("CREATE TABLE \(child) (state TEXT) INHERITS (\(table))")
            do {
                try await behindTheGrid("INSERT INTO \(child) VALUES (1, 'one', 'WI'), (2, 'two', 'MN')")
                let grid = try await open(table)
                grid.stageDeleteRows([try row(.int(1), in: grid)])
                grid.stageEdit(row: try row(.int(2), in: grid), column: 1, text: "new")
                grid.addInsertRow()
                grid.stageEdit(row: grid.buffer.rowCount, column: 0, text: "3")
                await grid.save(on: session)
                #expect(grid.applyError == nil)
                await grid.openUndo(session: session)?.value
                let review = try #require(grid.staging.review)
                #expect(Set(review.leftOut.map(\.name)) == ["id = 1", "id = 3"])
                #expect(review.leftOut.allSatisfy { $0.reason.contains("inherit") })
                await grid.staging.commitReview()
                #expect(grid.staging.review == nil, "\(review.error ?? "")")
                #expect(try await behindTheGrid("SELECT id, name, state FROM \(child)") == [[.int(2), .text("two"), .text("MN")]])
                #expect(try await behindTheGrid("SELECT id FROM ONLY \(table)") == [[.int(3)]])
            } catch {
                _ = try? await behindTheGrid("DROP TABLE \(child)")
                throw error
            }
            try await behindTheGrid("DROP TABLE \(child)")
        }
    }

    /// A deleted row returns to its partition. With a foreign key to the
    /// partition itself it stays deleted, since other rows went with it.
    func aForeignKeyToAPartitionCounts() async throws {
        let table = texts + "_parts", note = texts + "_note"
        try await behindTheGrid("CREATE TABLE \(table) (id INT PRIMARY KEY, name TEXT) PARTITION BY RANGE (id)")
        do {
            try await behindTheGrid("CREATE TABLE \(table)_1 PARTITION OF \(table) FOR VALUES FROM (0) TO (100)")
            try await behindTheGrid("CREATE TABLE \(table)_2 PARTITION OF \(table) FOR VALUES FROM (100) TO (200)")
            try await behindTheGrid("INSERT INTO \(table) VALUES (1, 'one'), (2, 'two'), (101, 'far')")
            let read = "SELECT id, name, tableoid::regclass::text FROM \(table) ORDER BY id", before = try await behindTheGrid(read)
            let ordinary = try await open(table)
            ordinary.stageDeleteRows([try row(.int(1), in: ordinary), try row(.int(101), in: ordinary)])
            await ordinary.save(on: session)
            try await undo(ordinary)
            #expect(try await behindTheGrid(read) == before)

            try await behindTheGrid("""
                CREATE TABLE \(note) (n INT PRIMARY KEY,
                log_id INT REFERENCES \(table)_1 (id) ON DELETE CASCADE ON UPDATE CASCADE)
                """)
            try await behindTheGrid("INSERT INTO \(note) VALUES (1, 1), (2, 2)")
            let grid = try await open(table)
            grid.stageDeleteRows([try row(.int(1), in: grid)])
            grid.stageEdit(row: try row(.int(2), in: grid), column: 0, text: "3")
            grid.stageEdit(row: try row(.int(101), in: grid), column: 1, text: "new")
            await grid.save(on: session)
            #expect(grid.applyError == nil)
            #expect(try await behindTheGrid("SELECT n, log_id FROM \(note)") == [[.int(2), .int(3)]])
            await grid.openUndo(session: session)?.value
            let review = try #require(grid.staging.review)
            #expect(Set(review.leftOut.map(\.name)) == ["id = 1", "id = 3"])
            #expect(review.leftOut.allSatisfy { $0.reason.contains(note) })
            #expect(review.statements.count == 1)
            await grid.staging.commitReview()
            #expect(try await behindTheGrid("SELECT id, name FROM \(table) ORDER BY id") == [[.int(3), .text("two")], [.int(101), .text("far")]])
        } catch {
            _ = try? await behindTheGrid("DROP TABLE IF EXISTS \(note)")
            _ = try? await behindTheGrid("DROP TABLE \(table)")
            throw error
        }
        try await behindTheGrid("DROP TABLE \(note)")
        try await behindTheGrid("DROP TABLE \(table)")
    }

    /// `SELECT *` leaves out the column `secret`, whose default is 0.
    func aColumnThatIsNotShownCounts(_ secret: String) async throws {
        try await withTable("_h", "name VARCHAR(20) NULL, secret \(secret)") { table in
            try await behindTheGrid("INSERT INTO \(table) (id, name, secret) VALUES (1, 'one', 42)")
            let read = "SELECT id, name, secret FROM \(table) ORDER BY id", before = try await behindTheGrid(read)
            #expect(try await behindTheGrid("SELECT * FROM \(table)") == [[.int(1), .text("one")]])
            let grid = try await open(table)
            grid.stageDeleteRows([0])
            await grid.save(on: session)
            #expect(try await behindTheGrid(read).isEmpty)
            try await undo(grid)
            #expect(try await behindTheGrid(read) == before)

            grid.addInsertRow()
            grid.stageEdit(row: grid.buffer.rowCount, column: 0, text: "2")
            await grid.save(on: session)
            #expect(grid.applyError == nil)
            try await behindTheGrid("UPDATE \(table) SET secret = 7 WHERE id = 2")
            await grid.openUndo(session: session)?.value
            let review = try #require(grid.staging.review)
            #expect(review.statements.isEmpty)
            #expect(review.leftOut.first?.cells.map(\.column) == ["secret"])
            grid.staging.review = nil
        }
    }

    /// The server fills in the period of a row and refuses a value for it.
    func aRowWithAPeriodComesBack() async throws {
        let period = """
            name VARCHAR(20) NULL, since DATETIME2 GENERATED ALWAYS AS ROW START HIDDEN NOT NULL,
            until DATETIME2 GENERATED ALWAYS AS ROW END HIDDEN NOT NULL, PERIOD FOR SYSTEM_TIME (since, until)
            """
        try await withTable("_h", period) { table in
            try await behindTheGrid("INSERT INTO \(table) (id, name) VALUES (1, 'one')")
            let grid = try await open(table)
            grid.stageDeleteRows([0])
            await grid.save(on: session)
            try await undo(grid)
            #expect(try await behindTheGrid("SELECT id, name FROM \(table)") == [[.int(1), .text("one")]])
        }
    }

    /// Who may not see the value would put back its mask.
    func aMaskedValueIsNotPutBack() async throws {
        let user = texts + "_user"
        try await behindTheGrid("CREATE USER \(user) WITHOUT LOGIN")
        do {
            try await withTable("_h", "name VARCHAR(20) MASKED WITH (FUNCTION = 'default()') NULL") { table in
                try await behindTheGrid("INSERT INTO \(table) VALUES (1, 'one')")
                try await behindTheGrid("GRANT SELECT, INSERT, UPDATE, DELETE ON \(table) TO \(user)")
                try await behindTheGrid("GRANT VIEW DEFINITION TO \(user)")
                _ = try await Self.rows(session.connection.execute("EXECUTE AS USER = '\(user)'"))
                let grid = try await open(table)
                grid.stageDeleteRows([0])
                await grid.save(on: session)
                #expect(grid.applyError == nil)
                await grid.openUndo(session: session)?.value
                let review = try #require(grid.staging.review)
                #expect(review.statements.isEmpty)
                #expect(review.leftOut.first?.reason.contains("name") == true)
                _ = try await Self.rows(session.connection.execute("REVERT"))
            }
        } catch {
            _ = try? await behindTheGrid("DROP USER \(user)")
            throw error
        }
        try await behindTheGrid("DROP USER \(user)")
    }

    /// 02:30 came twice in Berlin on that day, and 04:30 once.
    func anHourThatCameTwiceIsNotPutBack() async throws {
        try await withTable("_z", "seen_at TIMESTAMP NULL") { table in
            try await behindTheGrid("SET time_zone = '+00:00'")
            try await behindTheGrid("INSERT INTO \(table) VALUES (1, '2024-10-27 00:30:00'), (2, '2024-10-27 03:30:00')")
            let read = "SELECT id, CAST(seen_at AS CHAR) FROM \(table) ORDER BY id", before = try await behindTheGrid(read)
            _ = try await Self.rows(session.connection.execute("SET time_zone = 'Europe/Berlin'"))
            let grid = try await open(table)
            grid.stageDeleteRows([0, 1])
            await grid.save(on: session)
            #expect(try await behindTheGrid(read).isEmpty)
            await grid.openUndo(session: session)?.value
            let review = try #require(grid.staging.review)
            #expect(review.leftOut.map(\.name) == ["id = 1"])
            #expect(review.leftOut.first?.reason.contains("seen_at") == true)
            await grid.staging.commitReview()
            #expect(try await behindTheGrid(read) == Array(before.dropFirst()))
        }
    }

    /// The time of the last edit is that of the undo, as the review says.
    func aTimeTheServerSetsIsNamed() async throws {
        try await withTable("_u", "name VARCHAR(20) NULL, updated_at DATETIME NULL ON UPDATE CURRENT_TIMESTAMP") { table in
            try await behindTheGrid("INSERT INTO \(table) VALUES (1, 'one', '2020-01-01 00:00:00')")
            let grid = try await open(table)
            grid.stageEdit(row: 0, column: 1, text: "new")
            await grid.save(on: session)
            await grid.openUndo(session: session)?.value
            let review = try #require(grid.staging.review)
            #expect(review.warnings.contains { $0.contains("updated_at") })
            await grid.staging.commitReview()
            #expect(try await behindTheGrid("SELECT name, updated_at > '2020-01-01' FROM \(table)") == [[.text("one"), .int(1)]])
        }
    }

    func anEngineWithoutTransactionsIsNotUndone(_ engine: String) async throws {
        try await withTable("_e", "name VARCHAR(20) NULL") { table in
            try await behindTheGrid("ALTER TABLE \(table) ENGINE = \(engine)")
            try await behindTheGrid("INSERT INTO \(table) VALUES (1, 'one'), (2, 'two')")
            let grid = try await open(table)
            grid.stageEdit(row: try row(.int(1), in: grid), column: 1, text: "new")
            grid.stageDeleteRows([try row(.int(2), in: grid)])
            await grid.save(on: session)
            #expect(grid.applyError == nil)
            await grid.openUndo(session: session)?.value
            let review = try #require(grid.staging.review)
            #expect(review.statements.isEmpty)
            #expect(Set(review.leftOut.map(\.name)) == ["id = 1", "id = 2"])
            grid.staging.review = nil
        }
    }

    /// The session changes its zone after the save, and then while the review
    /// is open.
    func aTimeIsPutBackOnlyInItsTimeZone() async throws {
        try await withTable("_z", "seen_at TIMESTAMP NULL, name VARCHAR(20) NULL") { table in
            try await behindTheGrid("SET time_zone = '+00:00'")
            try await behindTheGrid("INSERT INTO \(table) VALUES (1, '2024-03-10 12:00:00', 'one'), (2, '2024-03-10 12:00:00', 'two')")
            let read = "SELECT id, CAST(seen_at AS CHAR), name FROM \(table) ORDER BY id", before = try await behindTheGrid(read)
            func setZone(_ zone: String) async throws {
                _ = try await Self.rows(session.connection.execute("SET time_zone = '\(zone)'"))
            }
            try await setZone("+00:00")
            let grid = try await open(table)
            grid.stageDeleteRows([try row(.int(1), in: grid)])
            grid.stageEdit(row: try row(.int(2), in: grid), column: 2, text: "new")
            await grid.save(on: session)

            try await setZone("+07:00")
            await grid.openUndo(session: session)?.value
            #expect(grid.staging.review?.leftOut.map(\.name) == ["id = 1"])
            #expect(grid.staging.review?.leftOut.first?.reason.contains("seen_at") == true)
            #expect(grid.staging.review?.statements.count == 1)
            grid.staging.review = nil

            try await setZone("+00:00")
            await grid.openUndo(session: session)?.value
            #expect(grid.staging.review?.leftOut.isEmpty == true)
            try await setZone("+07:00")
            await grid.staging.commitReview()
            #expect(grid.staging.review?.error != nil)
            #expect(try await behindTheGrid(read).count == 1)
            grid.staging.review = nil

            try await setZone("+00:00")
            try await undo(grid)
            #expect(try await behindTheGrid(read) == before)
        }
    }

    /// The row comes back from the save as the new clock shows it, and from
    /// the undo as well.
    func aSavedRowBringsItsTimeZone() async throws {
        try await withTable("_z", "seen_at TIMESTAMP NULL, name VARCHAR(20) NULL") { table in
            try await behindTheGrid("INSERT INTO \(table) VALUES (1, '2024-03-10 12:00:00', 'one'), (2, '2024-03-10 12:00:00', 'two')")
            func setZone(_ zone: String) async throws {
                _ = try await Self.rows(session.connection.execute("SET time_zone = '\(zone)'"))
            }
            try await setZone("Europe/Berlin")
            let grid = try await open(table)
            #expect(grid.buffer.timestampZones == ["Europe/Berlin"])
            grid.stageEdit(row: try row(.int(1), in: grid), column: 2, text: "new")
            await grid.save(on: session)
            #expect(grid.buffer.timestampZones == ["Europe/Berlin"])

            try await setZone("Asia/Tokyo")
            try await undo(grid)
            #expect(grid.buffer.timestampZones == ["Europe/Berlin", "Asia/Tokyo"])
        }
    }

    /// The catalog hides triggers and foreign keys from such a login without
    /// saying so. Its own save is not offered for an undo.
    func whoMayNotSeeTheWholeCatalogUndoesNothing() async throws {
        let user = texts + "_user"
        try await behindTheGrid("CREATE USER \(user) WITHOUT LOGIN")
        do {
            try await behindTheGrid("GRANT SELECT, INSERT, UPDATE, DELETE ON \(texts) TO \(user)")
            let grid = try await open(texts)
            grid.stageEdit(row: try row(.text("a"), in: grid), column: 1, text: "first")
            await grid.save(on: session)
            _ = try await Self.rows(session.connection.execute("EXECUTE AS USER = '\(user)'"))
            await grid.openUndo(session: session)?.value
            let review = try #require(grid.staging.review)
            #expect(review.statements.isEmpty)
            #expect(review.leftOut.map { $0.reason.contains("VIEW DEFINITION") } == [true])
            grid.staging.review = nil

            grid.stageEdit(row: try row(.text("b"), in: grid), column: 1, text: "second")
            await grid.save(on: session)
            #expect(grid.applyError == nil)
            #expect(try await behindTheGrid("SELECT name FROM \(texts) WHERE code = 'b'") == [[.text("second")]])
            #expect(grid.staging.lastSave == nil)
            _ = try await Self.rows(session.connection.execute("REVERT"))
        } catch {
            _ = try? await behindTheGrid("DROP USER \(user)")
            throw error
        }
        try await behindTheGrid("DROP USER \(user)")
    }

    /// The rows a foreign key can refer to are found beside the user's open
    /// transaction, by a part of a name in any letter case and by key.
    func aReferencedRowIsFound() async throws {
        try await withTable("_p", "name VARCHAR(20) NULL") { table in
            let child = table + "_child"
            try await behindTheGrid("INSERT INTO \(table) VALUES (1, 'Anna'), (2, '100%'), (3, 'Joanna')")
            try await behindTheGrid("CREATE TABLE \(child) (n INT NOT NULL PRIMARY KEY, p INT NULL, FOREIGN KEY (p) REFERENCES \(table)(id))")
            let router = PlanRouter()
            do {
                try await behindTheGrid("INSERT INTO \(child) VALUES (1, 1)")
                let grid = try await open(child), catalog = SchemaCatalog(session: session)
                let transaction = TransactionController(session: session)
                #expect(await transaction.begin(session: session))
                let referenced = try #require(try await catalog.referencedTable(by: "p", of: grid.object.ref))
                #expect(referenced.proposed == ["name"])
                func keys(_ text: String, current: [BerryValue] = []) async throws -> [BerryValue] {
                    let page = try await referenced.rows(matching: text, current: current, showing: ["name"], on: session, through: router)
                    return page.rows.map { $0.key[0] }
                }
                #expect(try await keys("", current: [.int(3)]) == [.int(3), .int(1), .int(2)])
                #expect(try await keys("ann") == [.int(1), .int(3)])
                #expect(try await keys("0%") == [.int(2)])
                #expect(try await keys("3") == [.int(3)])
                #expect(try await keys("x'") == [])
                #expect(SessionStateTracker.shared.state(for: session.id).hasOpenTransaction)

                grid.staging.stageKey(row: 0, ["p": .int(3)])
                await grid.save(on: session)
                #expect(grid.applyError == nil)
                #expect(await transaction.rollback(session: session))
                #expect(try await behindTheGrid("SELECT p FROM \(child)") == [[.int(1)]])
            } catch {
                await router.closeAll()
                _ = try? await behindTheGrid("DROP TABLE \(child)")
                throw error
            }
            await router.closeAll()
            try await behindTheGrid("DROP TABLE \(child)")
        }
    }

    /// NULL that was chosen wins over the column's default, and a cell nobody
    /// touched gets the default.
    func nullAndDefaultAreStoredApart() async throws {
        let grid = try await open(texts)
        for code in ["left", "null", "back"] {
            let row = grid.buffer.rowCount + grid.insertedRows.count
            grid.addInsertRow()
            grid.stageEdit(row: row, column: 0, text: code)
            if code != "left" { grid.stageNull(row: row, column: 3) }
            if code == "back" { grid.useDefault(row: row, column: 3) }
        }
        await grid.save(on: session)
        #expect(grid.applyError == nil)
        for (code, stored) in [("left", BerryValue.text("x")), ("null", .null), ("back", .text("x"))] {
            #expect(try await behindTheGrid("SELECT c FROM \(texts) WHERE code = '\(code)'") == [[stored]], "\(code)")
            #expect(grid.buffer.rows[try row(.text(code), in: grid)][3] == stored, "\(code)")
        }
    }

    /// The rows are read back inside the user's transaction, where the edits
    /// are visible, and it stays open for them to end.
    func anOpenTransactionStaysTheUsers() async throws {
        let transaction = TransactionController(session: session)
        #expect(await transaction.begin(session: session))
        let grid = try await open(texts)
        grid.stageEdit(row: try row(.text("a"), in: grid), column: 1, text: "first")
        await grid.save(on: session)
        #expect(grid.applyError == nil)
        #expect(grid.staging.savedRowsNote == nil)
        #expect(grid.buffer.rows[try row(.text("a"), in: grid)][2] == .text("FIRST"))
        #expect(SessionStateTracker.shared.state(for: session.id).hasOpenTransaction)

        #expect(await transaction.rollback(session: session))
        #expect(try await behindTheGrid("SELECT name FROM \(texts) WHERE code = 'a'") == [[.text("one")]])
    }
}

extension GridOnServer {
    // MARK: Another client in between

    /// The second of two sessions that edit the same row is told so. What the
    /// first one saved stays, and nothing of the second save does, not even
    /// the row that had no conflict.
    func aRowChangedElsewhereIsNotOverwritten() async throws {
        let grid = try await open(texts)
        grid.stageEdit(row: try row(.text("b"), in: grid), column: 1, text: "no conflict")
        grid.stageEdit(row: try row(.text("a"), in: grid), column: 1, text: "mine")
        try await behindTheGrid("UPDATE \(texts) SET name = 'theirs' WHERE code = 'a'")

        await grid.save(on: session)

        let message = try #require(grid.applyError)
        for part in ["code = a", "one", "theirs"] { #expect(message.contains(part), "\(message)") }
        #expect(!SessionStateTracker.shared.state(for: session.id).hasOpenTransaction)
        #expect(Set(try await behindTheGrid("SELECT code, name FROM \(texts)")) == [
            [.text("a"), .text("theirs")], [.text("b"), .text("two")], [.text("c"), .text("three")],
        ])
        #expect(grid.pendingCount == 2)
        #expect(grid.buffer.rows[try row(.text("a"), in: grid)][1] == .text("theirs"))

        // Reviewed again over what the grid shows now, it is saved.
        await grid.save(on: session)
        #expect(grid.applyError == nil)
        #expect(try await behindTheGrid("SELECT name FROM \(texts) WHERE code = 'a'") == [[.text("mine")]])
    }

    /// `ONE` equals `one` for a column that ignores case, and is another
    /// value all the same.
    func aChangeOfLetterCaseIsAChange() async throws {
        let grid = try await open(texts)
        grid.stageEdit(row: try row(.text("a"), in: grid), column: 1, text: "mine")
        try await behindTheGrid("UPDATE \(texts) SET name = 'ONE' WHERE code = 'a'")
        await grid.save(on: session)
        #expect(grid.applyError?.contains("ONE") == true)
        #expect(try await behindTheGrid("SELECT name FROM \(texts) WHERE code = 'a'") == [[.text("ONE")]])
    }

    func aRowDeletedElsewhereIsReported() async throws {
        let grid = try await open(texts)
        grid.stageEdit(row: try row(.text("a"), in: grid), column: 1, text: "mine")
        try await behindTheGrid("DELETE FROM \(texts) WHERE code IN ('a', 'b')")
        await grid.save(on: session)
        #expect(grid.staging.review?.error?.contains("code = a") == true)
        #expect(grid.pendingCount == 1)

        grid.staging.review = nil
        grid.stageDeleteRows([try row(.text("a"), in: grid), try row(.text("b"), in: grid)])
        await grid.save(on: session)
        #expect(grid.applyError == nil)
        #expect(grid.staging.savedRowsNote == L("Rows to delete that were already gone: \(2)."))
        #expect(try await behindTheGrid("SELECT code FROM \(texts)") == [[.text("c")]])
    }

    /// The other client had the same idea. On MySQL the UPDATE then changes
    /// nothing and the condition no longer holds.
    func theSameChangeMadeElsewhereIsNoConflict() async throws {
        let grid = try await open(texts)
        grid.stageEdit(row: try row(.text("a"), in: grid), column: 1, text: "same")
        try await behindTheGrid("UPDATE \(texts) SET name = 'same' WHERE code = 'a'")
        await grid.save(on: session)
        #expect(grid.applyError == nil)
        #expect(grid.pendingCount == 0)
    }

    /// The conflict undoes the save alone, not what the user did before it.
    func aConflictLeavesTheUsersTransactionOpen() async throws {
        let grid = try await open(texts)
        try await behindTheGrid("UPDATE \(texts) SET name = 'theirs' WHERE code = 'a'")
        let transaction = TransactionController(session: session)
        #expect(await transaction.begin(session: session))
        try await run("UPDATE \(texts) SET name = 'earlier' WHERE code = 'c'")
        grid.stageEdit(row: try row(.text("a"), in: grid), column: 1, text: "mine")

        await grid.save(on: session)

        #expect(grid.applyError?.contains("theirs") == true, "\(grid.applyError ?? "saved")")
        #expect(SessionStateTracker.shared.state(for: session.id).hasOpenTransaction)
        #expect(await transaction.commit(session: session))
        #expect(Set(try await behindTheGrid("SELECT code, name FROM \(texts)")) == [
            [.text("a"), .text("theirs")], [.text("b"), .text("two")], [.text("c"), .text("earlier")],
        ])
    }

    private func run(_ sql: String) async throws {
        for try await _ in QueryService.execute(sql, on: session) {}
    }

    /// The transaction read the row before it was changed, so under MySQL's
    /// REPEATABLE READ a plain read in it still finds the old value, which
    /// would look as if nobody had changed it.
    ///
    /// MariaDB refuses the UPDATE itself there, with error 1020, and rolls
    /// the whole transaction back: `innodb_snapshot_isolation` is on by
    /// default since 11.6.2
    /// (https://mariadb.com/kb/en/innodb-system-variables/#innodb_snapshot_isolation).
    /// The app cannot keep that transaction, only say that it is gone.
    func aRowReadInTheTransactionIsNotOverwritten() async throws {
        let transaction = TransactionController(session: session)
        #expect(await transaction.begin(session: session))
        let grid = try await open(texts)
        try await run("UPDATE \(texts) SET name = 'earlier' WHERE code = 'c'")
        grid.stageEdit(row: try row(.text("a"), in: grid), column: 1, text: "mine")
        try await behindTheGrid("UPDATE \(texts) SET name = 'theirs' WHERE code = 'a'")

        await grid.save(on: session)

        let endsTransaction = (try? await behindTheGrid("SELECT @@innodb_snapshot_isolation")) == [[.int(1)]]
        let message = try #require(grid.applyError)
        #expect(message.contains(endsTransaction ? "Record has changed since last read" : "theirs"), "\(message)")
        #expect(grid.pendingCount == 1)
        #expect(SessionStateTracker.shared.state(for: session.id).hasOpenTransaction == !endsTransaction)
        if !endsTransaction { #expect(await transaction.commit(session: session)) }
        #expect(Set(try await behindTheGrid("SELECT code, name FROM \(texts)")) == [
            [.text("a"), .text("theirs")], [.text("b"), .text("two")],
            [.text("c"), .text(endsTransaction ? "three" : "earlier")],
        ])
    }

    func theKeyChangesTogetherWithAnotherColumn() async throws {
        let grid = try await open(texts)
        let edited = try row(.text("a"), in: grid)
        grid.stageEdit(row: edited, column: 0, text: "z")
        grid.stageEdit(row: edited, column: 1, text: "last")
        await grid.save(on: session)
        #expect(grid.applyError == nil)
        #expect(grid.buffer.rows[edited] == [.text("z"), .text("last"), .text("LAST"), .text("x")])
        #expect(try await behindTheGrid("SELECT count(*) FROM \(texts) WHERE code = 'a'") == [[.int(0)]])
    }

    // MARK: Long values

    /// The cell viewer and the cell editor hand back the text they were
    /// given, so a cut one would replace the whole.
    func anEditedLongValueKeepsTheRest(type: String) async throws {
        let table = texts + "_l"
        let long = (0..<10_000).map { "Ấn 👩‍👩‍👧 \($0) " }.joined() + "; SET TEXTSIZE 10; SELECT 1"
        try await behindTheGrid("CREATE TABLE \(table) (id INT NOT NULL PRIMARY KEY, v \(type) NULL)")
        do {
            try await behindTheGrid("INSERT INTO \(table) VALUES (1, \(session.dialect.literal(.text(long))))")
            let grid = try await open(table)
            let copied = GridCopy.text(
                format: .json, buffer: grid.buffer, rowIndexes: [0], tableRef: grid.object.ref, dialect: session.dialect
            )
            let copiesWhole = copied?.contains(long) == true
            #expect(copiesWhole)
            let viewed = try #require(CellTarget.from(buffer: grid.buffer, row: 0, column: 1)?.value.displayString)
            #expect(viewed.utf8.count == long.utf8.count)

            grid.stageEdit(row: 0, column: 1, text: viewed + "!")
            await grid.save(on: session)
            #expect(grid.applyError == nil)
            for stored in [grid.buffer.rows[0][1], try await behindTheGrid("SELECT v FROM \(table)")[0][0]] {
                let isWhole = stored == .text(long + "!")
                #expect(isWhole, "\(stored.displayString?.utf8.count ?? 0) bytes of \(long.utf8.count + 1)")
            }
        } catch {
            _ = try? await behindTheGrid("DROP TABLE \(table)")
            throw error
        }
        try await behindTheGrid("DROP TABLE \(table)")
    }

    // MARK: Types

    /// Digits typed over NULL, typed into a new row and pasted: a text column
    /// keeps them as they are, a decimal one keeps all of them. `bits` is a
    /// column of single bits, which each engine takes in another form.
    func typedDigitsAreReadByTheColumnsType(bits: (type: String, typed: String, condition: String)) async throws {
        let table = texts + "_d"
        try await behindTheGrid("""
            CREATE TABLE \(table) (id INT NOT NULL PRIMARY KEY, code VARCHAR(20) NULL, amount DECIMAL(30,10) NULL,
            bits \(bits.type) NULL)
            """)
        do {
            try await behindTheGrid("INSERT INTO \(table) (id) VALUES (1)")
            let grid = try await open(table)
            grid.stageEdit(row: 0, column: 1, text: "00123")
            grid.stageEdit(row: 0, column: 2, text: "1234567890123456.7891")
            grid.stageEdit(row: 0, column: 3, text: bits.typed)
            grid.addInsertRow()
            for (column, text) in ["2", "1e5", "007.50", bits.typed].enumerated() {
                grid.stageEdit(row: 1, column: column, text: text)
            }
            grid.pasteRows("3\t007\t1.25\r\n")

            await grid.save(on: session)

            #expect(grid.applyError == nil)
            #expect(try await behindTheGrid("SELECT code FROM \(table) ORDER BY id")
                == [[.text("00123")], [.text("1e5")], [.text("007")]])
            for condition in [
                "id = 1 AND amount = 1234567890123456.7891 AND \(bits.condition)",
                "id = 2 AND amount = 7.5 AND \(bits.condition)", "id = 3 AND amount = 1.25",
            ] {
                #expect(try await behindTheGrid("SELECT id FROM \(table) WHERE \(condition)").count == 1, "\(condition)")
            }
        } catch {
            _ = try? await behindTheGrid("DROP TABLE \(table)")
            throw error
        }
        try await behindTheGrid("DROP TABLE \(table)")
    }

    /// A bit column takes the same value however it gets there: typed over a
    /// stored one, pasted and imported. The table is asked, not the grid.
    /// `values` holds a text and the SQL of what it stands for.
    func bitsKeepTheirValue(type: String, stored: String, values: [(text: String, sql: String)], refused: [String]) async throws {
        try await withTable("_b", "bits \(type) NULL") { table in
            for id in values.indices { try await behindTheGrid("INSERT INTO \(table) VALUES (\(id + 1), \(stored))") }
            let grid = try await open(table)
            for (index, value) in values.enumerated() {
                let row = try row(.int(Int64(index + 1)), in: grid)
                grid.stageEdit(row: row, column: 1, text: value.text)
                grid.pasteRows("\(index + 101)\t\(value.text)")
            }
            await grid.save(on: session)
            #expect(grid.applyError == nil)

            let catalogType = try #require(grid.staging.changeSet?.catalogType(of: "bits"))
            func importing(_ records: [CSVParser.Record]) async throws -> CSVImporter.Result {
                try await CSVImporter.import(
                    records: records, into: grid.object.ref,
                    mapping: [.init(csvIndex: 0, tableColumn: "id"), .init(csvIndex: 1, tableColumn: "bits", catalogType: catalogType)],
                    on: session
                )
            }
            let imported = try await importing(values.enumerated().map {
                CSVParser.Record(line: $0.offset + 2, fields: ["\($0.offset + 201)", $0.element.text])
            })
            #expect(imported.failure == nil)
            for (index, value) in values.enumerated() {
                let ids = [1, 101, 201].map { String($0 + index) }.joined(separator: ", ")
                let count = try await behindTheGrid("SELECT id FROM \(table) WHERE id IN (\(ids)) AND bits = \(value.sql)").count
                #expect(count == 3, "\(value.text)")
            }
            for text in refused {
                let result = try await importing([CSVParser.Record(line: 2, fields: ["999", text])])
                #expect(result.failure != nil, "\(text)")
            }
        }
    }

    /// What the CSV export writes is what an import puts back, down to the
    /// apostrophe the export adds against formulas, and an empty text next to
    /// a NULL.
    func anExportedTableIsImportedUnchanged(bits: (type: String, stored: String)) async throws {
        let columns = "note VARCHAR(50) NULL, amount DECIMAL(20,4) NULL, bits \(bits.type) NULL"
        let notes = ["+84 90 123", "-5 C", "@an", "'=1+1", "it's", "a\r\nb", "a\rb", "say \"hi\", ok", "00123", "1e5", " x", ""]
        try await withTable("_e", columns) { source in
            try await withTable("_i", columns) { target in
                try await behindTheGrid("INSERT INTO \(source) (id) VALUES (0)")
                for (index, note) in notes.enumerated() {
                    let text = session.dialect.literal(.text(note))
                    try await behindTheGrid("INSERT INTO \(source) VALUES (\(index + 1), \(text), -1.5000, \(bits.stored))")
                }
                let file = FileManager.default.temporaryDirectory.appendingPathComponent("\(source).csv")
                defer { try? FileManager.default.removeItem(at: file) }
                try await ExportEngine.export(
                    stream: session.connection.execute("SELECT * FROM \(source)"), to: file, format: .csv()
                )
                let grid = try await open(target)
                let model = ImportCSVModel(driver: session.config.driver)
                model.open(file)
                await model.reading?.value
                await model.choose(grid.object) { _ in await tableColumns(of: grid.object) }
                #expect(model.canImport)
                #expect(model.notes() == [])
                let result = try await CSVImporter.import(
                    records: try #require(model.rows), into: grid.object.ref, mapping: model.mapping, on: session
                )
                #expect(result == CSVImporter.Result(insertedRows: notes.count + 1, failure: nil))
                let stored = try await behindTheGrid("SELECT note FROM \(target) WHERE id > 0 ORDER BY id")
                #expect(stored == notes.map { [.text($0)] })
                let same = try await behindTheGrid("""
                    SELECT a.id FROM \(source) a JOIN \(target) b ON a.id = b.id AND a.amount = b.amount AND a.bits = b.bits
                    """)
                #expect(same.count == notes.count)
                #expect(try await behindTheGrid("SELECT id FROM \(target) WHERE note IS NULL AND amount IS NULL AND bits IS NULL").count == 1)
            }
        }
    }

    private func tableColumns(of table: SchemaObject) async -> [ColumnInfo] {
        (try? await SchemaCatalog(session: session).tableDetail(table.ref))?.columns ?? []
    }

    /// The letters are those of the file whatever its encoding, also the ones
    /// that Windows-1252 has where Latin 1 has none. An import that is stopped
    /// adds no row to them.
    func aFileOfAnyEncodingIsImported() async throws {
        let text = "José € “Zoë” Š™"
        let encodings: [(String.Encoding, mark: String, chosen: CSVFile.Encoding)] = [
            (.utf8, "", .utf8), (.utf8, "\u{FEFF}", .utf8), (.utf16LittleEndian, "\u{FEFF}", .utf8),
            (.utf16BigEndian, "\u{FEFF}", .utf8), (.windowsCP1252, "", .windows1252),
        ]
        try await withTable("_f", "note VARCHAR(50) NULL") { table in
            let grid = try await open(table)
            for (index, (encoding, mark, chosen)) in encodings.enumerated() {
                let file = FileManager.default.temporaryDirectory.appendingPathComponent("\(table)-\(index).csv")
                defer { try? FileManager.default.removeItem(at: file) }
                let data = try #require("\(mark)Id;Note\r\n\(index);\(text)\r\n".data(using: encoding))
                try data.write(to: file)
                let model = ImportCSVModel(driver: session.config.driver)
                model.open(file)
                model.choose(encoding: chosen)
                await model.reading?.value
                await model.choose(grid.object) { _ in await tableColumns(of: grid.object) }
                #expect(model.previewRows == [["\(index)", text]])
                let result = try await CSVImporter.import(
                    records: try #require(model.rows), into: grid.object.ref, mapping: model.mapping, on: session
                )
                #expect(result.failure == nil)
            }
            let stopped = Task { [session, ref = grid.object.ref] in
                try await CSVImporter.import(
                    records: (101...103).map { CSVParser.Record(line: $0, fields: ["\($0)"]) }, into: ref,
                    mapping: [.init(csvIndex: 0, tableColumn: "id")], batchSize: 1, on: session,
                    onProgress: { _ in withUnsafeCurrentTask { $0?.cancel() } }
                )
            }
            await #expect(throws: CancellationError.self) { try await stopped.value }
            #expect(try await behindTheGrid("SELECT note FROM \(table) ORDER BY id") == encodings.map { _ in [.text(text)] })
        }
    }

    /// A number is refused where it is typed, and a text with the server's
    /// error. Neither is cut nor stored as NULL.
    func aValueThatDoesNotFitIsRefused() async throws {
        try await withTable("_f", "n INT NULL, note VARCHAR(5) NULL") { table in
            try await behindTheGrid("INSERT INTO \(table) VALUES (1, 1, 'fits')")
            let grid = try await open(table)
            for (column, text) in [(1, "99999999999"), (2, "too long")] {
                grid.stageEdit(row: 0, column: column, text: text)
                if column == 1 {
                    #expect(grid.pendingCount == 0 && grid.editError != nil, "\(text)")
                } else {
                    await grid.save(on: session)
                    #expect(grid.applyError != nil, "\(text)")
                }
                grid.discard()

                var row = ["3", "3", "fits"]
                row[column] = text
                let result = try await CSVImporter.import(
                    records: [CSVParser.Record(line: 2, fields: ["2", "2", "fits"]), CSVParser.Record(line: 3, fields: row)],
                    into: TableRef(name: table),
                    mapping: ["id", "n", "note"].enumerated().map { .init(csvIndex: $0.offset, tableColumn: $0.element) },
                    batchSize: 1, on: session
                )
                #expect(result.insertedRows == 0, "\(text)")
                #expect(result.failure?.line == 3, "\(text)")
            }
            #expect(try await behindTheGrid("SELECT id, n, note FROM \(table)") == [[.int(1), .int(1), .text("fits")]])
        }
    }

    func languageOfTheGrid() async throws -> String? {
        try await Self.rows(session.connection.execute("SELECT @@LANGUAGE")).first?.first?.displayString
    }

    /// What is entered is stored as it reads, typed or pasted, in a session
    /// that reads dates its own way after `settings`. A copy of the row holds
    /// the same, an emptied value is NULL, and a refused text stages nothing.
    /// `misread` are texts of the first column, as SQL, that this session does
    /// store as something else, which shows that `settings` have an effect.
    /// - Parameter alias: the start of the statement that names a type.
    func whatIsEnteredIsStored(
        after settings: [String], alias: String?, misread: [(text: String, stored: String)]
    ) async throws {
        var columns: [(values: EnteredValues, text: String, sent: String)] = []
        for values in EnteredValues.on(session.config.driver) {
            for (text, sent) in values.sent.sorted(by: { $0.key < $1.key }) { columns.append((values, text, sent)) }
        }
        var definitions: [String] = [], names: [String] = []
        for (index, column) in columns.enumerated() {
            var type = column.values.definition
            if column.values.isAlias, let alias {
                type = "\(texts)_\(index)"
                try await behindTheGrid(alias.replacingOccurrences(of: "{name}", with: type) + column.values.definition)
                names.append(type)
            }
            definitions.append("c\(index) \(type) NULL")
        }
        try await withTable("_o", definitions.joined(separator: ", ")) { table in
            for sql in settings { _ = try await Self.rows(session.connection.execute(sql)) }
            for (index, value) in misread.enumerated() {
                _ = try await Self.rows(session.connection.execute("INSERT INTO \(table) (id, c0) VALUES (\(index + 10), \(value.text))"))
                let found = try await behindTheGrid("SELECT id FROM \(table) WHERE id = \(index + 10) AND c0 \(value.stored)")
                #expect(found == [[.int(Int64(index + 10))]], "\(value.text)")
            }
            try await behindTheGrid("DELETE FROM \(table)")
            try await behindTheGrid("INSERT INTO \(table) (id) VALUES (1)")
            let grid = try await open(table)
            for (index, column) in columns.enumerated() {
                for text in column.values.refused {
                    grid.stageEdit(row: 0, column: index + 1, text: text)
                    #expect(grid.editError != nil && grid.displayValue(row: 0, column: index + 1) == nil, "\(column.values): \(text)")
                }
                grid.stageEdit(row: 0, column: index + 1, text: column.text)
                #expect(grid.editError == nil, "\(column.values): \(column.text)")
            }
            grid.pasteRows("2\t" + columns.map { $0.text }.joined(separator: "\t"))
            #expect(grid.editError == nil)
            await grid.save(on: session)
            #expect(grid.applyError == nil)

            // A value the driver does not read is only named.
            var copy = grid.buffer.rows[0].map { $0.isShownShortened ? BerryValue.null : $0 }
            copy[0] = .int(3)
            grid.pasteRows(ClipboardFormatter.csv(columns: grid.buffer.columns, rows: [copy]), removingFormulaProtection: true)
            #expect(grid.editError == nil)
            await grid.save(on: session)
            #expect(grid.applyError == nil)
            for (index, column) in columns.enumerated() {
                let stored = column.values.stored[column.text] ?? "'\(column.sent)'"
                let rows = try await behindTheGrid("SELECT id FROM \(table) WHERE c\(index) = \(stored) ORDER BY id")
                let expected: [[BerryValue]] = (copy[index + 1].isNull ? [1, 2] : [1, 2, 3]).map { [.int($0)] }
                #expect(rows == expected, "\(column.values): \(column.text), \(copy[index + 1])")
            }

            for index in columns.indices { grid.stageEdit(row: 0, column: index + 1, text: "") }
            await grid.save(on: session)
            #expect(grid.applyError == nil)
            let isEmpty = columns.indices.map { "c\($0) IS NULL" }.joined(separator: " AND ")
            #expect(try await behindTheGrid("SELECT id FROM \(table) WHERE \(isEmpty)") == [[.int(1)]])
        }
        for name in names { try await behindTheGrid("DROP TYPE \(name)") }
    }

    /// The labels of an enumerated type as they are, however the catalog
    /// writes them.
    func theLabelsOfAnEnumAreOffered(_ type: String, _ labels: [String], hexadecimal: [String]) async throws {
        try await withTable("_m", "v \(type) NULL") { table in
            for id in labels.indices { try await behindTheGrid("INSERT INTO \(table) (id) VALUES (\(id))") }
            let grid = try await open(table)
            #expect(grid.staging.input(of: grid.buffer.columns[1])?.input == .choice(labels))
            for (id, label) in labels.enumerated() { grid.stageEdit(row: try row(.int(Int64(id)), in: grid), column: 1, text: label) }
            await grid.save(on: session)
            #expect(grid.applyError == nil)
            #expect(try await behindTheGrid("SELECT HEX(v) FROM \(table) ORDER BY id") == hexadecimal.map { [.text($0)] })
        }
    }

    /// `reader` may read the table and not add to it.
    func anImportWithoutPermissionSaysWhatTheServerSays(as reader: String, setUp: [String], cleanUp: [String]) async throws {
        try await withTable("_p", "note VARCHAR(50) NULL") { table in
            func filled(_ sql: String) -> String {
                sql.replacingOccurrences(of: "{table}", with: table).replacingOccurrences(of: "{user}", with: reader)
            }
            let manager = ConnectionManager()
            var failure: (any Error)?
            do {
                for sql in setUp { try await behindTheGrid(filled(sql)) }
                let config = session.config
                let session = try await manager.open(ConnectionConfig(
                    driver: config.driver, name: reader, host: config.host, port: config.port,
                    username: reader, password: config.password, database: config.database
                ))
                let result = try await CSVImporter.import(
                    records: [CSVParser.Record(line: 2, fields: ["1", "x"])], into: TableRef(name: table),
                    mapping: [.init(csvIndex: 0, tableColumn: "id"), .init(csvIndex: 1, tableColumn: "note")], on: session
                )
                #expect(result.insertedRows == 0)
                #expect(result.failure?.message.contains("denied") == true, "\(result.failure?.message ?? "")")
                await manager.close(session.id)
                #expect(try await behindTheGrid("SELECT id FROM \(table)").isEmpty)
            } catch {
                failure = error
            }
            for sql in cleanUp { _ = try? await behindTheGrid(filled(sql)) }
            if let failure { throw failure }
        }
    }

    /// `reader` has rights on the table alone, and the account of the grid on
    /// all of them.
    func whatAnAccountMayNotSeeIsSaid(as reader: String) async throws {
        #expect(await SchemaCatalog(session: session).undoFacts(of: TableRef(name: texts))?.limits.mayOmitEffects == false)
        try await behindTheGrid("CREATE USER '\(reader)'@'%' IDENTIFIED BY '\(session.config.password ?? "")'")
        let manager = ConnectionManager()
        var failure: (any Error)?
        do {
            try await behindTheGrid("GRANT SELECT, INSERT, UPDATE, DELETE ON \(texts) TO '\(reader)'@'%'")
            let config = session.config
            let limited = try await manager.open(ConnectionConfig(
                driver: config.driver, name: reader, host: config.host, port: config.port,
                username: reader, password: config.password, database: config.database
            ))
            let facts = await SchemaCatalog(session: limited).undoFacts(of: TableRef(name: texts))
            await manager.close(limited.id)
            #expect(facts?.limits.mayOmitEffects == true)
        } catch {
            failure = error
        }
        try await behindTheGrid("DROP USER '\(reader)'@'%'")
        if let failure { throw failure }
    }

    /// A table `(id, …)` of its own, dropped however `body` ends.
    private func withTable(_ suffix: String, _ columns: String, _ body: (String) async throws -> Void) async throws {
        let table = texts + suffix
        try await behindTheGrid("CREATE TABLE \(table) (id INT NOT NULL PRIMARY KEY, \(columns))")
        do {
            try await body(table)
        } catch {
            _ = try? await behindTheGrid("DROP TABLE \(table)")
            throw error
        }
        try await behindTheGrid("DROP TABLE \(table)")
    }

    /// A column that is edited while nobody else touches it.
    struct TypedColumn {
        let type: String
        /// The stored value, as SQL.
        let stored: String
        let typed: String
        /// Whether the WHERE compares it with what was read; nil when the
        /// servers of the family differ.
        let isCompared: Bool?

        init(_ type: String, _ stored: String, _ typed: String, compared: Bool? = true) {
            self.type = type
            self.stored = stored
            self.typed = typed
            isCompared = compared
        }
    }

    /// However the driver shows a value, rounded, shortened or padded, saving
    /// over it is no conflict. Each column is edited twice, the second time
    /// over the value that was read back.
    func noTypeGivesAFalseConflict(_ columns: [TypedColumn]) async throws {
        let table = texts + "_t"
        let definitions = columns.enumerated().map { "c\($0.offset) \($0.element.type) NULL" }.joined(separator: ", ")
        try await behindTheGrid("CREATE TABLE \(table) (id INT NOT NULL PRIMARY KEY, \(definitions))")
        do {
            try await behindTheGrid("INSERT INTO \(table) VALUES (1, \(columns.map(\.stored).joined(separator: ", ")))")
            let grid = try await open(table)
            for (index, column) in columns.enumerated() {
                for pass in 1...2 {
                    let shown = (grid.buffer.rows[0][index + 1].displayString ?? "NULL").prefix(60)
                    if pass == 1 { grid.stageEdit(row: 0, column: index + 1, text: column.typed) }
                    if pass == 2 { grid.stageNull(row: 0, column: index + 1) }
                    #expect(grid.pendingCount == 1, "\(column.type): \(grid.editError ?? "")")
                    if pass == 1, let isCompared = column.isCompared {
                        let uncompared = grid.staging.combinedChangeSet()?.uncomparedColumns(dialect: session.dialect)
                        #expect(uncompared == (isCompared ? [:] : [0: ["c\(index)"]]), "\(column.type): \(shown)")
                    }
                    await grid.save(on: session)
                    #expect(grid.applyError == nil, "\(column.type), pass \(pass): \(shown)")
                    grid.staging.review = nil
                    grid.staging.discard()
                }
            }
            #expect(grid.buffer.rows == [[.int(1)] + columns.map { _ in .null }])
        } catch {
            _ = try? await behindTheGrid("DROP TABLE \(table)")
            throw error
        }
        try await behindTheGrid("DROP TABLE \(table)")
    }
}

@MainActor
@Suite("Grid save on Postgres", .serialized, .enabled(if: !TestServer.postgresFamily.isEmpty))
struct GridSavePostgresTests {
    private let spelling = GridOnServer.Spelling(
        driver: PostgresDriver.self, upperName: "VARCHAR(50) GENERATED ALWAYS AS (upper(name)) STORED",
        generatedKey: "SERIAL PRIMARY KEY"
    )

    @Test(arguments: TestServer.postgresFamily)
    func savedRowsAreReadBack(server: TestServer) async throws {
        try await GridOnServer.with(spelling, server) { try await $0.savedRowsAreReadBack() }
    }

    @Test(arguments: TestServer.postgresFamily)
    func aRowTheServerNumberedIsReadBack(server: TestServer) async throws {
        try await GridOnServer.with(spelling, server) { try await $0.aRowTheServerNumberedIsReadBack() }
    }

    @Test(arguments: TestServer.postgresFamily)
    func aSaveIsUndone(server: TestServer) async throws {
        try await GridOnServer.with(spelling, server) { try await $0.aSaveIsUndone() }
    }

    @Test(arguments: TestServer.postgresFamily)
    func everyValueComesBack(server: TestServer) async throws {
        try await GridOnServer.with(spelling, server) {
            try await $0.everyValueComesBack([
                ("numeric", "1.50", "2", "{c}::text"), ("real", "0.1", "5", "{c}::text"),
                ("double precision", "'NaN'", "5", "{c}::text"), ("double precision", "'-Infinity'", "5", "{c}::text"),
                ("json", #"'{"b": 1, "a":  2}'"#, "{}", "{c}::text"), ("text", "'e' || chr(769)", "x", "encode(convert_to({c}, 'UTF8'), 'hex')"),
                ("timestamptz", "'2037-12-31 23:59:59.999999+00'", "2024-03-01", "{c}::text"),
                ("timestamp", "'9999-12-31 23:59:59.999999'", "2024-03-01", "{c}::text"), ("date", "'infinity'", "2024-03-01", "{c}::text"),
            ])
        }
    }

    @Test(arguments: TestServer.postgresFamily)
    func whatADeleteTookWithItIsNamed(server: TestServer) async throws {
        try await GridOnServer.with(spelling, server) {
            try await $0.whatADeleteTookWithItIsNamed(trigger: [
                "CREATE FUNCTION {t}_f() RETURNS trigger LANGUAGE plpgsql AS 'BEGIN RETURN OLD; END'",
                "CREATE TRIGGER {t}_gone AFTER DELETE ON {t} FOR EACH ROW EXECUTE FUNCTION {t}_f()",
            ], cleanUp: ["DROP FUNCTION {t}_f() CASCADE"])
        }
    }

    @Test(arguments: TestServer.postgresFamily)
    func aHiddenRowThatFollowsIsNotRisked(server: TestServer) async throws {
        try await GridOnServer.with(spelling, server) {
            try await $0.aHiddenRowThatFollowsIsNotRisked(hide: [
                "CREATE ROLE {c}_role", "GRANT SELECT, INSERT, UPDATE, DELETE ON {t}, {c} TO {c}_role",
                "ALTER TABLE {c} ENABLE ROW LEVEL SECURITY",
            ], signIn: "SET ROLE {c}_role", cleanUp: ["DROP OWNED BY {c}_role", "DROP ROLE {c}_role"])
        }
    }

    @Test(arguments: TestServer.postgresFamily)
    func aRowThatRefersMeanwhileStopsTheUndo(server: TestServer) async throws {
        try await GridOnServer.with(spelling, server) { try await $0.aRowThatRefersMeanwhileStopsTheUndo() }
    }

    @Test(arguments: TestServer.postgresFamily)
    func anEditPassesRowsThatReferToIt(server: TestServer) async throws {
        try await GridOnServer.with(spelling, server) { try await $0.anEditPassesRowsThatReferToIt(limit: "SET lock_timeout = '2s'") }
    }

    @Test(arguments: TestServer.postgresFamily)
    func whatRunsBesideADeleteIsNamed(server: TestServer) async throws {
        try await GridOnServer.with(spelling, server) { try await $0.whatRunsBesideADeleteIsNamed() }
    }

    @Test(arguments: TestServer.postgresFamily)
    func aTableThatMayNotBeReadIsNamed(server: TestServer) async throws {
        try await GridOnServer.with(spelling, server) { try await $0.aTableThatMayNotBeReadIsNamed() }
    }

    @Test(arguments: TestServer.postgresFamily)
    func aRowOfAnInheritingTableStaysDeleted(server: TestServer) async throws {
        try await GridOnServer.with(spelling, server) { try await $0.aRowOfAnInheritingTableStaysDeleted() }
    }

    @Test(arguments: TestServer.postgresFamily)
    func aForeignKeyToAPartitionCounts(server: TestServer) async throws {
        try await GridOnServer.with(spelling, server) { try await $0.aForeignKeyToAPartitionCounts() }
    }

    @Test(arguments: TestServer.postgresFamily)
    func aReferencedRowIsFound(server: TestServer) async throws {
        try await GridOnServer.with(spelling, server) { try await $0.aReferencedRowIsFound() }
    }

    @Test(arguments: TestServer.postgresFamily)
    func nullAndDefaultAreStoredApart(server: TestServer) async throws {
        try await GridOnServer.with(spelling, server) { try await $0.nullAndDefaultAreStoredApart() }
    }

    @Test(arguments: TestServer.postgresFamily)
    func anOpenTransactionStaysTheUsers(server: TestServer) async throws {
        try await GridOnServer.with(spelling, server) { try await $0.anOpenTransactionStaysTheUsers() }
    }

    @Test(arguments: TestServer.postgresFamily)
    func aRowChangedElsewhereIsNotOverwritten(server: TestServer) async throws {
        try await GridOnServer.with(spelling, server) { try await $0.aRowChangedElsewhereIsNotOverwritten() }
    }

    @Test(arguments: TestServer.postgresFamily)
    func aChangeOfLetterCaseIsAChange(server: TestServer) async throws {
        try await GridOnServer.with(spelling, server) { try await $0.aChangeOfLetterCaseIsAChange() }
    }

    @Test(arguments: TestServer.postgresFamily)
    func aRowDeletedElsewhereIsReported(server: TestServer) async throws {
        try await GridOnServer.with(spelling, server) { try await $0.aRowDeletedElsewhereIsReported() }
    }

    @Test(arguments: TestServer.postgresFamily)
    func theSameChangeMadeElsewhereIsNoConflict(server: TestServer) async throws {
        try await GridOnServer.with(spelling, server) { try await $0.theSameChangeMadeElsewhereIsNoConflict() }
    }

    @Test(arguments: TestServer.postgresFamily)
    func aConflictLeavesTheUsersTransactionOpen(server: TestServer) async throws {
        try await GridOnServer.with(spelling, server) { try await $0.aConflictLeavesTheUsersTransactionOpen() }
    }

    @Test(arguments: TestServer.postgresFamily)
    func aRowReadInTheTransactionIsNotOverwritten(server: TestServer) async throws {
        try await GridOnServer.with(spelling, server) { try await $0.aRowReadInTheTransactionIsNotOverwritten() }
    }

    @Test(arguments: TestServer.postgresFamily)
    func theKeyChangesTogetherWithAnotherColumn(server: TestServer) async throws {
        try await GridOnServer.with(spelling, server) { try await $0.theKeyChangesTogetherWithAnotherColumn() }
    }

    @Test(arguments: TestServer.postgresFamily)
    func typedDigitsAreReadByTheColumnsType(server: TestServer) async throws {
        try await GridOnServer.with(spelling, server) {
            try await $0.typedDigitsAreReadByTheColumnsType(bits: ("BIT(4)", "0101", "bits = B'0101'"))
        }
    }

    @Test(arguments: TestServer.postgresFamily)
    func bitsKeepTheirValue(server: TestServer) async throws {
        try await GridOnServer.with(spelling, server) {
            try await $0.bitsKeepTheirValue(
                type: "BIT(4)", stored: "B'1111'", values: [("1010", "B'1010'"), ("0101", "B'0101'")], refused: ["2222", "x"]
            )
        }
    }

    @Test(arguments: TestServer.postgresFamily)
    func aFileOfAnyEncodingIsImported(server: TestServer) async throws {
        try await GridOnServer.with(spelling, server) { try await $0.aFileOfAnyEncodingIsImported() }
    }

    @Test(arguments: TestServer.postgresFamily)
    func aValueThatDoesNotFitIsRefused(server: TestServer) async throws {
        try await GridOnServer.with(spelling, server) { try await $0.aValueThatDoesNotFitIsRefused() }
    }

    @Test(arguments: TestServer.postgresFamily)
    func anImportWithoutPermissionSaysWhatTheServerSays(server: TestServer) async throws {
        try await GridOnServer.with(spelling, server) {
            try await $0.anImportWithoutPermissionSaysWhatTheServerSays(
                as: "berry_reader_\(UUID().uuidString.prefix(8).lowercased())",
                setUp: [
                    "CREATE ROLE {user} LOGIN PASSWORD '\(server.password)'", "GRANT SELECT ON {table} TO {user}",
                ],
                cleanUp: ["DROP OWNED BY {user}", "DROP ROLE {user}"]
            )
        }
    }

    @Test(arguments: TestServer.postgresFamily)
    func anExportedTableIsImportedUnchanged(server: TestServer) async throws {
        try await GridOnServer.with(spelling, server) {
            try await $0.anExportedTableIsImportedUnchanged(bits: ("BIT(4)", "B'0101'"))
        }
    }

    @Test(arguments: TestServer.postgresFamily)
    func whatIsEnteredIsStored(server: TestServer) async throws {
        try await GridOnServer.with(spelling, server) {
            try await $0.whatIsEnteredIsStored(
                after: ["SET datestyle = 'SQL, DMY'", "SET timezone = 'Asia/Ho_Chi_Minh'"], alias: "CREATE DOMAIN {name} AS ",
                misread: [("'2024-03-04 10:00'", "= '2024-03-04 03:00+00'"), ("'03/04/2024'", "= '2024-04-02 17:00+00'")]
            )
        }
    }

    @Test(arguments: TestServer.postgresFamily)
    func noTypeGivesAFalseConflict(server: TestServer) async throws {
        let columns: [GridOnServer.TypedColumn] = [
            .init("integer", "5", "6"), .init("bigint", "9007199254740993", "1"),
            .init("numeric(10,2)", "1.5", "1.2"), .init("numeric", "12345678901234567890123456789012345678901234567.125", "2"),
            .init("numeric", "'NaN'", "1"), .init("numeric", "0.000012", "1"), .init("numeric", "1e20", "1"),
            .init("real", "0.1", "0.2", compared: false), .init("double precision", "0.1", "0.2", compared: false),
            .init("text", "'it''s Ấn'", "x"), .init("text", "''", "x"), .init("varchar(20)", "'a  '", "x"),
            .init("char(5)", "'ab'", "cd"), .init("boolean", "true", "false"),
            .init("uuid", "'a0eebc99-9c0b-4ef8-bb6d-6bb9bd380a11'", "a0eebc99-9c0b-4ef8-bb6d-6bb9bd380a12"),
            .init("date", "'2024-02-29'", "2024-03-01"), .init("date", "'infinity'", "2024-03-01"),
            .init("timestamp", "'2024-03-10 23:30:00.123457'", "2024-03-01"),
            .init("timestamptz", "'1901-12-31 23:59:59.999999+00'", "2024-03-01", compared: false),
            .init("timestamptz", "'2037-12-31 23:59:59.999999+00'", "2024-03-01"),
            .init("timestamp", "'infinity'", "2024-03-01"),
            .init("timestamp", "'9999-12-31 23:59:59.999999'", "2024-03-01"),
            .init("json", #"'{"b": 1, "a":  2}'"#, "{}", compared: false),
            .init("jsonb", #"'{"b": 1.50, "a":  2}'"#, "{}"),
            .init("bytea", "'\\x00ff'", "0x78", compared: false), .init("time", "'10:00:00.5'", "11:00"),
            .init("integer[]", "'{1,2}'", "{3}", compared: false),
        ]
        try await GridOnServer.with(spelling, server) { try await $0.noTypeGivesAFalseConflict(columns) }
    }
}

@MainActor
@Suite("Grid save on MySQL", .serialized, .enabled(if: !TestServer.mysqlFamily.isEmpty))
struct GridSaveMySQLTests {
    private let spelling = GridOnServer.Spelling(
        driver: MySQLDriver.self, upperName: "VARCHAR(50) GENERATED ALWAYS AS (UPPER(name)) STORED",
        generatedKey: "INT AUTO_INCREMENT PRIMARY KEY"
    )

    @Test(arguments: TestServer.mysqlFamily)
    func savedRowsAreReadBack(server: TestServer) async throws {
        try await GridOnServer.with(spelling, server) { try await $0.savedRowsAreReadBack() }
    }

    @Test(arguments: TestServer.mysqlFamily)
    func aRowTheServerNumberedIsReadBack(server: TestServer) async throws {
        try await GridOnServer.with(spelling, server) { try await $0.aRowTheServerNumberedIsReadBack() }
    }

    @Test(arguments: TestServer.mysqlFamily)
    func aSaveIsUndone(server: TestServer) async throws {
        try await GridOnServer.with(spelling, server) { try await $0.aSaveIsUndone() }
    }

    @Test(arguments: TestServer.mysqlFamily)
    func everyValueComesBack(server: TestServer) async throws {
        try await GridOnServer.with(spelling, server) {
            try await $0.everyValueComesBack([
                ("FLOAT", "0.1", "5", "{c}"), ("DOUBLE", "0.30000000000000004", "5", "{c}"), ("DECIMAL(20,10)", "1.5", "2", "{c}"),
                ("BIT(12)", "261", "1", "HEX({c})"), ("VARCHAR(20) CHARACTER SET utf8mb4", "CONVERT(X'65CC81' USING utf8mb4)", "x", "HEX({c})"),
                ("DATETIME(6)", "'2024-03-10 23:30:00.123457'", "2024-03-01", "CAST({c} AS CHAR)"),
                ("TIME(6)", "'-12:30:00.000001'", "11:00", "CAST({c} AS CHAR)"),
            ])
        }
    }

    @Test(arguments: TestServer.mysqlFamily)
    func whatADeleteTookWithItIsNamed(server: TestServer) async throws {
        try await GridOnServer.with(spelling, server) {
            try await $0.whatADeleteTookWithItIsNamed(trigger: ["CREATE TRIGGER {t}_gone AFTER DELETE ON {t} FOR EACH ROW SET @berry_gone = 1"])
        }
    }

    @Test(arguments: TestServer.mysqlFamily)
    func anHourThatCameTwiceIsNotPutBack(server: TestServer) async throws {
        try await GridOnServer.with(spelling, server) { try await $0.anHourThatCameTwiceIsNotPutBack() }
    }

    @Test(arguments: TestServer.mysqlFamily)
    func aTimeIsPutBackOnlyInItsTimeZone(server: TestServer) async throws {
        try await GridOnServer.with(spelling, server) { try await $0.aTimeIsPutBackOnlyInItsTimeZone() }
    }

    @Test(arguments: TestServer.mysqlFamily)
    func aSavedRowBringsItsTimeZone(server: TestServer) async throws {
        try await GridOnServer.with(spelling, server) { try await $0.aSavedRowBringsItsTimeZone() }
    }

    @Test(arguments: TestServer.mysqlFamily)
    func aTimeTheServerSetsIsNamed(server: TestServer) async throws {
        try await GridOnServer.with(spelling, server) { try await $0.aTimeTheServerSetsIsNamed() }
    }

    @Test(arguments: TestServer.mysqlFamily, ["MyISAM", "MEMORY"])
    func anEngineWithoutTransactionsIsNotUndone(server: TestServer, engine: String) async throws {
        try await GridOnServer.with(spelling, server) { try await $0.anEngineWithoutTransactionsIsNotUndone(engine) }
    }

    @Test(arguments: TestServer.mysqlFamily)
    func whatAnAccountMayNotSeeIsSaid(server: TestServer) async throws {
        try await GridOnServer.with(spelling, server) {
            try await $0.whatAnAccountMayNotSeeIsSaid(as: "berry_reader_\(UUID().uuidString.prefix(8).lowercased())")
        }
    }

    @Test(arguments: TestServer.mysqlFamily)
    func anInvisibleColumnCounts(server: TestServer) async throws {
        try await GridOnServer.with(spelling, server) { try await $0.aColumnThatIsNotShownCounts("INT INVISIBLE DEFAULT 0") }
    }

    @Test(arguments: TestServer.mysqlFamily)
    func aRowThatRefersMeanwhileStopsTheUndo(server: TestServer) async throws {
        try await GridOnServer.with(spelling, server) { try await $0.aRowThatRefersMeanwhileStopsTheUndo() }
    }

    @Test(arguments: TestServer.mysqlFamily)
    func aReferencedRowIsFound(server: TestServer) async throws {
        try await GridOnServer.with(spelling, server) { try await $0.aReferencedRowIsFound() }
    }

    @Test(arguments: TestServer.mysqlFamily)
    func nullAndDefaultAreStoredApart(server: TestServer) async throws {
        try await GridOnServer.with(spelling, server) { try await $0.nullAndDefaultAreStoredApart() }
    }

    @Test(arguments: TestServer.mysqlFamily)
    func anOpenTransactionStaysTheUsers(server: TestServer) async throws {
        try await GridOnServer.with(spelling, server) { try await $0.anOpenTransactionStaysTheUsers() }
    }

    @Test(arguments: TestServer.mysqlFamily)
    func aRowChangedElsewhereIsNotOverwritten(server: TestServer) async throws {
        try await GridOnServer.with(spelling, server) { try await $0.aRowChangedElsewhereIsNotOverwritten() }
    }

    @Test(arguments: TestServer.mysqlFamily)
    func aChangeOfLetterCaseIsAChange(server: TestServer) async throws {
        try await GridOnServer.with(spelling, server) { try await $0.aChangeOfLetterCaseIsAChange() }
    }

    @Test(arguments: TestServer.mysqlFamily)
    func aRowDeletedElsewhereIsReported(server: TestServer) async throws {
        try await GridOnServer.with(spelling, server) { try await $0.aRowDeletedElsewhereIsReported() }
    }

    @Test(arguments: TestServer.mysqlFamily)
    func theSameChangeMadeElsewhereIsNoConflict(server: TestServer) async throws {
        try await GridOnServer.with(spelling, server) { try await $0.theSameChangeMadeElsewhereIsNoConflict() }
    }

    @Test(arguments: TestServer.mysqlFamily)
    func aConflictLeavesTheUsersTransactionOpen(server: TestServer) async throws {
        try await GridOnServer.with(spelling, server) { try await $0.aConflictLeavesTheUsersTransactionOpen() }
    }

    @Test(arguments: TestServer.mysqlFamily)
    func aRowReadInTheTransactionIsNotOverwritten(server: TestServer) async throws {
        try await GridOnServer.with(spelling, server) { try await $0.aRowReadInTheTransactionIsNotOverwritten() }
    }

    @Test(arguments: TestServer.mysqlFamily)
    func theKeyChangesTogetherWithAnotherColumn(server: TestServer) async throws {
        try await GridOnServer.with(spelling, server) { try await $0.theKeyChangesTogetherWithAnotherColumn() }
    }

    @Test(arguments: TestServer.mysqlFamily)
    func typedDigitsAreReadByTheColumnsType(server: TestServer) async throws {
        try await GridOnServer.with(spelling, server) {
            try await $0.typedDigitsAreReadByTheColumnsType(bits: ("BIT(8)", "5", "bits = 5"))
        }
    }

    @Test(arguments: TestServer.mysqlFamily)
    func bitsKeepTheirValue(server: TestServer) async throws {
        try await GridOnServer.with(spelling, server) {
            try await $0.bitsKeepTheirValue(
                type: "BIT(12)", stored: "5", values: [("6", "6"), ("53", "53"), ("0", "0"), ("300", "300"), ("0x0105", "261")], refused: ["x", "true"]
            )
        }
    }

    @Test(arguments: TestServer.mysqlFamily)
    func aFileOfAnyEncodingIsImported(server: TestServer) async throws {
        try await GridOnServer.with(spelling, server) { try await $0.aFileOfAnyEncodingIsImported() }
    }

    @Test(arguments: TestServer.mysqlFamily)
    func aValueThatDoesNotFitIsRefused(server: TestServer) async throws {
        try await GridOnServer.with(spelling, server) { try await $0.aValueThatDoesNotFitIsRefused() }
    }

    @Test(arguments: TestServer.mysqlFamily)
    func anImportWithoutPermissionSaysWhatTheServerSays(server: TestServer) async throws {
        try await GridOnServer.with(spelling, server) {
            try await $0.anImportWithoutPermissionSaysWhatTheServerSays(
                as: "berry_reader_\(UUID().uuidString.prefix(8).lowercased())",
                setUp: [
                    "CREATE USER '{user}'@'%' IDENTIFIED BY '\(server.password)'", "GRANT SELECT ON {table} TO '{user}'@'%'",
                ],
                cleanUp: ["DROP USER '{user}'@'%'"]
            )
        }
    }

    @Test(arguments: TestServer.mysqlFamily)
    func anExportedTableIsImportedUnchanged(server: TestServer) async throws {
        try await GridOnServer.with(spelling, server) {
            try await $0.anExportedTableIsImportedUnchanged(bits: ("BIT(12)", "261"))
        }
    }

    /// Without strict mode the server stores something for every text.
    @Test(arguments: TestServer.mysqlFamily)
    func whatIsEnteredIsStored(server: TestServer) async throws {
        try await GridOnServer.with(spelling, server) {
            try await $0.behindTheGrid("SET time_zone = '+00:00'")
            try await $0.whatIsEnteredIsStored(
                after: ["SET SESSION sql_mode = ''", "SET time_zone = '+07:00'"], alias: nil,
                // A zero date, which only a sum compares with in every mode.
                misread: [("''", "+ 0 = 0"), ("'2024-02-30'", "+ 0 = 0"), ("'24-03-04'", "= '2024-03-04'")]
            )
        }
    }

    @Test(arguments: TestServer.mysqlFamily)
    func theLabelsOfAnEnumAreOffered(server: TestServer) async throws {
        try await GridOnServer.with(spelling, server) {
            try await $0.theLabelsOfAnEnumAreOffered(
                #"ENUM('a\\b','x\ny','r\r','it''s','')"#, [#"a\b"#, "x\ny", "r\r", "it's", ""],
                hexadecimal: ["615C62", "780A79", "720D", "69742773", ""]
            )
        }
    }

    @Test(arguments: TestServer.mysqlFamily)
    func noTypeGivesAFalseConflict(server: TestServer) async throws {
        let columns: [GridOnServer.TypedColumn] = [
            .init("INT UNSIGNED", "5", "6"), .init("BIGINT", "9007199254740993", "1"),
            .init("BIGINT UNSIGNED", "18446744073709551615", "1", compared: false),
            .init("DECIMAL(10,2)", "1.5", "1.2"), .init("DECIMAL(65,30)", "1.123456789012345678901234567890", "2"),
            .init("FLOAT", "0.1", "0.2", compared: false), .init("DOUBLE", "0.1", "0.2", compared: false),
            .init("VARCHAR(20)", "'Abc Ấn'", "x"), .init("VARCHAR(20)", "'a  '", "x"), .init("VARCHAR(20)", "''", "x"),
            .init("VARCHAR(20)", "X'615C62'", "x"), .init("CHAR(5)", "'ab'", "cd"),
            .init("VARCHAR(20) CHARACTER SET latin1", "'é'", "x"), .init("TEXT", "'long'", "x"),
            .init("VARCHAR(20) CHARACTER SET utf8mb4 COLLATE utf8mb4_bin", "'Abc'", "x"),
            .init("ENUM('a','b')", "'a'", "b"), .init("SET('a','b')", "'a,b'", "b"),
            .init("DATE", "'2024-02-29'", "2024-03-01"), .init("DATETIME", "'2024-03-10 23:30:00'", "2024-03-01"),
            .init("DATETIME(6)", "'2024-03-10 23:30:00.123457'", "2024-03-01"),
            .init("DATETIME(6)", "'9999-12-31 23:59:59.999999'", "2024-03-01", compared: false),
            .init("TIMESTAMP(6)", "'2024-03-10 23:30:00.123457'", "2024-03-01"),
            // MariaDB's catalog calls it `longtext`, which it is there.
            .init("JSON", #"'{"b": 1, "a":  2}'"#, "{}", compared: nil), .init("BLOB", "X'00FF'", "0x78", compared: false),
            .init("YEAR", "2024", "2025", compared: false), .init("TIME(3)", "'10:00:00.5'", "11:00", compared: false),
        ]
        try await GridOnServer.with(spelling, server) { try await $0.noTypeGivesAFalseConflict(columns) }
    }
}

/// `.serialized`: FreeTDS DB-Library's error and message handlers are
/// process-global C function pointers.
@MainActor
@Suite("Grid save on SQL Server", .serialized, .enabled(if: !TestServer.sqlServerFamily.isEmpty))
struct GridSaveSQLServerTests {
    private let spelling = GridOnServer.Spelling(
        driver: SQLServerDriver.self, upperName: "AS UPPER(name)", generatedKey: "INT IDENTITY PRIMARY KEY"
    )

    @Test(arguments: TestServer.sqlServerFamily)
    func savedRowsAreReadBack(server: TestServer) async throws {
        try await GridOnServer.with(spelling, server) { try await $0.savedRowsAreReadBack() }
    }

    @Test(arguments: TestServer.sqlServerFamily)
    func aRowTheServerNumberedIsReadBack(server: TestServer) async throws {
        try await GridOnServer.with(spelling, server) { try await $0.aRowTheServerNumberedIsReadBack() }
    }

    @Test(arguments: TestServer.sqlServerFamily)
    func aSaveIsUndone(server: TestServer) async throws {
        try await GridOnServer.with(spelling, server) { try await $0.aSaveIsUndone() }
    }

    @Test(arguments: TestServer.sqlServerFamily)
    func everyValueComesBack(server: TestServer) async throws {
        try await GridOnServer.with(spelling, server) {
            try await $0.everyValueComesBack([
                ("MONEY", "1.2345", "2", "CONVERT(DECIMAL(19, 4), {c})"), ("SMALLMONEY", "-1.2399", "3", "CONVERT(DECIMAL(19, 4), {c})"),
                ("DECIMAL(38,20)", "-123456789012345678.12345678901234567890", "2", "CONVERT(VARCHAR(50), {c})"),
                ("REAL", "0.1", "5", "{c}"), ("FLOAT", "0.1", "5", "{c}"), ("BIT", "1", "0", "{c}"),
                ("DATETIME", "'2024-03-04T05:06:07.997'", "2024-03-01T00:00:00", "CONVERT(VARCHAR(40), {c}, 126)"),
                ("DATETIMEOFFSET(7)", "'2024-03-04T00:06:07.1234567-05:30'", "2024-03-01", "CONVERT(VARCHAR(40), {c}, 126)"),
                ("NVARCHAR(20)", "N'e' + NCHAR(769)", "x", "CONVERT(VARBINARY(40), {c})"),
            ])
        }
    }

    @Test(arguments: TestServer.sqlServerFamily)
    func whatADeleteTookWithItIsNamed(server: TestServer) async throws {
        try await GridOnServer.with(spelling, server) {
            try await $0.whatADeleteTookWithItIsNamed(trigger: ["CREATE TRIGGER {t}_gone ON {t} AFTER DELETE AS SET NOCOUNT ON"])
        }
    }

    @Test(arguments: TestServer.sqlServerFamily)
    func whoMayNotSeeTheWholeCatalogUndoesNothing(server: TestServer) async throws {
        try await GridOnServer.with(spelling, server) { try await $0.whoMayNotSeeTheWholeCatalogUndoesNothing() }
    }

    @Test(arguments: TestServer.sqlServerFamily)
    func aRowWithAPeriodComesBack(server: TestServer) async throws {
        try await GridOnServer.with(spelling, server) { try await $0.aRowWithAPeriodComesBack() }
    }

    @Test(arguments: TestServer.sqlServerFamily)
    func aMaskedValueIsNotPutBack(server: TestServer) async throws {
        try await GridOnServer.with(spelling, server) { try await $0.aMaskedValueIsNotPutBack() }
    }

    @Test(arguments: TestServer.sqlServerFamily)
    func aHiddenRowThatFollowsIsNotRisked(server: TestServer) async throws {
        try await GridOnServer.with(spelling, server) {
            try await $0.aHiddenRowThatFollowsIsNotRisked(hide: [
                "CREATE FUNCTION dbo.{c}_f(@n INT) RETURNS TABLE WITH SCHEMABINDING AS RETURN SELECT 1 AS seen WHERE @n < 0",
                "CREATE SECURITY POLICY dbo.{c}_policy ADD FILTER PREDICATE dbo.{c}_f(n) ON dbo.{c} WITH (STATE = ON)",
            ], signIn: nil, cleanUp: ["DROP SECURITY POLICY dbo.{c}_policy", "DROP FUNCTION dbo.{c}_f"])
        }
    }

    @Test(arguments: TestServer.sqlServerFamily)
    func aRowThatRefersMeanwhileStopsTheUndo(server: TestServer) async throws {
        try await GridOnServer.with(spelling, server) { try await $0.aRowThatRefersMeanwhileStopsTheUndo() }
    }

    @Test(arguments: TestServer.sqlServerFamily)
    func aReferencedRowIsFound(server: TestServer) async throws {
        try await GridOnServer.with(spelling, server) { try await $0.aReferencedRowIsFound() }
    }

    @Test(arguments: TestServer.sqlServerFamily)
    func nullAndDefaultAreStoredApart(server: TestServer) async throws {
        try await GridOnServer.with(spelling, server) { try await $0.nullAndDefaultAreStoredApart() }
    }

    @Test(arguments: TestServer.sqlServerFamily)
    func anOpenTransactionStaysTheUsers(server: TestServer) async throws {
        try await GridOnServer.with(spelling, server) { try await $0.anOpenTransactionStaysTheUsers() }
    }

    @Test(arguments: TestServer.sqlServerFamily)
    func aRowChangedElsewhereIsNotOverwritten(server: TestServer) async throws {
        try await GridOnServer.with(spelling, server) { try await $0.aRowChangedElsewhereIsNotOverwritten() }
    }

    @Test(arguments: TestServer.sqlServerFamily)
    func aChangeOfLetterCaseIsAChange(server: TestServer) async throws {
        try await GridOnServer.with(spelling, server) { try await $0.aChangeOfLetterCaseIsAChange() }
    }

    @Test(arguments: TestServer.sqlServerFamily)
    func aRowDeletedElsewhereIsReported(server: TestServer) async throws {
        try await GridOnServer.with(spelling, server) { try await $0.aRowDeletedElsewhereIsReported() }
    }

    @Test(arguments: TestServer.sqlServerFamily)
    func theSameChangeMadeElsewhereIsNoConflict(server: TestServer) async throws {
        try await GridOnServer.with(spelling, server) { try await $0.theSameChangeMadeElsewhereIsNoConflict() }
    }

    @Test(arguments: TestServer.sqlServerFamily)
    func aConflictLeavesTheUsersTransactionOpen(server: TestServer) async throws {
        try await GridOnServer.with(spelling, server) { try await $0.aConflictLeavesTheUsersTransactionOpen() }
    }

    @Test(arguments: TestServer.sqlServerFamily)
    func aRowReadInTheTransactionIsNotOverwritten(server: TestServer) async throws {
        try await GridOnServer.with(spelling, server) { try await $0.aRowReadInTheTransactionIsNotOverwritten() }
    }

    @Test(arguments: TestServer.sqlServerFamily)
    func theKeyChangesTogetherWithAnotherColumn(server: TestServer) async throws {
        try await GridOnServer.with(spelling, server) { try await $0.theKeyChangesTogetherWithAnotherColumn() }
    }

    @Test(arguments: TestServer.sqlServerFamily, ["NVARCHAR(MAX)", "NTEXT"])
    func anEditedLongValueKeepsTheRest(server: TestServer, type: String) async throws {
        try await GridOnServer.with(spelling, server) { try await $0.anEditedLongValueKeepsTheRest(type: type) }
    }

    @Test(arguments: TestServer.sqlServerFamily)
    func typedDigitsAreReadByTheColumnsType(server: TestServer) async throws {
        try await GridOnServer.with(spelling, server) {
            try await $0.typedDigitsAreReadByTheColumnsType(bits: ("BIT", "1", "bits = 1"))
        }
    }

    @Test(arguments: TestServer.sqlServerFamily)
    func bitsKeepTheirValue(server: TestServer) async throws {
        try await GridOnServer.with(spelling, server) {
            try await $0.bitsKeepTheirValue(
                type: "BIT", stored: "1", values: [("1", "1"), ("0", "0"), ("true", "1"), ("5", "1")], refused: ["x"]
            )
        }
    }

    @Test(arguments: TestServer.sqlServerFamily)
    func aFileOfAnyEncodingIsImported(server: TestServer) async throws {
        try await GridOnServer.with(spelling, server) { try await $0.aFileOfAnyEncodingIsImported() }
    }

    @Test(arguments: TestServer.sqlServerFamily)
    func aValueThatDoesNotFitIsRefused(server: TestServer) async throws {
        try await GridOnServer.with(spelling, server) { try await $0.aValueThatDoesNotFitIsRefused() }
    }

    @Test(arguments: TestServer.sqlServerFamily)
    func anImportWithoutPermissionSaysWhatTheServerSays(server: TestServer) async throws {
        try await GridOnServer.with(spelling, server) {
            try await $0.anImportWithoutPermissionSaysWhatTheServerSays(
                as: "berry_reader_\(UUID().uuidString.prefix(8).lowercased())",
                setUp: [
                    "CREATE LOGIN {user} WITH PASSWORD = '\(server.password)'", "CREATE USER {user} FOR LOGIN {user}",
                    "GRANT SELECT ON {table} TO {user}",
                ],
                cleanUp: ["DROP USER {user}", "DROP LOGIN {user}"]
            )
        }
    }

    @Test(arguments: TestServer.sqlServerFamily)
    func anExportedTableIsImportedUnchanged(server: TestServer) async throws {
        try await GridOnServer.with(spelling, server) {
            try await $0.anExportedTableIsImportedUnchanged(bits: ("BIT", "1"))
        }
    }

    /// DB-Library signs in with a language of its own, which takes the place
    /// of the one the login has. A statement can still change it.
    @Test(arguments: TestServer.sqlServerFamily)
    func whatIsEnteredIsStored(server: TestServer) async throws {
        let login = "berry_british_\(UUID().uuidString.prefix(8).lowercased())"
        try await GridOnServer.with(spelling, server, login: login) {
            let language = try await $0.languageOfTheGrid()
            #expect(language == "us_english", "\(language ?? "NULL")")
            try await $0.whatIsEnteredIsStored(
                after: ["SET LANGUAGE British"], alias: "CREATE TYPE {name} FROM ",
                misread: [
                    ("'2024-03-04'", "= '20240403'"), ("'2024-03-04 10:00'", "= '20240403 10:00:00'"), ("''", "= '19000101'"),
                    // The next year.
                    ("'2024-12-31T23:59:59.999'", "= '20250101'"),
                ]
            )
        }
    }

    @Test(arguments: TestServer.sqlServerFamily)
    func noTypeGivesAFalseConflict(server: TestServer) async throws {
        let columns: [GridOnServer.TypedColumn] = [
            .init("INT", "5", "6"), .init("BIGINT", "9007199254740993", "1"), .init("BIT", "1", "0"),
            .init("DECIMAL(10,2)", "1.5", "1.2"), .init("NUMERIC(38,20)", "-123456789012345678.12345678901234567890", "2"),
            .init("NUMERIC(10,4)", "0.0001", "2"),
            .init("MONEY", "1.2345", "2"), .init("SMALLMONEY", "-1.2399", "2"), .init("FLOAT", "0.1", "0.2", compared: false),
            .init("REAL", "0.1", "0.2", compared: false),
            .init("VARCHAR(20)", "'Abc'", "x"), .init("VARCHAR(20)", "'a  '", "x"), .init("VARCHAR(20)", "''", "x"),
            .init("VARCHAR(20)", "'é'", "x"), .init("NVARCHAR(20)", "N'Ấn'", "x"), .init("NVARCHAR(20)", "N''", "x"),
            .init("NVARCHAR(MAX)", "N''", "x"), .init("CHAR(5)", "'ab'", "cd"), .init("NCHAR(5)", "N'ab'", "cd"),
            .init("VARCHAR(MAX)", "REPLICATE('a', 4095)", "x"), .init("NVARCHAR(MAX)", "REPLICATE(N'ệ', 2047)", "x"),
            .init("VARCHAR(MAX)", "REPLICATE(CAST('a' AS VARCHAR(MAX)), 100000)", "x"),
            .init("VARCHAR(MAX)", "REPLICATE(CAST('é' AS VARCHAR(MAX)), 100000)", "x"),
            .init("NVARCHAR(MAX)", "REPLICATE(CAST(N'ệ' AS NVARCHAR(MAX)), 100000)", "x"),
            // Longer than `ReadValueExactness` compares.
            .init("NVARCHAR(MAX)", "REPLICATE(CAST(N'ệ' AS NVARCHAR(MAX)), 400000)", "x", compared: false),
            .init("TEXT", "'long'", "x", compared: false),
            .init("DATETIME", "'2024-03-04T05:06:07.997'", "2024-03-01T00:00:00"),
            .init("SMALLDATETIME", "'2024-03-04T05:06:00'", "2024-03-01T00:00:00"),
            .init("DATETIME2(7)", "'2024-03-04T05:06:07.1234567'", "2024-03-01"), .init("DATE", "'2024-03-04'", "2024-03-05"),
            .init("TIME(3)", "'05:06:07.123'", "01:00"), .init("DATETIMEOFFSET(7)", "'2024-03-04T00:06:07.1234567-05:30'", "2024-03-01"),
            .init("UNIQUEIDENTIFIER", "'a0eebc99-9c0b-4ef8-bb6d-6bb9bd380a11'", "a0eebc99-9c0b-4ef8-bb6d-6bb9bd380a12"),
            .init("XML", "'<a/>'", "<b/>", compared: false),
        ]
        try await GridOnServer.with(spelling, server) { try await $0.noTypeGivesAFalseConflict(columns) }
    }
}
