import BerryDriverKit
import BerryDriverPostgres
import BerryDriverSQLServer
import BerryDriverTestKit
import Foundation
import Testing

@testable import BerryCore
@testable import BerryDriverMySQL

/// The record of a real server, read through the reader of an app session.
/// Each scene has a database of its own and looks for the statements on its
/// own table, so other tests can use the server at the same time.
private struct StatementScene {
    let session: Session
    let reader: CostlyStatementReader
    /// A connection of the server's owner to the scene's database.
    let owner: any DriverConnection
    let name: String
    let table: String

    static let password = "Berry_cost_2026!"
    static let shortRuns = 30

    /// `prepare` runs as the owner, before the session opens. With
    /// `asGuest` the session has a login that may do nothing but sign in.
    static func run(
        _ server: TestServer, _ driver: DriverID, asGuest: Bool = false, prepare: [String] = [],
        _ body: (StatementScene) async throws -> Void
    ) async throws {
        let type: any DatabaseDriver.Type = driver == .postgres ? PostgresDriver.self : driver == .mysql ? MySQLDriver.self : SQLServerDriver.self
        DriverRegistry.register(type)
        let name = "berry_cost_\(UUID().uuidString.prefix(8).lowercased())"
        let base = ConnectionConfig(
            driver: driver, name: "statements", host: server.host, port: server.port,
            username: server.username, password: server.password, database: server.database
        )
        let config = base.withDatabase(name)
        let manager = ConnectionManager()
        let maker = try await connect(base, type)
        var failure: (any Error)?
        do {
            try await execute("CREATE DATABASE \(name)", on: maker)
            let owner = try await connect(config, type)
            do {
                let table = "\(name)_t"
                let own: [String] = prepare.map { $0.replacingOccurrences(of: "DATABASE_NAME", with: name) }
                let filled: [String] = [
                    "CREATE TABLE \(table) (id int NOT NULL PRIMARY KEY, v int)",
                    "INSERT INTO \(table) (id, v) VALUES (1, 10), (2, 20)",
                ]
                let login: [String] = asGuest ? guest(name, driver) : []
                for statement in own + filled + login { try await execute(statement, on: owner) }
                let signIn = asGuest ? config.withLogin(name, password: password) : config
                let session = try await manager.open(signIn)
                let pool = MetadataConnections(purpose: .monitor)
                let router = PlanRouter()
                do {
                    try await body(StatementScene(
                        session: session, reader: CostlyStatementReader(connections: pool, router: router), owner: owner, name: name, table: table
                    ))
                } catch { failure = error }
                await router.closeAll()
                await pool.closeAll()
                await manager.close(session.id)
            } catch { failure = failure ?? error }
            await owner.close()
        } catch { failure = failure ?? error }
        for statement in cleanup(name, driver, asGuest: asGuest) { try? await execute(statement, on: maker) }
        await maker.close()
        if let failure { throw failure }
    }

    private static func connect(_ config: ConnectionConfig, _ type: any DatabaseDriver.Type) async throws -> any DriverConnection {
        try await type.init().connect(config)
    }

    /// Through the text protocol on MySQL: a prepared statement is counted
    /// under PREPARE and EXECUTE as well.
    static func execute(_ sql: String, on connection: any DriverConnection) async throws {
        if let mysql = connection as? MySQLDriverConnection {
            _ = try await mysql.queryAll(sql)
        } else {
            _ = try await rows(sql, on: connection)
        }
    }

    private static func guest(_ login: String, _ driver: DriverID) -> [String] {
        switch driver {
        case .postgres: ["CREATE ROLE \(login) LOGIN PASSWORD '\(password)'"]
        case .mysql: ["CREATE USER '\(login)'@'%' IDENTIFIED BY '\(password)'", "GRANT SELECT ON \(login).* TO '\(login)'@'%'"]
        default: ["CREATE LOGIN \(login) WITH PASSWORD = '\(password)'", "CREATE USER \(login) FOR LOGIN \(login)"]
        }
    }

    private static func cleanup(_ name: String, _ driver: DriverID, asGuest: Bool) -> [String] {
        switch driver {
        case .postgres: ["DROP DATABASE IF EXISTS \(name) WITH (FORCE)"] + (asGuest ? ["DROP ROLE IF EXISTS \(name)"] : [])
        case .mysql: ["DROP DATABASE IF EXISTS \(name)"] + (asGuest ? ["DROP USER IF EXISTS '\(name)'@'%'"] : [])
        default:
            ["ALTER DATABASE \(name) SET SINGLE_USER WITH ROLLBACK IMMEDIATE", "DROP DATABASE IF EXISTS \(name)"]
                + (asGuest ? ["DROP LOGIN \(name)"] : [])
        }
    }

