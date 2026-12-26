@testable import BerryCore
import BerryDriverKit
import BerryDriverSQLite
import BerryDriverTestKit
import Foundation
import SwiftUI
import Testing

@testable import BerryUI

/// Values for the parameters of an editor tab, from the fields to the
/// statement that runs, on SQLite.
@MainActor
@Suite("Parameters in the editor")
struct EditorParameterTests {
    /// Approves, and keeps what it was asked.
    private final class Asked: WritePrompter, @unchecked Sendable {
        private let lock = NSLock()
        private var kept: [WritePrompt] = []
        var prompts: [WritePrompt] { lock.withLock { kept } }

        func present(_ prompt: WritePrompt) async -> WritePromptAnswer {
            lock.withLock { kept.append(prompt) }
            return .approved(typed: prompt.expectedTypedName)
        }
    }

    private let path = NSTemporaryDirectory() + "berry-editor-parameters-\(UUID().uuidString).sqlite"

    private func withSession(isProduction: Bool = false, _ body: (Session) async throws -> Void) async throws {
        DriverRegistry.register(SQLiteDriver.self)
        FileManager.default.createFile(atPath: path, contents: nil)
        defer { try? FileManager.default.removeItem(atPath: path) }
        let manager = ConnectionManager()
        let session = try await manager.open(.sqlite(path: path, name: "Parameters"), isProduction: isProduction)
        var failure: (any Error)?
        do {
            for sql in [
                "CREATE TABLE people (id INTEGER, name TEXT)",
                "INSERT INTO people VALUES (1, 'O''Brien; --'), (2, 'An'), (3, ''), (4, NULL)",
            ] {
                for try await _ in session.connection.execute(sql) {}
            }
            try await body(session)
        } catch {
            failure = error
        }
        await manager.close(session.id)
        if let failure { throw failure }
    }

    private func run(
        _ document: EditorDocument, _ mode: EditorDocument.RunMode = .all, on session: Session,
        asking prompter: any WritePrompter = Asked()
    ) async throws {
        document.run(mode, on: session, presenter: prompter)
        try await until { await !document.isRunning }
    }

    private func ids(_ document: EditorDocument) -> [[String?]] {
        document.results.map { $0.buffer.rows.map { $0.first?.displayString } }
    }

    private func names(_ text: String, _ driver: DriverID) -> [String] {
        EditorParameters.places(in: text, driver: driver).names
    }

    @Test func aParameterHasOneField() {
        #expect(names("SELECT :a, :b, :a; SELECT :a, :c", .postgres) == [":a", ":b", ":c"])
        #expect(names("SELECT ?, ?; SELECT ?", .mysql) == ["?1", "?2", "?3"])
        #expect(names("SELECT ?5, ?; SELECT ?", .sqlite) == ["?5", "?6", "?7"])
        #expect(names("SELECT now()::date, '10:30' -- :x", .postgres).isEmpty)
        // It is not known which engine will read the text.
        #expect(EditorParameters.places(in: "SELECT :a", driver: nil).names.isEmpty)
    }

    /// A value would not help there, so the panel says why in place of a
    /// field.
    @Test func aStatementThatTakesNoValuesHasNoField() {
        let refused: [(text: String, names: [String], refusal: ParameterRefusal)] = [
            ("SELECT :a;\nCREATE TABLE t AS SELECT :b", [":a"],
             ParameterRefusal(reason: .statement(lead: "CREATE"), driver: .sqlite, lineNumber: 2)),
            ("SELECT * FROM t WHERE id = ?", [], ParameterRefusal(reason: .engine, driver: .dynamodb, lineNumber: 1)),
            ("SELECT :a\nGO\n:setvar city Oslo", [":a"],
             ParameterRefusal(reason: .clientCommand(":setvar"), driver: .sqlserver, lineNumber: 3)),
        ]
        for (text, names, refusal) in refused {
            let parameters = EditorParameters()
            parameters.show(EditorParameters.places(in: text, driver: refusal.driver))
            #expect(parameters.names == names, "\(text)")
            #expect(parameters.refusal == refusal, "\(text)")
            parameters.show(EditorParameters.places(in: "SELECT 1", driver: refusal.driver))
            #expect(parameters.refusal == nil)
        }
    }

