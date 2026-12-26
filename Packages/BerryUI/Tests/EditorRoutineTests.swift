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

    /// Approves, and keeps what it was asked.
    private final class Asked: WritePrompter, @unchecked Sendable {
        private let lock = NSLock()
        private var kept: [WritePrompt] = []
        var prompts: [WritePrompt] { lock.withLock { kept } }

        private var refused: [ReadOnlyRefusal] = []
        var refusals: [ReadOnlyRefusal] { lock.withLock { refused } }

        func present(_ prompt: WritePrompt) async -> WritePromptAnswer {
            lock.withLock { kept.append(prompt) }
            return .approved(typed: prompt.expectedTypedName)
        }

        func explain(_ refusal: ReadOnlyRefusal, on target: WriteTarget) async {
            lock.withLock { refused.append(refusal) }
        }
    }

    private static func session(
        _ driver: DriverID, on connection: any DriverConnection, isProduction: Bool = false, recordHistory: Bool = false,
        protection: ConnectionProtection? = nil
    ) -> Session {
        let dialect: any SQLDialect = switch driver {
        case .mysql: MySQLDialect()
        case .sqlserver: SQLServerDialect()
        default: PostgresDialect()
        }
        return Session(
            id: UUID(), profileID: recordHistory ? UUID() : nil, isProduction: isProduction, protection: protection,
            config: ConnectionConfig(driver: driver, name: "recorded"),
            connection: connection, capabilities: Capabilities(transactions: true, explain: true), dialect: dialect,
            driverDisplayName: "Recorded", tunnel: nil, recordHistory: recordHistory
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

    /// The whole batch runs that often, and the question before says so.
    @Test func aCountAfterGoRunsTheBatchThatOften() async throws {
        let connection = RecordedConnection(matching: .contains)
        let session = Self.session(.sqlserver, on: connection, isProduction: true)
        defer { SessionStateTracker.shared.forget(sessionID: session.id) }
        let document = EditorDocument(title: "Script", text: "INSERT INTO t VALUES (1); INSERT INTO u VALUES (2)\nGO 3\nSELECT 1")
        let prompter = Asked()
        document.autoLimit = nil
        document.run(.all, on: session, presenter: prompter)
        try await until { await !document.isRunning }

        let round = ["INSERT INTO t VALUES (1)", "INSERT INTO u VALUES (2)"]
        #expect(connection.statements == round + round + round + ["SELECT 1"])
        #expect(document.results.map(\.sql) == round + ["SELECT 1"])
        #expect(document.statementCount == 7)
        #expect(prompter.prompts.count == 1)
        let prompt = try #require(prompter.prompts.first)
        #expect(AlertWritePrompter.objectLines(prompt) == ["GO 3 runs its batch 3 times."])
    }

    /// One that only reads runs like any other read.
    @Test func aRepeatedBatchThatWritesIsAskedAboutAsAScriptIs() async throws {
        let write = "INSERT INTO t VALUES", readOnly = ConnectionProtection(confirmation: .never, isReadOnly: true)
        let asking = ConnectionProtection(confirmation: .destructive)
        let runs: [(ConnectionProtection, statement: String, asked: Int, refused: [ReadOnlyRefusal], sent: Int)] = [
            (ConnectionProtection(confirmation: .never), write, 0, [], 3),
            (asking, write, 1, [], 3), (readOnly, write, 0, [.change], 0),
            (asking, "SELECT", 0, [], 3), (readOnly, "SELECT", 0, [], 3),
        ]
        for (protection, statement, asked, refused, sent) in runs {
            // The one with values asks through another presenter.
            for text in ["\(statement) (1)\nGO 3", "\(statement) (:a)\nGO 3"] {
                let connection = RecordedConnection(matching: .contains), prompter = Asked()
                let session = Self.session(.sqlserver, on: connection, protection: protection)
                defer { SessionStateTracker.shared.forget(sessionID: session.id) }
                let document = EditorDocument(title: "Script", text: text)
                document.parameters.inputs[":a"] = ParameterInput(text: "x")
                document.autoLimit = nil
                document.run(.all, on: session, presenter: prompter)
                try await until { await !document.isRunning }
                #expect(prompter.prompts.count == asked, "\(text)")
                #expect(prompter.prompts.allSatisfy { $0.batchRepeats == [3] }, "\(text)")
                #expect(prompter.refusals == refused, "\(text)")
                #expect(connection.statements.count == sent, "\(text)")
            }
        }
    }

    /// The assistant asks for each statement on its own.
    @Test func theAssistantDoesNotRunARepeatedBatchThatWrites() throws {
        let write = "INSERT INTO t VALUES (1)", document = EditorDocument(title: "Script", text: "\(write)\nGO 3")
        #expect(throws: RepeatedBatchForUser.self) { try document.statements(for: .all, driver: .sqlserver) }
        #expect(RepeatedBatchForUser(counts: [3]).localizedDescription.contains("GO 3"))
        #expect(try document.statements(for: .current(selection: nil), driver: .sqlserver) == [write])
        document.text = "SELECT 1\nGO 3"
        #expect(try document.statements(for: .all, driver: .sqlserver) == ["SELECT 1", "SELECT 1", "SELECT 1"])
    }

    /// The history keeps the newest 10,000 entries of a connection, so each
    /// round as one of its own could push out all others.
    @Test func aRepeatedStatementIsOneEntryOfTheHistory() async throws {
        let connection = RecordedConnection(matching: .contains, replies: [.fails("missing")])
        let session = Self.session(.sqlserver, on: connection, recordHistory: true)
        defer { SessionStateTracker.shared.forget(sessionID: session.id) }
        let recorded = try await HistoryRecorder.statements(of: session, control: "SELECT 'control'") {
            for text in ["INSERT INTO t VALUES (1); INSERT INTO u VALUES (2)\nGO 3\nSELECT 1", "SELECT 2; DELETE FROM missing WHERE id = 1\nGO 5"] {
                let document = EditorDocument(title: "Script", text: text)
                document.autoLimit = nil
                document.run(.all, on: session, presenter: Approving())
                try await until { await !document.isRunning }
            }
        }
        #expect(recorded.filter { !$0.contains("control") } == [
            "INSERT INTO t VALUES (1)\nGO 3", "INSERT INTO u VALUES (2)\nGO 3", "SELECT 1",
            "DELETE FROM missing WHERE id = 1", "SELECT 2",
        ])
    }

    /// Each round puts a new result in the place of the last one. The tab that
    /// is open stays open, also before the round has any rows, and the summary
    /// counts what every round returned.
    @Test func theOpenResultStaysWhileRoundsRun() async throws {
        let connection = RecordedConnection(matching: .contains, replies: [
            .rows("SELECT 1", columns: ["a"], rows: [[.int(1)]]),
            .rows("SELECT 2", columns: ["b"], rows: [[.int(1)], [.int(2)]]),
        ])
        let session = Self.session(.sqlserver, on: connection)
        defer { SessionStateTracker.shared.forget(sessionID: session.id) }
        let document = EditorDocument(title: "Script", text: "SELECT 1; SELECT 2\nGO 3")
        document.autoLimit = nil
        document.run(.all, on: session, presenter: Approving())
        try await until { await !document.isRunning }
        #expect(document.startedCount == 6)
        #expect(document.returnedRowCount == 9)

        let last = try #require(document.results.last)
        let time = document.totalTime
        document.pane.selected = .result(last.id)
        let next = EditorResult(
            sql: last.sql, buffer: ResultBuffer(), origin: .run, sessionID: session.id, rowLimit: nil
        )
        document.showNextRound(next, at: 1)
        #expect(document.shownTab == .result(next.id))
        #expect(document.resultSets.map(\.result.sql) == ["SELECT 1", "SELECT 2"])
        #expect(document.returnedRowCount == 9)
        #expect(document.totalTime == time)
    }

    /// The statement at the caret runs once, whatever its batch does.
    @Test func theStatementAtTheCaretIsNotRepeated() async throws {
        let connection = RecordedConnection(matching: .contains)
        let session = Self.session(.sqlserver, on: connection, isProduction: true)
        defer { SessionStateTracker.shared.forget(sessionID: session.id) }
        let document = EditorDocument(title: "Script", text: "INSERT INTO t VALUES (1)\nGO 3")
        let prompter = Asked()
        document.run(.current(selection: nil), on: session, presenter: prompter)
        try await until { await !document.isRunning }
        #expect(connection.statements == ["INSERT INTO t VALUES (1)"])
        #expect(prompter.prompts.map(\.batchRepeats) == [[]])
    }

    /// The third insert breaks the primary key.
    @Test func aFailureSaysWhichStatementsRan() async throws {
        DriverRegistry.register(SQLiteDriver.self)
        let path = NSTemporaryDirectory() + "berry-editor-failure-\(UUID().uuidString).sqlite"
        FileManager.default.createFile(atPath: path, contents: nil)
        defer { try? FileManager.default.removeItem(atPath: path) }
        let manager = ConnectionManager()
        let session = try await manager.open(.sqlite(path: path, name: "Failure"), isProduction: false)
        let document = EditorDocument(title: "Script", text: """
            CREATE TABLE a (x INTEGER PRIMARY KEY);
            INSERT INTO a VALUES (1);
            INSERT INTO a VALUES (1);
            INSERT INTO a VALUES (2);
            """)
        document.run(.all, on: session, presenter: Approving())
        try await until { await !document.isRunning }
        #expect(document.failureNotes(driver: .sqlite)
            == ["Statement 3 of 4: INSERT INTO a VALUES (1)", "The 2 statements before it ran.", "1 statement was not run."])
        await manager.close(session.id)
    }

    /// A selected routine and the one at the caret are sent like the whole
    /// text, and no limit is added to a body.
    @Test(arguments: [
        ("CREATE PROCEDURE p AS SELECT * FROM t; SELECT * FROM u;", DriverID.sqlserver, "", "\nGO"),
        ("CREATE PROCEDURE p() BEGIN SELECT * FROM t; SELECT * FROM u; END", .mysql, "DELIMITER //\n", " //\nDELIMITER ;"),
        ("CREATE FUNCTION f() RETURNS int LANGUAGE sql AS $$ SELECT 1; SELECT 2 $$", .postgres, "", ";"),
    ])
    func aRoutineIsOneStatementHoweverItIsRun(routine: String, driver: DriverID, before: String, after: String) async throws {
        let text = "SELECT 0;\n" + (driver == .sqlserver ? "GO\n" : "") + before + routine + after
        let place = (text as NSString).range(of: routine)
        for mode in [EditorDocument.RunMode.all, .current(selection: place), .current(selection: nil)] {
            let connection = RecordedConnection(matching: .contains)
            let session = Self.session(driver, on: connection)
            defer { SessionStateTracker.shared.forget(sessionID: session.id) }
            let document = EditorDocument(title: "Script", text: text)
            document.cursorLocation = place.location + 30
            document.run(mode, on: session, presenter: Approving())
            try await until { await !document.isRunning }
            #expect(connection.statements.last == routine, "\(mode)")
            #expect(connection.statements.count <= 2)
        }
    }

    @Test func theConfirmationNamesWhatIsCreated() async throws {
        let prompter = Asked()
        let session = Self.session(.postgres, on: RecordedConnection(matching: .contains), isProduction: true)
        defer { SessionStateTracker.shared.forget(sessionID: session.id) }
        let document = EditorDocument(title: "Script", text: """
            -- why
            CREATE OR REPLACE FUNCTION sales.total(a int) RETURNS int LANGUAGE sql AS $$ SELECT 1 $$;
            CREATE VIEW "My view" AS SELECT 1;
            ALTER TABLE t ADD c int;
            """)
        document.run(.all, on: session, presenter: prompter)
        try await until { await !document.isRunning }
        let prompt = try #require(prompter.prompts.first)
        #expect(AlertWritePrompter.objectLines(prompt)
            == ["Creates or replaces FUNCTION sales.total", "Creates VIEW \"My view\"", "Changes TABLE t"])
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
        #expect(connection.statements.last == "EXPLAIN FORMAT=JSON SELECT 1")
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

    /// In manual mode a run opens a transaction first. One that sends
    /// nothing must not leave it open.
    @Test(arguments: ["SELECT 1;\nCREATE PROCEDURE p() BEGIN DELETE FROM b; END;", "-- nothing to run"])
    func aRunThatSendsNothingOpensNoTransaction(text: String) async throws {
        let connection = RecordedConnection(matching: .contains)
        let session = Self.session(.mysql, on: connection)
        defer { SessionStateTracker.shared.forget(sessionID: session.id) }
        let transaction = TransactionController(session: session)
        transaction.autoCommit = false
        let document = EditorDocument(title: "Script", text: text)
        await document.run(.all, on: session, within: transaction, presenter: Approving())
        try await until { await !document.isRunning }
        #expect(connection.statements.isEmpty)
        #expect(!transaction.isActive)

        document.text = "SELECT 1"
        document.autoLimit = nil
        await document.run(.all, on: session, within: transaction, presenter: Approving())
        try await until { await !document.isRunning }
        #expect(connection.statements.count == 2)
        #expect(connection.statements.last == "SELECT 1")
    }

    /// Declining a run sends nothing, so it must leave no transaction open
    /// either: its locks would stay for a run that did not happen.
    @Test func aDeclinedRunOpensNoTransaction() async throws {
        let connection = RecordedConnection(matching: .contains)
        let session = Self.session(.postgres, on: connection, isProduction: true)
        defer { SessionStateTracker.shared.forget(sessionID: session.id) }
        let transaction = TransactionController(session: session)
        transaction.autoCommit = false
        let document = EditorDocument(title: "Script", text: "DELETE FROM t")
        await document.run(.all, on: session, within: transaction, presenter: GateTestPrompter(.decline))
        try await until { await !document.isRunning }
        #expect(connection.statements.isEmpty)
        #expect(!transaction.isActive)

        await document.run(.all, on: session, within: transaction, presenter: Approving())
        try await until { await !document.isRunning }
        #expect(connection.statements.count == 2)
        #expect(connection.statements.last == "DELETE FROM t")
        #expect(transaction.isActive)
    }

    /// The Run command of the menu bar goes the same way.
    @Test func aRefusedRunFromTheMenuOpensNoTransaction() async throws {
        let store = TemporaryStoreFile()
        defer { store.remove() }
        let workspace = try WorkspaceViewModel(storePath: store.path)
        let connection = RecordedConnection(matching: .contains)
        let session = Self.session(.sqlserver, on: connection)
        defer { SessionStateTracker.shared.forget(sessionID: session.id) }
        workspace.session = session
        workspace.newQueryTab()
        guard case .editor(let document) = workspace.activeTab else {
            Issue.record("No editor")
            return
        }
        document.text = "DELETE FROM t;\nGO 0"
        workspace.transaction.autoCommit = false
        workspace.runFocusedEditor()
        try await until { await !document.results.isEmpty }
        #expect(connection.statements.isEmpty)
        #expect(document.results.count == 1)
    }

    /// The log names the line the message is about.
    @Test func aRefusedRunIsNamedByItsLine() async throws {
        let (_, document) = try await run("SELECT 1;\n  CREATE PROCEDURE p() BEGIN DELETE FROM b; END;", .mysql)
        #expect(document.results.map(\.sql) == ["CREATE PROCEDURE p() BEGIN DELETE FROM b; END;"])
        // The whole reason is shown, and nothing says how many statements the
        // text has.
        let refused = try #require(document.results.first?.id)
        // Open once the run is over, so that it cannot open over the next one.
        #expect(document.shownTab == .error(refused))
        #expect(document.failureNotes(driver: .mysql).isEmpty)
    }

    /// Statements sent as one text are each part of what is approved.
    @Test(arguments: [
        ("DECLARE @id int = 5; SELECT @id; DELETE FROM t WHERE id = @id;", DriverID.sqlserver),
        ("SELECT 1; IF 1 = 0 RETURN; SELECT 2; DROP TABLE t;", .sqlserver),
        ("CREATE FUNCTION f() RETURNS int BEGIN ATOMIC SELECT 1; DELETE FROM t; SELECT 2; END;", .postgres),
        ("DELIMITER //\nCREATE PROCEDURE p() BEGIN SELECT 1; DELETE FROM t; END //", .mysql),
        ("DELIMITER //\nSELECT 1; DELETE FROM t WHERE id = 1 //", .mysql),
    ])
    func productionAsksForEveryStatementOfAText(text: String, driver: DriverID) throws {
        let session = Self.session(driver, on: RecordedConnection(matching: .contains), isProduction: true)
        let statements = try StatementSplitter.split(text, driver: driver).map(\.sql)
        #expect(statements.contains { QueryService.level(of: [$0], on: session) != .safe })
        for word in ["DELETE", "DROP"] where text.contains(word) {
            let asked = statements.filter { QueryService.level(of: [$0], on: session) != .safe }
            #expect(asked.contains { $0.contains(word) })
        }
    }

    @Test func everyRefusalIsTranslatedAndNamesItsLine() throws {
        let reasons: [(SQLStreamError, DriverID)] = [
            (.unmarkedBody(lineNumber: 1234), .mysql), (.unmarkedBody(lineNumber: 1234), .postgres), (.unmarkedBody(lineNumber: 1234), .sqlite),
            (.delimiterWithoutString(lineNumber: 1234), .mysql), (.delimiterWithBackslash(lineNumber: 1234), .mysql),
            (.delimiterInsideStatement(lineNumber: 1234), .mysql), (.batchCount("5", lineNumber: 1234), .sqlserver),
            (.batchSeparatorLine(lineNumber: 1234), .sqlserver), (.copyFromStandardInput(lineNumber: 1234), .postgres),
            (.psqlCommand("d", lineNumber: 1234), .postgres),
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
        #expect((english + vietnamese).allSatisfy { $0.contains("1234:") && !$0.contains("%") })
        #expect(english.last?.contains(#"\d is a psql command"#) == true)
    }
}