    // MARK: Reading

    /// The whole record: after the other suites it has thousands of statements,
    /// and a short one such as a COMMIT is near its end.
    func listing(_ order: StatementOrder = .total) async throws -> StatementListing {
        guard case .listing(let listing) = try await reader.read(order: order, limit: 40_000, on: session) else {
            throw ConformanceFailure("the server has no list")
        }
        return listing
    }

    func missing() async throws -> StatementSourceMissing {
        guard case .missing(let missing) = try await reader.read(on: session) else { throw ConformanceFailure("the server has a list") }
        return missing
    }

    /// One statement that is short and runs often, and one that is long and
    /// runs once. Both are read from the list once the server has all runs in
    /// its record, for up to 20 seconds.
    func load(long: String) async throws -> (listing: StatementListing, short: CostlyStatement, long: CostlyStatement) {
        for run in 0..<Self.shortRuns {
            try await Self.execute("SELECT v FROM \(table) WHERE id = \(run % 2 + 1)", on: owner)
        }
        try await Self.execute(long, on: owner)
        let deadline = ContinuousClock.now + .seconds(20)
        while true {
            let listing = try await listing()
            let own = listing.statements.filter { $0.text.contains(table) && !$0.text.contains("INSERT") && !$0.text.contains("CREATE") }
            if let short = own.first(where: { $0.runs == Double(Self.shortRuns) }), let long = own.first(where: { $0.runs == 1 }) {
                return (listing, short, long)
            }
            guard ContinuousClock.now < deadline else { throw ConformanceFailure("the list never had both statements: \(own)") }
            try await Task.sleep(for: .milliseconds(200))
        }
    }

    /// What holds on every server that has a record.
    func check(_ load: (listing: StatementListing, short: CostlyStatement, long: CostlyStatement)) async throws {
        let (listing, short, long) = load
        #expect(short.text.contains("WHERE") && !short.text.contains("id = 1") && !short.text.contains("id = 2"), "\(short.text)")
        #expect(short.rows == Double(Self.shortRuns) && long.rows == 1)
        #expect(short.database == name && long.database == name)
        #expect(listing.available >= listing.statements.count && listing.missingPrivilege == nil)
        let totals = listing.statements.map(\.total)
        #expect(totals == totals.sorted(by: >))
        let runs = try await self.listing(.runs).statements.map(\.runs)
        #expect(runs == runs.sorted(by: >))
        #expect(!short.isSystem && !long.isSystem)
        let since = try #require(listing.since)
        #expect(since < Date().addingTimeInterval(120))
    }

    /// The plan is there, and the server counted no run for it.
    func planDoesNotRun(_ statement: CostlyStatement, in listing: StatementListing) async throws -> String {
        let plan = try await reader.plan(of: statement, in: listing, on: session)
        let after = try await self.listing().statements.first { $0.key == statement.key && $0.database == statement.database }
        #expect(after?.runs == statement.runs)
        return plan.rows.first?.first?.displayString ?? ""
    }
}

@Suite("Costly statements on Postgres", .serialized, .enabled(if: !TestServer.postgresFamily.isEmpty))
struct CostlyStatementsPostgresTests {
    /// Only the newest server has the library loaded.
    private static let recording = TestServer.postgresFamily.filter { $0.label == "BERRYDB_TEST_POSTGRES19" }
    private static let without = TestServer.postgresFamily.filter { $0.label == "BERRYDB_TEST_POSTGRES" }
    private static let create = ["CREATE EXTENSION pg_stat_statements"]

    @Test(arguments: recording)
    func theListHasTheRunsOfTheServer(server: TestServer) async throws {
        try await StatementScene.run(server, .postgres, prepare: Self.create) { scene in
            // Longer than the reads below take, on the session's connection.
            let editor = Task { try await StatementScene.execute("SELECT pg_sleep(60)", on: scene.session.connection) }
            let load = try await scene.load(long: "SELECT pg_sleep(0.4) FROM \(scene.table) WHERE id = 1")
            try await scene.check(load)
            scene.session.connection.cancelCurrentQuery()
            await #expect(throws: (any Error).self) { try await editor.value }
            #expect(load.long.average >= 0.4 && load.long.total >= load.short.average)
            let counted = try await rows(
                "SELECT calls FROM pg_stat_statements WHERE queryid = \(load.short.key)", on: scene.owner
            ).first?.first?.displayString
            #expect(counted == "\(StatementScene.shortRuns)")
            let own = try await scene.listing().statements.filter { $0.text.contains("pg_stat_statements_info") }
            #expect(!own.isEmpty && own.allSatisfy(\.isSystem))

            // The server puts a placeholder for the name of the savepoint.
            for step in ["BEGIN", "SAVEPOINT s1", "RELEASE SAVEPOINT s1", "COMMIT"] { try await StatementScene.execute(step, on: scene.owner) }
            let steps = try await scene.listing().statements.filter { statement in
                statement.database == scene.name && ["SAVEPOINT $1", "COMMIT"].contains(statement.text)
            }
            #expect(Set(steps.map(\.text)).count == 2 && steps.allSatisfy(\.isSystem), "\(steps)")

            let plan = try await scene.planDoesNotRun(load.short, in: load.listing)
            #expect(plan.contains(scene.table) && plan.contains("$1"), "\(plan)")
        }
    }