    @Test func eachRoundOfABatchHasTheValues() throws {
        let text = "INSERT INTO t VALUES (:a); INSERT INTO u VALUES (:b)\nGO 3\nSELECT 1"
        let statements = try StatementSplitter.split(text, driver: .sqlserver)
        let parameters = EditorParameters()
        parameters.inputs = [":a": ParameterInput(text: "x"), ":b": ParameterInput(text: "y")]
        let values = try parameters.values(for: statements, in: text, driver: .sqlserver)
        #expect(values.ofStatements.map { $0.map(\.name) } == [[":a"], [":b"], [":a"], [":b"], [":a"], [":b"], []])
        #expect(values.shown.map(\.name) == [":a", ":b"])
    }

    @Test func aTextWithQuotesIsFoundAsAText() async throws {
        try await withSession { session in
            let document = EditorDocument(title: "Query", text: "SELECT id FROM people WHERE name = :name")
            document.parameters.inputs[":name"] = ParameterInput(text: "O'Brien; --")
            try await run(document, on: session)
            #expect(ids(document) == [["1"]])
            // An empty text is a value, and NULL another one.
            document.parameters.inputs[":name"] = ParameterInput(text: "")
            try await run(document, on: session)
            #expect(ids(document) == [["3"]])
            document.text = "SELECT id FROM people WHERE name IS :name"
            document.parameters.inputs[":name"] = ParameterInput(isNull: true)
            try await run(document, on: session)
            #expect(ids(document) == [["4"]])
        }
    }

    /// The statement has only the name of a parameter, so nothing else tells
    /// that a word of the error is its value, here also the name of a table.
    @Test(arguments: [false, true])
    func theAssistantIsNotToldTheValueInAnError(keepsOwnText: Bool) async throws {
        let refusal = "customer orders is blocked"
        let reader = TabReader(names: ["orders", "people"], language: .sql(.sqlite), access: TabAccess(keepsOwnText: keepsOwnText))
        try await withSession { session in
            let trigger = "CREATE TRIGGER refuse BEFORE INSERT ON people BEGIN SELECT RAISE(ABORT, '\(refusal)'); END"
            for try await _ in session.connection.execute(trigger) {}
            let document = EditorDocument(title: "Query", text: "INSERT INTO people (name) VALUES (:name)")
            document.parameters.inputs[":name"] = ParameterInput(text: "orders")
            try await run(document, on: session)
            let result = try #require(document.results.first)
            #expect(result.failure?.message.contains(refusal) == true)
            let said = TabFacts(document, reader).part(limit: 20_000).text
            #expect(said.contains("It failed: ") && !said.contains("orders"), "\(said)")

            // As a plan that failed, and as one whose rollback is in doubt.
            var plan = PlanResult(statement: result.sql, session: session)
            for reading in [nil, .notMeasured(MeasurementNotice(.refused(refusal)))] as [PlanResult.Reading?] {
                plan.reading = reading
                let kept = TabFacts(plan, result.buffer, step: nil, sentWith: result.parameters, reader).part(limit: 20_000).text
                #expect(kept.contains(reading == nil ? "It failed: " : "There is no plan."), "\(kept)")
                #expect(!kept.contains("orders"), "\(kept)")
            }
        }
        // Without the value it is the name of the table, which stays.
        #expect(reader.error(refusal, of: "INSERT INTO people (name) VALUES (:name)").contains("orders"))
    }

    @Test func nothingRunsWithoutEveryValue() async throws {
        try await withSession { session in
            let document = EditorDocument(
                title: "Query", text: "DELETE FROM people; SELECT id FROM people WHERE id = :id AND name = :name"
            )
            let asked = Asked()
            document.parameters.inputs[":id"] = ParameterInput(type: .integer, text: "one")
            try await run(document, on: session, asking: asked)

            #expect(document.results.isEmpty)
            #expect(asked.prompts.isEmpty)
            #expect(document.parameters.problems == [":id": .doesNotFit(.integer), ":name": .missing])
            #expect(document.parameters.fieldToFill == ":id")
            // The mark of a field goes with the first change to it.
            document.parameters.inputs[":id"]?.text = "1"
            #expect(document.parameters.problems == [":name": .missing])

            document.text = "SELECT count(*) FROM people"
            try await run(document, on: session)
            #expect(ids(document) == [["4"]])
        }
    }

