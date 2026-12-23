@testable import BerryCore
import BerryDriverKit
import BerryDriverMySQL
import BerryDriverPostgres
import BerryDriverSQLServer
import BerryDriverSQLite
import BerryDriverTestKit
import Foundation
import Testing

@testable import BerryUI

/// What the editor sends for a script that defines routines. A statement cut
/// out of a body is a statement of its own, and a DELETE among them runs.
@MainActor
@Suite("Routines in the editor")
struct EditorRoutineTests {
    private struct Approving: WritePrompter {
        func present(_ prompt: WritePrompt) async -> WritePromptAnswer { .approved(typed: prompt.expectedTypedName) }
    }

    private static func session(_ driver: DriverID, on connection: any DriverConnection) -> Session {
        let dialect: any SQLDialect = switch driver {
        case .mysql: MySQLDialect()
        case .sqlserver: SQLServerDialect()
        default: PostgresDialect()
        }
        return Session(
            id: UUID(), profileID: nil, isProduction: false, config: ConnectionConfig(driver: driver, name: "recorded"),
            connection: connection, capabilities: Capabilities(explain: true), dialect: dialect,
            driverDisplayName: "Recorded", tunnel: nil, recordHistory: false
        )
    }

    /// The statements that reached the connection, and the document after
    /// the run.
    private func run(
        _ text: String, _ driver: DriverID, _ mode: EditorDocument.RunMode = .all
    ) async throws -> (sent: [String], document: EditorDocument) {
        let connection = RecordedConnection(matching: .contains)
        let session = Self.session(driver, on: connection)
        defer { SessionStateTracker.shared.forget(sessionID: session.id) }
        let document = EditorDocument(title: "Script", text: text)
        document.autoLimit = nil
        document.run(mode, on: session, presenter: Approving())
        try await until { await !document.isRunning }
        return (connection.statements, document)
    }

    @Test func aProcedureOfSQLServerIsOneStatement() async throws {
        let procedure = "CREATE PROCEDURE p AS SELECT 1; DELETE FROM t WHERE id = 1;"
        #expect(try await run(procedure, .sqlserver).sent == [procedure])
        #expect(try await run("\(procedure)\nGO\nEXEC p\ngo", .sqlserver).sent == [procedure, "EXEC p"])
    }

    @Test func aRoutineOfMySQLIsOneStatement() async throws {
        let trigger = "CREATE TRIGGER a AFTER INSERT ON t FOR EACH ROW BEGIN DELETE FROM b; DELETE FROM c; END"
        let sent = try await run("DELIMITER //\n\(trigger) //\nDELIMITER ;\nSELECT 1;", .mysql).sent
        #expect(sent == [trigger, "SELECT 1"])
    }

    @Test func aBodyWithoutAnEndRunsNothing() async throws {
        let text = "SELECT 1;\nCREATE PROCEDURE p() BEGIN DELETE FROM b; DELETE FROM c; END;"
        let (sent, document) = try await run(text, .mysql)
        #expect(sent.isEmpty)
        guard case .failed(let message)? = document.results.first?.buffer.state else {
            Issue.record("Nothing says why the script did not run")
            return
        }
        #expect(message.contains("DELIMITER //"))
        #expect(message.contains("2"))
    }

    @Test func aTriggerOfSQLiteIsCreatedWhole() async throws {
        DriverRegistry.register(SQLiteDriver.self)
        let path = NSTemporaryDirectory() + "berry-editor-trigger-\(UUID().uuidString).sqlite"
        FileManager.default.createFile(atPath: path, contents: nil)
        defer { try? FileManager.default.removeItem(atPath: path) }
        let manager = ConnectionManager()
        let session = try await manager.open(.sqlite(path: path, name: "Triggers"), isProduction: false)
        let document = EditorDocument(title: "Script", text: """
            CREATE TABLE a (x INTEGER);
            CREATE TABLE b (x INTEGER);
            INSERT INTO b VALUES (1);
            -- keeps b empty
            CREATE TRIGGER t AFTER INSERT ON a BEGIN
              DELETE FROM b;
              INSERT INTO b SELECT CASE WHEN NEW.x > 0 THEN 7 ELSE 8 END;
            END;
            SELECT count(*) FROM b;
            INSERT INTO a VALUES (1);
            SELECT x FROM b;
            """)
        document.run(.all, on: session, presenter: Approving())
        try await until { await !document.isRunning }

        #expect(document.results.count == 7)
        #expect(document.results.allSatisfy { $0.buffer.state == .complete })
        #expect(document.results.suffix(3).map(\.buffer.rows) == [[[.int(1)]], [], [[.int(7)]]])
        await manager.close(session.id)
    }