    @Test(arguments: recording)
    func aDatabaseWithoutTheExtensionIsNamed(server: TestServer) async throws {
        try await StatementScene.run(server, .postgres) { scene in
            let missing = try await scene.missing()
            #expect(missing.state == .notInstalled && missing.database == scene.name)
        }
    }

    @Test(arguments: without)
    func aServerWithoutTheLibraryIsNamed(server: TestServer) async throws {
        try await StatementScene.run(server, .postgres) { scene in
            let missing = try await scene.missing()
            #expect(missing.state == .notLoaded)
        }
    }

    @Test(arguments: recording)
    func aLoginSeesOnlyItsOwnAndIsToldSo(server: TestServer) async throws {
        try await StatementScene.run(server, .postgres, asGuest: true, prepare: Self.create) { scene in
            let listing = try await scene.listing()
            #expect(listing.missingPrivilege == "pg_read_all_stats" && listing.login == scene.name)
            #expect(!listing.statements.contains { $0.text.contains(scene.table) })
            let grant = try #require(scene.session.dialect.statementStatistics?.grant("pg_read_all_stats", scene.name, scene.name))
            try await StatementScene.execute(grant, on: scene.owner)
            #expect(try await scene.listing().missingPrivilege == nil)
        }
    }
}

@Suite("Costly statements on MySQL and MariaDB", .serialized, .enabled(if: !TestServer.mysqlFamily.isEmpty))
struct CostlyStatementsMySQLTests {
    private static let recording = TestServer.mysqlFamily.filter { $0.label != "BERRYDB_TEST_MARIADB" }
    private static let without = TestServer.mysqlFamily.filter { $0.label == "BERRYDB_TEST_MARIADB" }

    @Test(arguments: recording)
    func theListHasTheRunsOfTheServer(server: TestServer) async throws {
        try await StatementScene.run(server, .mysql) { scene in
            let load = try await scene.load(long: "SELECT SLEEP(0.4) FROM \(scene.table) WHERE id = 1")
            try await scene.check(load)
            #expect(load.long.average >= 0.4)
            let counted = try await rows(
                "SELECT COUNT_STAR FROM performance_schema.events_statements_summary_by_digest WHERE DIGEST = '\(load.short.key)' AND SCHEMA_NAME = '\(scene.name)'",
                on: scene.owner
            ).first?.first?.displayString
            #expect(counted == "\(StatementScene.shortRuns)")

            // MariaDB keeps no statement with its values.
            if server.label.contains("MARIADB") {
                await #expect(throws: StatementPlanRefused.lacksValues) {
                    _ = try await scene.reader.plan(of: load.short, in: load.listing, on: scene.session)
                }
            } else {
                let plan = try await scene.planDoesNotRun(load.short, in: load.listing)
                #expect(plan.contains(scene.table), "\(plan)")
                // The connection for plans opens a transaction for each one.
                let ends = try await scene.listing().statements.filter { statement in
                    statement.database == scene.name && statement.text.hasPrefix("COMMIT AND NO CHAIN")
                }
                #expect(!ends.isEmpty && ends.allSatisfy(\.isSystem), "\(ends)")
            }
        }
    }

    /// Only a start of the server changes how many kinds it keeps, so this
    /// needs a server with room for few of them.
    @Test(arguments: recording)
    func whatTheServerDidNotKeepApartIsCounted(server: TestServer) async throws {
        try await StatementScene.run(server, .mysql) { scene in
            let size = try await rows("SELECT @@performance_schema_digests_size", on: scene.owner).first?.first?.displayString
            guard let room = size.flatMap(Int.init), (1...1_000).contains(room) else { return }
            for kind in 0...room { try await StatementScene.execute("SELECT v AS c\(kind) FROM \(scene.table)", on: scene.owner) }
            let listing = try await scene.listing()
            let counted = try await rows(
                "SELECT COUNT_STAR FROM performance_schema.events_statements_summary_by_digest WHERE DIGEST IS NULL", on: scene.owner
            ).first?.first?.displayString.flatMap(Double.init)
            let runs = try #require(listing.remainder).runs
            #expect(runs >= 1 && runs <= (try #require(counted)))
            #expect(listing.statements.count <= room)
        }
    }

    /// Each letter of the value takes two bytes.
    @Test(arguments: recording)
    func aSampleThatTheServerCutIsNotPlanned(server: TestServer) async throws {
        guard !server.label.contains("MARIADB") else { return }
        try await StatementScene.run(server, .mysql) { scene in
            let value = String(repeating: "đ", count: 3_000)
            try await StatementScene.execute("SELECT v FROM \(scene.table) WHERE id = 1 AND '\(value)' <> 'a'", on: scene.owner)
            guard case .listing(let listing) = try await scene.reader.read(limit: 5_000, on: scene.session) else {
                throw ConformanceFailure("the server has no list")
            }
            let own = listing.statements.filter { $0.database == scene.name && $0.text.hasPrefix("SELECT") && $0.text.contains(scene.table) }
            let cut = try #require(own.first)
            #expect(own.count == 1 && cut.isSourceCut)
            await #expect(throws: StatementPlanRefused.cutOff) {
                _ = try await scene.reader.plan(of: cut, in: listing, on: scene.session)
            }
        }
    }

    @Test(arguments: without)
    func aServerWithTheSchemaOffIsNamed(server: TestServer) async throws {
        try await StatementScene.run(server, .mysql) { scene in
            let missing = try await scene.missing()
            #expect(missing.state == .off)
            let page = scene.session.dialect.statementStatistics?.documentation(missing.version)
            #expect(page?.host() == "mariadb.com")
        }
    }

    @Test(arguments: recording)
    func aLoginThatMayNotReadIsToldWhatItLacks(server: TestServer) async throws {
        try await StatementScene.run(server, .mysql, asGuest: true) { scene in
            let missing = try await scene.missing()
            #expect(missing.state == .needsPrivilege && missing.privilege == "SELECT ON performance_schema.*")
            let login = try #require(missing.login), statistics = try #require(scene.session.dialect.statementStatistics)
            let grant = try #require(statistics.grant("SELECT ON performance_schema.*", login, scene.name))
            try await StatementScene.execute(grant, on: scene.owner)
            #expect(try await scene.listing().statements.isEmpty == false)
        }
    }
}