    @Test func eachStatementGetsItsOwnValues() async throws {
        try await withSession { session in
            let text = "SELECT id FROM people WHERE id = ?; SELECT id FROM people WHERE id = ? OR id = :id;\nSELECT :id"
            let document = EditorDocument(title: "Query", text: text)
            document.parameters.show(EditorParameters.places(in: text, driver: .sqlite))
            for (name, value) in ["?1": "1", "?2": "2", ":id": "3"] {
                document.parameters.inputs[name] = ParameterInput(type: .integer, text: value)
            }
            try await run(document, on: session)
            #expect(ids(document) == [["1"], ["2", "3"], ["3"]])
            #expect(document.results.map { $0.parameters.map(\.name) } == [["?1"], ["?1", ":id"], [":id"]])

            // The second one alone still has the second value.
            let second = (text as NSString).range(of: "SELECT id FROM people WHERE id = ? OR id = :id")
            try await run(document, .current(selection: second), on: session)
            #expect(ids(document) == [["2", "3"]])
        }
    }

    @Test func anotherBarePlaceDropsTheValuesOfAll() {
        let parameters = EditorParameters()
        parameters.show(EditorParameters.places(in: "SELECT ?, :a", driver: .sqlite))
        parameters.inputs = ["?1": ParameterInput(text: "x"), ":a": ParameterInput(text: "y")]
        parameters.show(EditorParameters.places(in: "SELECT ?, ?, :a", driver: .sqlite))
        #expect(parameters.inputs == [":a": ParameterInput(text: "y")])
        // A name that is typed again has the value it had.
        parameters.show(EditorParameters.places(in: "SELECT 1", driver: .sqlite))
        #expect(parameters.names.isEmpty)
        #expect(parameters.inputs[":a"]?.text == "y")
    }

    /// An open quote or a lost connection hides the places for a while.
    @Test func bareValuesComeBackWithTheirPlaces() {
        let parameters = EditorParameters()
        let text = "SELECT ?, ?"
        parameters.show(EditorParameters.places(in: text, driver: .sqlite))
        let filled = ["?1": ParameterInput(text: "x"), "?2": ParameterInput(text: "y")]
        parameters.inputs = filled
        let edits: [(String, DriverID?)] = [("SELECT ', ?", .sqlite), (text, nil), ("SELECT ?, ?, ?", .sqlite)]
        for (passing, driver) in edits {
            parameters.show(EditorParameters.places(in: passing, driver: driver))
            #expect(parameters.inputs.isEmpty, "\(passing)")
            parameters.show(EditorParameters.places(in: text, driver: .sqlite))
            #expect(parameters.inputs == filled, "\(passing)")
        }
    }

    private func shown(_ inputs: [String: ParameterInput]) -> [String: String] {
        inputs.compactMapValues(\.text)
    }

    /// What is typed for `b = ?` stays with it while others come and go, and
    /// one that never had a value is empty, so nothing runs.
    @Test func aBareValueStaysWithTheCodeBeforeIt() throws {
        let parameters = EditorParameters()
        func show(_ text: String) { parameters.show(EditorParameters.places(in: text, driver: .sqlite)) }
        show("UPDATE t SET a = ?, b = ? WHERE id = ?")
        parameters.inputs = ["?1": ParameterInput(text: "1"), "?2": ParameterInput(text: "2"), "?3": ParameterInput(text: "3")]
        #expect(parameters.subjects == ["?1": "a =", "?2": "b =", "?3": "id ="])
        show("UPDATE t SET b = ? WHERE id = ?")
        #expect(shown(parameters.inputs) == ["?1": "2", "?2": "3"])
        parameters.inputs["?1"] = ParameterInput(text: "20")

        let text = "UPDATE t SET b = ?, c = ? WHERE id = ?"
        show(text)
        #expect(shown(parameters.inputs) == ["?1": "20", "?3": "3"])
        let statements = try StatementSplitter.split(text, driver: .sqlite)
        #expect(throws: ValuesMissing.self) { try parameters.values(for: statements, in: text, driver: .sqlite) }
        #expect(parameters.problems == ["?2": .missing])

        // Undone up to the first text, `a` has its value again and `b` the
        // latest one.
        show("UPDATE t SET a = ?, b = ? WHERE id = ?")
        #expect(shown(parameters.inputs) == ["?1": "1", "?2": "20", "?3": "3"])
        // Two places that change sides take their values along.
        show("UPDATE t SET b = ?, a = ? WHERE id = ?")
        #expect(shown(parameters.inputs) == ["?1": "20", "?2": "1", "?3": "3"])
    }

