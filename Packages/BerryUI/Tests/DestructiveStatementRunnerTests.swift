import BerryDriverKit
import BerryDriverSQLite
import BerryDriverTestKit
import Foundation
import Testing

@testable import BerryCore
@testable import BerryUI

/// Dropping sidebar objects, on a SQLite file. The session is labelled
/// production, where every write asks whatever the process-wide deletion
/// switch says, so these tests neither read nor change that switch.
@Suite("Drop of sidebar objects")
struct DestructiveStatementRunnerTests {
    /// Approves or declines, and keeps the statements it was asked about,
    /// which a prompt shows without their closing semicolon.
    private final class RecordingPrompter: WritePrompter, @unchecked Sendable {
        private let approve: Bool
        private let lock = NSLock()
        private var asked: [[String]] = []

        init(approve: Bool = true) { self.approve = approve }

        var requests: [[String]] { lock.withLock { asked } }

        func present(_ prompt: WritePrompt) async -> WritePromptAnswer {
            lock.withLock { asked.append(prompt.operations.map(\.display)) }
            return approve ? .approved(typed: prompt.expectedTypedName) : .declined
        }
    }

    private func withSession(_ setup: [String], _ body: (Session) async throws -> Void) async throws {
        DriverRegistry.register(SQLiteDriver.self)
        let path = NSTemporaryDirectory() + "berry-drop-\(UUID().uuidString).sqlite"
        FileManager.default.createFile(atPath: path, contents: nil)
        defer { try? FileManager.default.removeItem(atPath: path) }
        let manager = ConnectionManager()
        let session = try await manager.open(.sqlite(path: path), isProduction: true)
        var failure: (any Error)?
        do {
            for sql in setup { for try await _ in session.connection.execute(sql) {} }
            try await body(session)
        } catch {
            failure = error
        }
        await manager.close(session.id)
        if let failure { throw failure }
    }

    private func names(on session: Session) async throws -> Set<String> {
        Set(try await session.connection.introspector.objects(in: nil).map(\.name))
    }