@Suite("Costly statements on SQL Server", .serialized, .enabled(if: !TestServer.sqlServerFamily.isEmpty))
struct CostlyStatementsSQLServerTests {
    /// By default the store leaves out statements that run seldom.
    private static let on = ["ALTER DATABASE DATABASE_NAME SET QUERY_STORE = ON (OPERATION_MODE = READ_WRITE, QUERY_CAPTURE_MODE = ALL)"]

    @Test(arguments: TestServer.sqlServerFamily)
    func theListHasTheRunsOfTheServer(server: TestServer) async throws {
        try await StatementScene.run(server, .sqlserver, prepare: Self.on) { scene in
            let load = try await scene.load(long: """
                SELECT COUNT_BIG(*) FROM \(scene.table) a CROSS JOIN sys.all_columns x
                CROSS JOIN (SELECT TOP (200) object_id FROM sys.all_columns) y WHERE a.id = 1
                """)
            try await scene.check(load)
            let plan = try await scene.planDoesNotRun(load.short, in: load.listing)
            #expect(plan.contains("ShowPlanXML") && plan.contains(scene.table), "\(plan)")
        }
    }

    @Test(arguments: TestServer.sqlServerFamily)
    func aDatabaseWithTheStoreOffIsNamed(server: TestServer) async throws {
        try await StatementScene.run(server, .sqlserver, prepare: ["ALTER DATABASE DATABASE_NAME SET QUERY_STORE = OFF"]) { scene in
            let missing = try await scene.missing()
            #expect(missing.state == .off)
            let remedy = try #require(scene.session.dialect.statementStatistics?.remedy(missing.state, missing.database))
            try await StatementScene.execute(remedy, on: scene.owner)
            #expect(try await scene.listing().isPaused == false)
        }
    }

    @Test(arguments: TestServer.sqlServerFamily)
    func aLoginThatMayNotReadIsToldWhatItLacks(server: TestServer) async throws {
        try await StatementScene.run(server, .sqlserver, asGuest: true, prepare: Self.on) { scene in
            let missing = try await scene.missing()
            #expect(missing.state == .needsPrivilege)
            let privilege = try #require(missing.privilege), login = try #require(missing.login)
            let grant = try #require(scene.session.dialect.statementStatistics?.grant(privilege, login, scene.name))
            try await StatementScene.execute(grant, on: scene.owner)
            _ = try await scene.listing()
        }
    }
}