    /// The text is read once for all places of the caret, and again when it or
    /// the engine is another one. What nobody waits for any more is not read.
    @Test func theTextIsReadForTheLatestCaret() async {
        let reader = EditorTextReader()
        let text = "SELECT 1; SELECT 22"
        #expect(await reader.statement(at: 3, in: text, driver: .sqlite) == NSRange(location: 0, length: 8))
        #expect(await reader.statement(at: 15, in: text, driver: .sqlite) == NSRange(location: 10, length: 9))
        #expect(await reader.statement(at: 15, in: "SELECT 1, 'a'; SELECT 22", driver: .sqlite) == NSRange(location: 15, length: 9))
        let batches = "SELECT 1\nGO\nSELECT 2"
        #expect(await reader.statement(at: 3, in: batches, driver: .sqlite) == NSRange(location: 0, length: 20))
        #expect(await reader.statement(at: 3, in: batches, driver: .sqlserver) == NSRange(location: 0, length: 8))
        #expect(await reader.places(in: "SELECT :id", driver: .sqlite)?.names == [":id"])

        let late = Task { () -> Bool in
            withUnsafeCurrentTask { $0?.cancel() }
            let range = await reader.statement(at: 3, in: text, driver: .sqlite)
            let places = await reader.places(in: "SELECT :id", driver: .sqlite)
            return range == nil && places == nil
        }
        #expect(await late.value)
    }

    /// In a list, or behind the same code, nothing tells one place from
    /// another once the text before them is edited.
    @Test func aBareValueOfAnUncertainPlaceIsDropped() {
        let edits: [(before: String, after: String)] = [
            ("INSERT INTO t (a, b) VALUES (?, ?)", "INSERT INTO t (b, a) VALUES (?, ?)"),
            ("SELECT * FROM t WHERE a IN (?, ?)", "SELECT * FROM t WHERE b IN (?, ?)"),
            ("SELECT * FROM t WHERE id = ? OR id = ?", "SELECT * FROM u WHERE id = ? OR id = ?"),
            ("SELECT * FROM t WHERE id = ? OR id = ?", "SELECT * FROM t WHERE id = ?"),
            ("SELECT * FROM t WHERE a + b = ? OR ? = c", "SELECT * FROM t WHERE c + b = ? OR ? = c"),
        ]
        for (before, after) in edits {
            let parameters = EditorParameters()
            parameters.show(EditorParameters.places(in: before, driver: .sqlite))
            let filled = ["?1": ParameterInput(text: "x"), "?2": ParameterInput(text: "y")]
            parameters.inputs = filled
            parameters.show(EditorParameters.places(in: after, driver: .sqlite))
            #expect(parameters.inputs.isEmpty, "\(after)")
            parameters.show(EditorParameters.places(in: before, driver: .sqlite))
            #expect(parameters.inputs == filled, "\(before)")
        }
    }

    @Test func formatKeepsTheBareValues() throws {
        let text = "select a from t where a in (?,?) and t.b>=? limit ?"
        guard case .formatted(let formatted, _) = SQLFormatter.format(text, driver: .sqlite) else {
            Issue.record("The text was not formatted")
            return
        }
        #expect(formatted != text)
        let parameters = EditorParameters()
        parameters.show(EditorParameters.places(in: text, driver: .sqlite))
        let filled = ["?1": ParameterInput(text: "1"), "?2": ParameterInput(text: "2"), "?3": ParameterInput(text: "3"), "?4": ParameterInput(text: "4")]
        parameters.inputs = filled
        parameters.show(EditorParameters.places(in: formatted, driver: .sqlite))
        #expect(parameters.inputs == filled)
        #expect(parameters.subjects == ["?3": "t.b >=", "?4": "LIMIT"])
    }