    private func objects(_ names: [String], on session: Session) async throws -> [SchemaObject] {
        let listed = try await session.connection.introspector.objects(in: nil)
        return try names.map { name in try #require(listed.first { $0.name == name }) }
    }

    /// Several objects are approved once, each named exactly: a temporary
    /// table of the same name, which SQLite would find first, is kept, and a
    /// name that reads as a second statement drops nothing else.
    @Test func dropSelectedUsesDialectSQL() async throws {
        let spliced = "a; DROP TABLE victim; --"
        try await withSession([
            "CREATE TABLE Orders (x)", "CREATE TEMP TABLE Orders (x)", "CREATE TABLE victim (x)",
            "CREATE TABLE \"\(spliced)\" (x)", "CREATE VIEW \"open orders\" AS SELECT 1",
        ]) { session in
            let prompter = RecordingPrompter()
            let selected = try await objects(["Orders", spliced, "open orders"], on: session)

            let message = await DestructiveStatementRunner.drop(selected, on: session, presenter: prompter)

            #expect(message == nil)
            #expect(prompter.requests == [[
                #"DROP VIEW "main"."open orders""#, #"DROP TABLE "main"."Orders""#, #"DROP TABLE "main"."\#(spliced)""#,
            ]])
            #expect(try await names(on: session) == ["victim"])
            var temporary: [[BerryValue]] = []
            for try await event in session.connection.execute("SELECT name FROM sqlite_temp_master") {
                if case .rows(let rows) = event { temporary += rows }
            }
            #expect(temporary == [[.text("Orders")]])
        }
    }

    @Test func unavailableObjectsAreListedNotDropped() async throws {
        try await withSession(["CREATE TABLE a (x)", "CREATE TABLE b (x)"]) { session in
            let prompter = RecordingPrompter()
            let selected = try await objects(["a"], on: session) + [SchemaObject(kind: .function, name: "total(a integer)")]

            let message = try #require(
                await DestructiveStatementRunner.drop(selected, on: session, presenter: prompter)
            )

            #expect(message.contains("total(a integer)"))
            #expect(message.contains(DropPlan.unavailableReason(for: .function)))
            #expect(prompter.requests == [[#"DROP TABLE "main"."a""#]])
            #expect(try await names(on: session) == ["b"])
        }
    }

    /// With nothing left to run there is nothing to approve, but the
    /// objects are still reported.
    @Test func onlyUnavailableObjectsAreListedWithoutAsking() async throws {
        try await withSession([]) { session in
            let prompter = RecordingPrompter()

            let message = await DestructiveStatementRunner.drop(
                [SchemaObject(kind: .procedure, name: "refresh()")], on: session, presenter: prompter
            )

            #expect(message?.contains("refresh()") == true)
            #expect(prompter.requests.isEmpty)
        }
    }

    /// The object went away after the sidebar listed it.
    @Test func aMissingObjectIsReported() async throws {
        try await withSession(["CREATE TABLE a (x)"]) { session in
            let selected = try await objects(["a"], on: session)
            for try await _ in session.connection.execute("DROP TABLE a") {}
            let skipped = SchemaObject(kind: .function, name: "total()")

            let message = try #require(
                await DestructiveStatementRunner.drop(selected + [skipped], on: session, presenter: RecordingPrompter())
            )

            #expect(message.contains("no such table"))
            #expect(message.contains("total()"), "the error must not hide what was left out")
        }
    }

    @Test func aDeclinedDropChangesAndReportsNothing() async throws {
        try await withSession(["CREATE TABLE a (x)"]) { session in
            let selected = try await objects(["a"], on: session) + [SchemaObject(kind: .function, name: "total()")]

            let message = await DestructiveStatementRunner.drop(
                selected, on: session, presenter: RecordingPrompter(approve: false)
            )

            #expect(message == nil)
            #expect(try await names(on: session) == ["a"])
        }
    }

    /// Dropping a table takes its triggers along, so a trigger selected with
    /// its table goes first; otherwise its own drop would find nothing.
    @Test func aTriggerSelectedWithItsTableIsDroppedFirst() async throws {
        try await withSession([
            "CREATE TABLE a (x)", "CREATE TRIGGER audit AFTER INSERT ON a BEGIN SELECT 1; END",
        ]) { session in
            let selected = try await objects(["a", "audit"], on: session)

            let message = await DestructiveStatementRunner.drop(selected, on: session, presenter: RecordingPrompter())

            #expect(message == nil)
            #expect(try await names(on: session).isEmpty)
        }
    }

    /// SQLite undoes a drop with its transaction, so a selection is dropped
    /// as a whole or not at all.
    @Test func aFailedDropKeepsTheWholeSelection() async throws {
        try await withSession(["CREATE TABLE a (x)", "CREATE TABLE b (x)"]) { session in
            let selected = try await objects(["a", "b"], on: session)
            for try await _ in session.connection.execute("DROP TABLE b") {}

            let message = try #require(
                await DestructiveStatementRunner.drop(selected, on: session, presenter: RecordingPrompter())
            )

            #expect(message.contains("no such table"))
            #expect(try await names(on: session) == ["a"])
        }
    }

    /// A session on a recorded MySQL connection, which commits the open
    /// transaction at each schema change.
    private func mysqlSession(_ replies: [RecordedConnection.Reply]) -> (Session, RecordedConnection) {
        let connection = RecordedConnection(matching: .contains, replies: replies)
        let session = Session(
            id: UUID(), profileID: nil, isProduction: true,
            config: ConnectionConfig(driver: .mysql, name: "Shop", database: "shop"),
            connection: connection, capabilities: Capabilities(transactions: true),
            dialect: TestSQLDialect(transactions: .mysql), driverDisplayName: "MySQL", tunnel: nil, recordHistory: false
        )
        return (session, connection)
    }

    @MainActor
    @Test func aDropThatWouldCommitTheOpenTransactionIsRefused() async throws {
        let (session, connection) = mysqlSession([])
        let transaction = TransactionController(session: session)
        #expect(await transaction.begin(session: session))

        let prompter = RecordingPrompter()
        let message = await DestructiveStatementRunner.run(["DROP TABLE a"], on: session, presenter: prompter)

        #expect(message == writeFailureMessage(OpenTransactionRefusal.schemaChange))
        // Asking about a drop that is refused either way would mislead.
        #expect(prompter.requests.isEmpty)
        #expect(!connection.statements.contains("DROP TABLE a"))
        #expect(transaction.isActive)
        SessionStateTracker.shared.forget(sessionID: session.id)
    }

    /// Stopping the run is no error, unless tables are already gone: the
    /// user then has to know which.
    @Test func aCancelledRunReportsOnlyWhatStaysDropped() async throws {
        let (session, _) = mysqlSession([.noTransactionIsOpen(.mysql), .fails("DROP TABLE b", with: DriverError.cancelled)])
        defer { SessionStateTracker.shared.forget(sessionID: session.id) }

        let alone = await DestructiveStatementRunner.run(["DROP TABLE b"], on: session, presenter: RecordingPrompter())
        #expect(alone == nil)

        let message = try #require(await DestructiveStatementRunner.run(
            ["DROP TABLE a", "DROP TABLE b", "DROP TABLE c"], on: session, presenter: RecordingPrompter()
        ))
        #expect(message.contains("DROP TABLE a"))
        #expect(message.contains(DriverError.cancelled.localizedDescription))
        #expect(!message.contains("DROP TABLE c"))
    }
}

@Suite("Drop plan")
struct DropPlanTests {
    @Test func aLongListOfUnavailableObjectsIsShortened() throws {
        // Names without digits, so that a digit in the message is the count.
        let objects = (1...25).map { SchemaObject(kind: .function, name: String(repeating: "f", count: $0) + "()", database: "s") }
        let plan = DropPlan(dropping: objects, dialect: SQLiteDialect())

        #expect(plan.statements.isEmpty)
        #expect(plan.unavailable == objects)
        let message = try #require(plan.unavailableMessage)
        #expect(message.contains(objects[19].qualifiedName))
        #expect(!message.contains(objects[20].qualifiedName))
        #expect(message.filter(\.isNumber) == "5")
    }

    @Test func aPlanWithoutUnavailableObjectsHasNoMessage() {
        let plan = DropPlan(dropping: [SchemaObject(kind: .table, name: "t")], dialect: SQLiteDialect())
        #expect(plan.unavailableMessage == nil)
    }

    @Test func messagesAreTranslated() throws {
        let path = try #require(berryModuleBundle.path(forResource: "vi", ofType: "lproj"))
        let bundle = try #require(Bundle(path: path))
        for key in [
            "Not dropped:", "%@ and %lld more",
            "Needs the exact argument types, which the sidebar does not have",
            "Needs the name of the trigger's table, which the sidebar does not have",
            "Needs the name of the index's table, which the sidebar does not have",
            "No statement drops exactly this object on this connection",
        ] {
            let missing = "\u{0}missing"
            #expect(bundle.localizedString(forKey: key, value: missing, table: nil) != missing, "vi.lproj has no entry for \(key)")
        }
    }
}