    /// Explain and the assistant take the statement at the caret.
    @Test func theCaretInABodyMeansTheWholeRoutine() throws {
        let trigger = "CREATE TRIGGER t AFTER INSERT ON a BEGIN DELETE FROM b; DELETE FROM c; END"
        let connection = RecordedConnection(matching: .contains)
        let session = Self.session(.sqlite, on: connection)
        let document = EditorDocument(title: "Script", text: "SELECT 1;\n\(trigger);\nSELECT 2")
        document.cursorLocation = (document.text as NSString).range(of: "FROM c").location
        #expect(try document.statements(for: .current(selection: nil), driver: .sqlite) == [trigger])
    }

    /// A routine selected below its DELIMITER line, which the selection does
    /// not hold, still has the end that line chose.
    @Test func aSelectedRoutineKeepsItsDelimiter() throws {
        let procedure = "CREATE PROCEDURE p() BEGIN DELETE FROM b; DELETE FROM c; END"
        let document = EditorDocument(title: "Script", text: "DELIMITER //\n\(procedure) //\nDELIMITER ;\nSELECT 1; SELECT 2;")
        func selected(_ part: String) throws -> [String] {
            let range = (document.text as NSString).range(of: part)
            return try document.statements(for: .current(selection: range), driver: .mysql)
        }
        #expect(try selected(procedure) == [procedure])
        #expect(try selected("\(procedure) //") == [procedure])
        #expect(try selected("DELETE FROM b; DELETE FROM c;") == ["DELETE FROM b", "DELETE FROM c"])
        #expect(try selected("SELECT 1; SELECT 2;") == ["SELECT 1", "SELECT 2"])
    }

    @Test func explainOfABodyWithoutAnEndSendsNothing() async throws {
        let connection = RecordedConnection(matching: .contains)
        let session = Self.session(.mysql, on: connection)
        let document = EditorDocument(title: "Script", text: "SELECT 1;\nCREATE PROCEDURE p() BEGIN DELETE FROM b; END;")
        document.cursorLocation = document.text.utf16.count
        document.explain(on: session, presenter: Approving())
        try await until { await !document.isRunning }
        #expect(connection.statements.isEmpty)
        #expect(document.results.map(\.origin) == [.plan])

        document.cursorLocation = 3
        document.explain(on: session, presenter: Approving())
        try await until { await !document.isRunning }
        #expect(connection.statements.last == "EXPLAIN SELECT 1")
    }

    /// Creating a routine is asked about no less than running the parts of
    /// its body was.
    @Test(arguments: [
        ("CREATE PROCEDURE p AS SELECT 1; DELETE FROM t;", DriverID.sqlserver),
        ("CREATE TRIGGER t AFTER INSERT ON a FOR EACH ROW BEGIN SET @a = 1; DELETE FROM t; END", .mysql),
        ("CREATE TRIGGER t AFTER INSERT ON a BEGIN INSERT INTO b VALUES (1); DELETE FROM t; END", .sqlite),
    ])
    func aWholeRoutineIsNoSafeStatement(routine: String, driver: DriverID) {
        let effects = DangerGuard.classify(routine, driver: driver).map(\.effect)
        #expect(effects.contains(.schemaChange))
        #expect(effects.contains(.dataWrite(.delete, hasTopLevelWhere: false)))
    }

    @Test func everyRefusalIsTranslatedAndNamesItsLine() throws {
        let reasons: [(SQLStreamError, DriverID)] = [
            (.unmarkedBody(lineNumber: 7), .mysql), (.unmarkedBody(lineNumber: 7), .postgres), (.unmarkedBody(lineNumber: 7), .sqlite),
            (.delimiterWithoutString(lineNumber: 7), .mysql), (.delimiterWithBackslash(lineNumber: 7), .mysql),
            (.delimiterInsideStatement(lineNumber: 7), .mysql), (.batchCount("5", lineNumber: 7), .sqlserver),
            (.batchSeparatorLine(lineNumber: 7), .sqlserver), (.copyFromStandardInput(lineNumber: 7), .postgres),
            (.psqlCommand("d", lineNumber: 7), .postgres),
        ]
        func texts(_ language: String) throws -> [String] {
            let path = try #require(berryModuleBundle.path(forResource: language, ofType: "lproj"))
            let bundle = try #require(Bundle(path: path))
            return reasons.map { ScriptRefusal(reason: $0.0, driver: $0.1).text(bundle: bundle) }
        }
        let english = try texts("en"), vietnamese = try texts("vi")
        #expect(Set(english).count == reasons.count)
        #expect(Set(vietnamese).count == reasons.count)
        #expect(Set(english).isDisjoint(with: vietnamese))
        #expect((english + vietnamese).allSatisfy { $0.contains("7") && !$0.contains("%") })
        #expect(english.last?.contains(#"\d is a command"#) == true)
    }
}