    /// The list of tables is read again after a run that changed it.
    @Test func aRunWithValuesCanChangeTheSchema() async throws {
        try await withSession { session in
            let document = EditorDocument(title: "Query", text: "SELECT :a")
            document.parameters.inputs[":a"] = ParameterInput(text: "x")
            try await run(document, on: session)
            #expect(!document.mayHaveChangedSchema)
            document.text = "CREATE TABLE made (a TEXT); INSERT INTO made VALUES (:a)"
            try await run(document, on: session)
            #expect(document.mayHaveChangedSchema)
        }
    }

    @Test func theConfirmationShowsTheValues() async throws {
        try await withSession(isProduction: true) { session in
            let document = EditorDocument(title: "Query", text: "DELETE FROM people WHERE name = :name OR id = :id OR id = :id")
            document.parameters.inputs = [
                ":name": ParameterInput(text: "An"), ":id": ParameterInput(isNull: true),
            ]
            let asked = Asked()
            try await run(document, on: session, asking: asked)

            let prompt = try #require(asked.prompts.first)
            #expect(AlertWritePrompter.parameterLines(prompt.parameters).suffix(2) == [":name = “An”", ":id = NULL"])
            #expect(!prompt.operations.isEmpty)
            document.text = "SELECT count(*) FROM people"
            try await run(document, on: session)
            #expect(ids(document) == [["3"]])
        }
    }

    @Test func aLongListOfValuesIsCut() {
        let values = (1...20).map { TypedParameter(name: ":p\($0)", type: .text, value: .text(String(repeating: "x\n", count: 200))) }
        let lines = AlertWritePrompter.parameterLines(values)
        #expect(lines.count == 14)
        #expect(lines.allSatisfy { $0.count < 100 && !$0.contains("\n") })
        #expect(AlertWritePrompter.parameterLines([]).isEmpty)
    }

    @Test func explainAndExportUseTheSameValues() async throws {
        try await withSession { session in
            let document = EditorDocument(title: "Query", text: "SELECT id FROM people WHERE id > :id")
            document.autoLimit = 1
            document.parameters.inputs[":id"] = ParameterInput(type: .integer, text: "1")
            try await run(document, on: session)
            let result = try #require(document.results.first)
            #expect(result.buffer.rowCount == 1)
            #expect(!result.offersSaveForReplay)

            // Typed after the run, so it is not what the rows were read with.
            document.parameters.inputs[":id"]?.text = "3"
            let file = URL(fileURLWithPath: path + ".csv")
            defer { try? FileManager.default.removeItem(at: file) }
            let export = ExportRun(confirmBilledRead: { _ in false })
            export.start(result.exportSource(session: session).rows(everyRow: true), to: ExportDestination(url: file, format: .csv()))
            await export.waitUntilFinished()
            #expect(try String(contentsOf: file, encoding: .utf8) == "id\n2\n3\n4\n")

            document.explain(on: session, presenter: Asked())
            try await until { await !document.isRunning }
            #expect(document.results.first?.buffer.state == .complete)
            document.parameters.inputs[":id"]?.text = nil
            document.explain(on: session, presenter: Asked())
            try await until { await !document.isRunning }
            #expect(document.parameters.problems == [":id": .missing])
        }
    }

    @Test func aStatementThatTakesNoValuesSaysSo() async throws {
        try await withSession { session in
            let document = EditorDocument(title: "Query", text: "SELECT 1;\nCREATE TABLE u AS SELECT :a")
            document.parameters.inputs[":a"] = ParameterInput(text: "x")
            try await run(document, on: session)
            guard case .failed(let message)? = document.results.first?.buffer.state else {
                Issue.record("Nothing says why the statement did not run")
                return
            }
            #expect(message.contains("2") && message.contains("CREATE"))
            #expect(!message.contains("“x”"))
        }
    }

    @Test func theAssistantIsToldThatOnlyTheUserHasTheValues() throws {
        let document = EditorDocument(title: "Query", text: "SELECT :a, :a, :b")
        document.parameters.inputs[":a"] = ParameterInput(text: "private")
        #expect(throws: ParametersForUser.self) { try document.statements(for: .all, driver: .postgres) }
        #expect(ParametersForUser(names: [":a", ":b"]).localizedDescription.contains(":a, :b"))
        document.text = "SELECT 1"
        #expect(try document.statements(for: .all, driver: .postgres) == ["SELECT 1"])
    }

    @Test func theHistoryHasTheTextOnly() async throws {
        try await withSession { session in
            let document = EditorDocument(title: "Query", text: "SELECT :a FROM missing")
            document.parameters.inputs[":a"] = ParameterInput(text: "private")
            try await run(document, on: session)
            #expect(document.results.first?.sql.contains(":a") == true)
            #expect(document.results.first?.sql.contains("private") == false)
        }
    }
}

@MainActor
@Suite("Parameter panel pictures", .enabled(if: ViewSnapshot.folder != nil), .serialized)
struct ParameterPanelPictures {
    private func panel(
        _ text: String, _ inputs: [String: ParameterInput], run: Bool = false, driver: DriverID = .postgres
    ) throws -> some View {
        let parameters = EditorParameters()
        parameters.show(EditorParameters.places(in: text, driver: driver))
        parameters.inputs = inputs
        if run {
            let statements = try StatementSplitter.split(text, driver: .postgres)
            #expect(throws: ValuesMissing.self) { try parameters.values(for: statements, in: text, driver: .postgres) }
        }
        return VStack(spacing: 0) {
            Color.clear
            ParameterPanel(parameters: parameters, text: text, driver: driver)
        }
    }

    @Test func thePanel() async throws {
        let text = "SELECT * FROM orders WHERE city = :city AND total > :smallest_total AND paid = :paid AND day = :day AND at < :until"
        let filled: [String: ParameterInput] = [
            ":city": ParameterInput(text: "Đà Nẵng"), ":smallest_total": ParameterInput(type: .decimal, text: "12.50"),
            ":paid": ParameterInput(type: .boolean, text: "true"), ":day": ParameterInput(type: .date, isNull: true),
        ]
        let wrong: [String: ParameterInput] = [
            ":smallest_total": ParameterInput(type: .integer, text: "12.50"), ":paid": ParameterInput(type: .boolean),
            ":day": ParameterInput(type: .date, text: "31/12/2026"), ":until": ParameterInput(isNull: true),
        ]
        for (name, width) in [("wide", 760.0), ("narrow", 400.0)] {
            let size = CGSize(width: width, height: 170)
            try await ViewSnapshot.write("parameters-\(name)", size: size, panel(text, filled))
            try await ViewSnapshot.write("parameters-\(name)-wrong", size: size, panel(text, wrong, run: true))
        }
        try await ViewSnapshot.write("parameters-one", size: CGSize(width: 760, height: 100), panel("SELECT :id", [:]))
        let unnamed = "UPDATE orders SET city = ?, note = ? WHERE smallest_total BETWEEN ? AND ?"
        try await ViewSnapshot.write("parameters-unnamed", size: CGSize(width: 400, height: 170), panel(unnamed, [:], driver: .mysql))
        let refused: [(String, String, DriverID, Double)] = [
            ("engine", "SELECT * FROM orders WHERE id = ?", .dynamodb, 760),
            ("statement", "SELECT :id;\nCREATE TABLE new_orders AS SELECT * FROM orders WHERE city = :city", .postgres, 760),
            ("table", "DECLARE @day date = :day; SELECT * INTO #today FROM orders WHERE day = @day", .sqlserver, 400),
            ("sqlcmd", ":r setup.sql", .sqlserver, 400),
        ]
        for (name, sql, driver, width) in refused {
            let size = CGSize(width: width, height: 110)
            try await ViewSnapshot.write("parameters-refused-\(name)", size: size, panel(sql, [:], driver: driver))
        }
        try await ViewSnapshot.write("parameters-none", size: CGSize(width: 760, height: 60), panel("SELECT 1", [:]))
    }
}
