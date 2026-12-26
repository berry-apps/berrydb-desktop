import BerryDriverKit
import BerryDriverSQLite
import BerryDriverTestKit
import Foundation
import SwiftUI
import Testing

@testable import BerryCore
@testable import BerryUI

/// Where a result's rows came from decides whether Save for Replay is
/// offered: rows stored with an artifact complete with a duration of zero
/// and were not run on this connection, so there is no run to keep.
@MainActor
@Suite("EditorResult origin")
struct EditorResultTests {
    private func sqliteSession() async throws -> Session {
        DriverRegistry.register(SQLiteDriver.self)
        let path = NSTemporaryDirectory() + "berry-editor-result-\(UUID().uuidString).sqlite"
        FileManager.default.createFile(atPath: path, contents: nil)
        return try await ConnectionManager().open(.sqlite(path: path))
    }

    private func run(_ sql: String, on session: Session) async throws -> EditorResult {
        let document = EditorDocument(title: "Run", text: sql)
        document.run(.all, on: session)
        while document.isRunning { try await Task.sleep(nanoseconds: 10_000_000) }
        return try #require(document.results.last)
    }

    @Test func snapshotResultHasSnapshotOrigin() async throws {
        let document = EditorDocument(title: "Reopened", text: "SELECT 1")

        document.loadSnapshotResults([(sql: "SELECT 1", columns: ["a"], rows: [["1"]])])
        let result = try #require(document.results.last)
        await result.buffer.waitUntilFinished()

        #expect(result.origin == .snapshot)
        // The stored rows complete like a run, with a duration of zero, so
        // the statistics alone do not tell the two apart.
        #expect(result.buffer.stats?.duration == .zero)
        #expect(!result.offersSaveForReplay)
    }

    @Test func runResultHasRunOriginAndOffersSaveForReplay() async throws {
        let session = try await sqliteSession()

        let result = try await run("SELECT 1", on: session)

        #expect(result.origin == .run)
        #expect(result.buffer.stats != nil)
        #expect(result.offersSaveForReplay)
        await session.connection.close()
    }

    @Test func failedRunOffersNoSaveForReplay() async throws {
        let session = try await sqliteSession()

        let result = try await run("SELECT * FROM no_such_table", on: session)

        #expect(result.origin == .run)
        #expect(result.buffer.stats == nil)
        #expect(!result.offersSaveForReplay)
        await session.connection.close()
    }
}

/// A statement that failed has a tab of its own, which opens at once.
@MainActor
@Suite("Failed statement in an editor tab")
struct FailedStatementTests {
    func session(on connection: any DriverConnection) -> Session {
        Session(
            id: UUID(), profileID: nil, isProduction: false, config: ConnectionConfig(driver: .sqlite, name: "shop"),
            connection: connection, capabilities: Capabilities(transactions: true, explain: true), dialect: SQLiteDialect(),
            driverDisplayName: "SQLite", tunnel: nil, recordHistory: false
        )
    }

    func sqlite() async throws -> Session { session(on: try await SQLiteDriver().connect(.sqlite(path: ":memory:"))) }

    func run(
        _ sql: String, in document: EditorDocument, on session: Session, at place: SourceLocation = #_sourceLocation
    ) async {
        document.text = sql
        document.run(.all, on: session)
        await wait(at: place) { await !document.isRunning }
    }

    func wait(at place: SourceLocation = #_sourceLocation, until condition: @escaping @Sendable () async -> Bool) async {
        do { try await until { await condition() } } catch { Issue.record(error, sourceLocation: place) }
    }

    @Test func aFailedStatementHasItsOwnTab() async throws {
        let document = EditorDocument(title: "One")
        await run("SELECT * FROM custmers", in: document, on: try await sqlite())
        let failed = try #require(document.failedResult)
        #expect(failed.failure?.message == "no such table: custmers")
        #expect(document.shownTab == .error(failed.id))
        #expect(document.resultSets.isEmpty)
        #expect(document.failureNotes(driver: .sqlite).isEmpty)
        // It can stand behind another tab.
        let start = String(repeating: "x", count: 200)
        #expect(document.announcement(of: QueryFailure(message: start + start)) == "Error, One: \(start). Line 1, column 15")
    }

    /// The results before it stay, and what is open afterwards is up to the
    /// user, until the next failure.
    @Test func theFailureOpensAfterAnEarlierResult() async throws {
        let session = try await sqlite(), document = EditorDocument(title: "Three")
        let script = "SELECT 1; SELCT 2; SELECT 3;"
        await run(script, in: document, on: session)
        #expect(document.shownTab == document.failedResult.map { .error($0.id) })
        #expect(document.resultSets.map(\.result.sql) == ["SELECT 1"])
        #expect(document.notRunCount == 1)
        #expect(document.failureNotes(driver: .sqlite) == ["Statement 2 of 3", "The statement before it ran.", "1 statement was not run."])

        let first = ResultTabKey.result(try #require(document.resultSets.first?.result.id))
        for chosen in [.message, .summary, first] {
            document.pane.selected = chosen
            #expect(document.shownTab == chosen)
        }
        document.pane = ResultPaneState(selected: .message, subTab: .info, isCollapsed: true)
        await run(script, in: document, on: session)
        #expect(document.shownTab == document.failedResult.map { .error($0.id) })
        #expect(!document.pane.isCollapsed)

        await run("SELECT 1; SELECT 3", in: document, on: session)
        #expect(document.failedResult == nil)
        #expect(document.notRunCount == 0)
        #expect(document.shownTab == document.resultSets.first.map { .result($0.result.id) })
    }

    /// By its own words, however long, and not by a comment above it. The
    /// name is there twice, so there is no line to show.
    @Test func theNoteNamesTheStatement() async throws {
        let document = EditorDocument(title: "Commented")
        await run("SELECT 1;\n/* names */ -- of all\nSELECT id,\n  name FROM customers UNION SELECT 1, 2 FROM customers", in: document, on: try await sqlite())
        #expect(document.failureNotes(driver: .sqlite) == [
            "Statement 2 of 2: SELECT id, name FROM customers UNION SELECT 1, 2 FROM customers",
            "The statement before it ran.",
        ])
    }

    @Test func aMessageOfMegabytesIsCutAndSaysSo() {
        let limit = QueryErrorView.shownLimit
        let whole = String(repeating: "é", count: limit)
        #expect(QueryErrorView.shown(of: whole).text == whole)
        #expect(QueryErrorView.shown(of: whole).cut == nil)
        let cut = QueryErrorView.shown(of: whole + "é")
        #expect(cut.text == whole + "…")
        #expect(cut.cut == L("The first \(limit) of \(limit + 1) characters are shown. Copying takes the whole message."))
    }

    /// With and without rows before the row that cannot be computed.
    @Test(arguments: [3_000, 1])
    func rowsBeforeTheFailureKeepTheirTab(failingRow: Int) async throws {
        let document = EditorDocument(title: "Rows")
        document.autoLimit = nil
        await run("""
            WITH RECURSIVE n(i) AS (SELECT 1 UNION ALL SELECT i + 1 FROM n WHERE i < \(failingRow))
            SELECT abs(-9223372036854775807 - (i = \(failingRow))) FROM n
            """, in: document, on: try await sqlite())
        let failed = try #require(document.failedResult)
        #expect(!failed.buffer.columns.isEmpty)
        #expect(document.shownTab == .error(failed.id))
        #expect(document.resultSets.map(\.result.id) == (failingRow > 1 ? [failed.id] : []))
        #expect((failed.buffer.rowCount > 0) == (failingRow > 1))
    }

    /// The panel shows every part, and a copy for somebody else has them all
    /// with the statement, but no password.
    @Test func thePartsOfAnErrorAreShownAndCopied() {
        var fields = ServerErrorFields()
        (fields.code, fields.detail) = ("23505", "Key (id)=(7) already exists.")
        fields.context = "SQL statement \"CREATE ROLE bob PASSWORD 'x9'\"\nPL/pgSQL function f()"
        (fields.schema, fields.table, fields.constraint) = ("sales", "orders", "orders_pkey")
        let sql = "ALTER ROLE ann PASSWORD 'hunter2'"
        let failure = QueryFailure(DriverError.queryFailed(message: "duplicate key near 'hunter2'", code: nil, fields: fields))
            .masked(in: sql, driver: .postgres)
        let shown = """
            duplicate key near '\(SQLSecretRedactor.mask)'
            \(L("Detail")): Key (id)=(7) already exists.
            \(L("Table")): sales.orders
            \(L("Constraint")): orders_pkey
            \(L("Code")): 23505
            """
        #expect(QueryErrorView(failure: failure).text(withMore: false) == shown)
        #expect(QueryErrorView(failure: failure).text(withMore: true) == shown + "\n\(L("Context")): "
            + "SQL statement \"CREATE ROLE bob PASSWORD '\(SQLSecretRedactor.mask)'\"\nPL/pgSQL function f()")
        let copied = QueryErrorView(failure: failure, statement: (sql, .postgres, "PostgreSQL")).textWithStatement ?? ""
        #expect(copied.hasPrefix("PostgreSQL\n\nALTER ROLE ann PASSWORD "))
        #expect(copied.contains("orders_pkey") && copied.contains("PL/pgSQL"))
        #expect(!copied.contains("hunter2"))
    }

    /// The driver puts the name before the message, which reads twice beside
    /// the code.
    @Test func aNameBeforeTheMessageIsTheCodeOnly() {
        var fields = ServerErrorFields()
        fields.code = "ValidationException"
        let failure = QueryFailure(DriverError.queryFailed(message: "ValidationException: Unexpected token", code: 400, fields: fields))
        #expect(QueryErrorView(failure: failure).text(withMore: true) == "Unexpected token\n\(L("Code")): ValidationException")
    }

    @Test func theGradeOfSQLServerIsBehindMore() {
        var fields = ServerErrorFields()
        (fields.severity, fields.state, fields.procedure, fields.procedureLine) = (16, 1, "dbo.add_order", 4)
        let failure = QueryFailure(DriverError.queryFailed(message: "m", code: 50000, fields: fields))
        #expect(failure.parts.map { $0.label } == [L("Procedure"), L("Code")])
        let expected = [
            "m", "\(L("Procedure")): dbo.add_order, line 4", "\(L("Code")): 50000", "\(L("Severity")): 16", "\(L("State")): 1",
        ]
        #expect(QueryErrorView(failure: failure).text(withMore: true) == expected.joined(separator: "\n"))
    }

    /// In a statement a function ran, whatever the part that quotes it and
    /// the language of the server.
    @Test(arguments: [
        "SQL statement \"CREATE ROLE bob PASSWORD 'x9'\"", "SQL-Anweisung »CREATE ROLE bob PASSWORD 'x9'«",
        "l'instruction SQL « CREATE ROLE bob PASSWORD 'x9' »", "CREATE ROLE bob PASSWORD 'x9'",
    ])
    func noPartShowsAPassword(quoted: String) throws {
        var fields = ServerErrorFields()
        (fields.detail, fields.hint, fields.context, fields.internalQuery) = (quoted, quoted, quoted, quoted)
        let failure = QueryFailure(DriverError.queryFailed(message: quoted, code: nil, fields: fields))
            .masked(in: "SELECT add_login('bob')", driver: .postgres)
        let text = QueryErrorView(failure: failure).text(withMore: true)
        #expect(!text.contains("x9"))
        #expect(text.components(separatedBy: SQLSecretRedactor.mask).count == 6)
        #expect(text.contains("bob"))
    }

    /// Without the word that makes it a password, which another part has.
    @Test func aPasswordFromAFunctionIsMaskedInTheMessage() {
        var fields = ServerErrorFields()
        fields.internalQuery = "CREATE ROLE bob PASSWORD 'x9'"
        let failure = QueryFailure(DriverError.queryFailed(message: "near 'x9'", code: nil, fields: fields))
        #expect(failure.masked(in: "SELECT add_login('bob')", driver: .postgres).message == "near '\(SQLSecretRedactor.mask)'")
    }

    @Test func aGeneralCodeOfSQLiteIsLeftOut() async throws {
        let document = EditorDocument(title: "Code")
        await run("SELECT * FROM custmers", in: document, on: try await sqlite())
        #expect(document.failedResult?.failure?.parts.isEmpty == true)
    }

    // MARK: The place of the error

    /// The line and column of the last failure, and the word marked there.
    private func place(in document: EditorDocument) -> [String] {
        document.failurePlace.map { ["\($0.line):\($0.column ?? 0)", $0.marked] } ?? []
    }

    /// In the text of the editor, with statements before it on the same line
    /// and letters of one, two and four bytes.
    @Test(arguments: [
        ("SELCT 1", ["1:1", "SELCT"]),
        ("SELECT 'Hà Nội 😀';\r\n\tSELECT 'e\u{301}😀', nmae FROM t", ["2:15", "nmae"]),
        ("SELECT 1; SELECT 2;\n\n-- one\nSELECT id\n  FROM t x WHERE x.nmae = 1; SELECT 3", ["5:18", "x.nmae"]),
        ("SELECT * FROM custmers", ["1:15", "custmers"]),
        ("INSERT INTO t (id, nmae) VALUES (1, 2)", ["1:20", "nmae"]),
        // SQLite names no place, as for a column missing in a view.
        ("UPDATE t SET \"nmae\" = 2", []),
        ("CREATE TABLE u (email); CREATE VIEW list AS SELECT email FROM u; DROP TABLE u; CREATE TABLE u (id); SELECT email FROM list", []),
        // Named twice, so the server's name does not tell which.
        ("SELECT * FROM custmers JOIN main.t ON 1 UNION SELECT * FROM custmers", []),
        ("INSERT INTO t VALUES (1), (1)", []),
    ] as [(String, [String])])
    func theWordTheServerStoppedAtIsMarked(script: String, expected: [String]) async throws {
        let session = try await sqlite(), document = EditorDocument(title: "Place")
        await run("CREATE TABLE t (id INTEGER PRIMARY KEY)", in: document, on: session)
        await run(script, in: document, on: session)
        #expect(document.failedResult != nil)
        #expect(place(in: document) == expected)
        await run("SELECT 1", in: document, on: session)
        #expect(document.failurePlace == nil)
    }

    /// The row limit is behind the last word, and SQLite then says `near
    /// "LIMIT"`, which is nowhere in the text.
    @Test func anUnfinishedStatementIsMarkedAtItsEnd() async throws {
        let session = try await sqlite(), document = EditorDocument(title: "Unfinished")
        await run("SELECT 1;\nSELECT * FROM sqlite_master WHERE ;", in: document, on: session)
        #expect(document.failedResult?.failure?.message.contains("LIMIT") == true)
        #expect(place(in: document) == ["2:29", "WHERE"])
        #expect(document.failurePlace?.addition == "LIMIT 1000")
        document.autoLimit = nil
        await run("SELECT * FROM sqlite_master WHERE", in: document, on: session)
        #expect(place(in: document) == ["1:29", "WHERE"])
        #expect(document.failurePlace?.addition == nil)
    }

    @Test func aSelectionAndAPlanKeepThePlaceInTheText() async throws {
        let session = try await sqlite(), document = EditorDocument(title: "Part")
        document.text = "SELECT 1;\nSELECT 'é', 2; SELECT nmae"
        document.run(.current(selection: (document.text as NSString).range(of: "2; SELECT nmae")), on: session)
        await wait { await !document.isRunning }
        #expect(place(in: document) == ["2:13", "2"])
        document.run(.current(selection: (document.text as NSString).range(of: "SELECT nmae")), on: session)
        await wait { await !document.isRunning }
        #expect(place(in: document) == ["2:23", "nmae"])

        document.cursorLocation = document.text.utf16.count
        document.explain(on: session)
        await wait { await !document.isRunning }
        #expect(document.failedResult?.origin == .plan)
        #expect(place(in: document) == ["2:23", "nmae"])
    }

    /// A long line is cut on both sides of the word, a tab is one character
    /// wide, and a line with a password is not copied.
    @Test func theLineIsShortAndCanBeCopied() throws {
        func excerpt(_ sql: String, at offset: Int) throws -> ErrorExcerpt {
            var fields = ServerErrorFields()
            fields.place = .scalar(offset)
            let failure = QueryFailure(DriverError.queryFailed(message: "m", code: nil, fields: fields))
            let statement = try #require(try StatementSplitter.split(sql, driver: .postgres).first)
            return try #require(ErrorExcerpt(failure, of: statement, sent: statement.sql, in: sql, driver: .postgres))
        }
        #expect(try excerpt("SELECT\n\ta,\t+ nmae,\tb", at: 14).text == "a, + nmae, b\n     ^^^^\nLine 2, column 7")
        let filler = String(repeating: "x", count: 50_000)
        let long = try excerpt("SELECT '\(filler)', nmae, '\(filler)'", at: 50_012)
        #expect(long.place == "Line 1, column 50012")
        #expect(long.marked == "nmae")
        #expect((long.before.count, long.after.count) == (61, 61))
        #expect(long.before.hasPrefix("…") && long.after.hasSuffix("…"))
        #expect(try excerpt("ALTER ROLE ann PASWORD x PASSWORD 'hunter2'", at: 16).text == "Line 1, column 16")
        #expect(try excerpt("SELECT 'a\nb", at: 8).marked == "'a")
    }

    /// A line can hold a part of another statement.
    @Test(arguments: [
        ("SELCT 1; ALTER ROLE ann PASSWORD 'hunter2'", false), ("ALTER ROLE ann PASSWORD 'hunter2'; SELCT 1", false),
        ("ALTER ROLE ann PASSWORD\n'hunter2'; SELCT 1", false), ("ALTER ROLE ann PASSWORD 'hunter2';\nSELCT 1", true),
        ("SELCT 1; -- ALTER ROLE ann PASSWORD 'hunter2'", false), ("SELCT 1\nWHERE password = 'hunter2'", true),
    ])
    func aLineWithThePasswordOfANeighbourIsNotShown(script: String, isShown: Bool) throws {
        let statement = try #require(try StatementSplitter.split(script, driver: .postgres).first { $0.sql.hasPrefix("SELCT") })
        var fields = ServerErrorFields()
        fields.place = .scalar(1)
        let failure = QueryFailure(DriverError.queryFailed(message: "m", code: nil, fields: fields))
        let excerpt = try #require(ErrorExcerpt(failure, of: statement, sent: statement.sql, in: script, driver: .postgres))
        #expect(excerpt.hasLine == isShown && excerpt.marked == (isShown ? "SELCT" : ""))
        #expect(!excerpt.text.contains("hunter2"))
    }

    @Test func theNoteOfAStatementHasNoPassword() async throws {
        let document = EditorDocument(title: "Role")
        await run("SELECT 1; ALTER ROLE ann PASSWORD 'hunter2'", in: document, on: try await sqlite())
        #expect(document.failureNotes(driver: .sqlite)
            == ["Statement 2 of 2: ALTER ROLE ann PASSWORD '\(SQLSecretRedactor.mask)'", "The statement before it ran."])
    }

    @Test func anEditedTextIsNamed() async throws {
        let document = EditorDocument(title: "Edited")
        await run("SELECT * FROM custmers", in: document, on: try await sqlite())
        #expect(document.failureNotes(driver: .sqlite).isEmpty)
        document.text = "\n" + document.text
        #expect(document.failureNotes(driver: .sqlite) == [L("The line is counted in the text as it was run.")])
    }

    /// Everything on the panel, in its order, is in both copies.
    @Test func aCopyHoldsAllThatIsShown() async throws {
        let document = EditorDocument(title: "Copy")
        await run("SELECT 1; SELECT * FROM custmers; SELECT 2", in: document, on: try await sqlite())
        var fields = ServerErrorFields()
        (fields.detail, fields.context) = ("d", "c")
        let view = QueryErrorView(
            failure: QueryFailure(DriverError.queryFailed(message: "m", code: nil, fields: fields)), place: document.failurePlace, title: "t",
            notes: document.failureNotes(driver: .sqlite), statement: ("SELECT 1", .sqlite, "SQLite")
        )
        let place = "SELECT 1; SELECT * FROM custmers; SELECT 2\n                        ^^^^^^^^\nLine 1, column 25"
        let end = "Statement 2 of 3\nThe statement before it ran.\n1 statement was not run."
        #expect(view.text(withMore: false) == "t\nm\n\(place)\nDetail: d\n\(end)")
        #expect(view.textWithStatement == "SQLite\n\nSELECT 1\n\nt\nm\n\(place)\nDetail: d\nContext: c\n\(end)")
    }

    /// Thousands of characters, first without a space to break at.
    private func longDetail() -> ServerErrorFields {
        let unbroken = String(repeating: "abcdefghij", count: 600), words = String(repeating: "words of it ", count: 300)
        var fields = ServerErrorFields()
        (fields.code, fields.detail) = ("23505", "Key (note)=(\(unbroken)) already exists. \(words)")
        return fields
    }

    func views(in view: NSView) -> [NSView] { [view] + view.subviews.flatMap(views) }

    /// It scrolls, can be selected, and leaves the buttons in the pane.
    @Test func aLongDetailStaysInThePane() async throws {
        let failure = QueryFailure(DriverError.queryFailed(message: "duplicate key", code: nil, fields: longDetail()))
        let pane = CGSize(width: 480, height: 200)
        _ = try await ViewSnapshot.picture(of: QueryErrorView(failure: failure, statement: ("SELECT 1", nil, nil)), size: pane) { view in
            let scroll = try #require(views(in: view).lazy.compactMap { $0 as? NSScrollView }.first)
            let content = try #require(scroll.documentView)
            #expect(content.frame.width <= pane.width && content.frame.height > 10 * pane.height, "\(content.frame)")
            let shown = views(in: content).filter { !$0.frame.isEmpty }
            let right = shown.map { $0.convert($0.bounds, to: content).maxX }.max() ?? 0
            #expect(right <= pane.width, "\(right)")
            // Seen on macOS 27: a text that can be selected has a view that
            // takes the keyboard.
            if #available(macOS 26, *) {
                #expect(shown.contains { $0.acceptsFirstResponder && $0.frame.height > 10 * pane.height })
            }
            content.scroll(NSPoint(x: 0, y: content.bounds.maxY))
            #expect(scroll.documentVisibleRect.maxY > content.bounds.maxY - 1)
        }
    }

    @Test func aLostConnectionIsNoErrorOfTheStatement() async throws {
        let lost = RecordedConnection(matching: .contains, replies: [.fails("SELECT", with: DriverError.connectionLost("closed"))])
        let document = EditorDocument(title: "Lost")
        await run("SELECT 1", in: document, on: session(on: lost))
        let failure = try #require(document.failedResult?.failure)
        #expect(failure.isConnectionLost)
        #expect(failure.parts.isEmpty)
        #expect(document.announcement(of: failure) == "\(L("Connection lost")), Lost: closed")
        #expect(QueryErrorView(failure: failure).text(withMore: true) == L("The connection to the server was lost. Connect again to go on.") + "\nclosed")
    }

    /// Nothing is to be connected again after a server that answered.
    @Test func anAnswerThatLeavesAWriteOpenIsNoLostConnection() {
        let answered = QueryFailure(DriverError.writeOutcomeUnknownAfterServerError)
        #expect(!answered.isConnectionLost)
        #expect(answered.message == DriverError.writeOutcomeUnknownAfterServerError.localizedDescription)
        #expect(answered.advice == nil)
        // One that got no answer is about the connection, which comes back
        // without the person.
        let unanswered = QueryFailure(DriverError.writeOutcomeUnknown)
        #expect(!unanswered.isConnectionLost && unanswered.isAboutConnection)
    }

    @Test func aStoppedStatementHasNoErrorTab() async throws {
        let stuck = HeldStatement()
        let session = self.session(on: RecordedConnection(matching: .contains, hold: stuck.hold))
        let document = EditorDocument(title: "Stopped", text: "SELECT 1; SELECT 2; SELECT 3")
        document.pane = ResultPaneState(selected: .summary, isCollapsed: true)
        document.run(.all, on: session)
        await wait { await !document.results.isEmpty }
        document.cancel()
        stuck.release()
        await wait { await !document.isRunning }
        #expect(document.results.map(\.buffer.state) == [.cancelled])
        #expect(document.failedResult == nil)
        #expect(document.shownTab == .summary)
        #expect(document.pane.isCollapsed)
        #expect(document.notRunCount == 2)
        #expect(document.count(of: .cancelled) == 1)
        #expect(document.count(of: .complete) == 0)
    }

    /// In both ways the menu runs a text, with and without Auto-commit.
    @Test(arguments: [true, false])
    func aRunFromTheMenuOpensTheFailure(autoCommit: Bool) async throws {
        try await UnsavedWorkFixture.with { fixture in
            try await fixture.connect(fixture.profile("menu"))
            let document = try fixture.newEditor(typing: "SELECT 1; SELECT * FROM custmers")
            fixture.workspace.transaction.autoCommit = autoCommit
            fixture.workspace.runFocusedEditor()
            await wait { await document.failedResult != nil }
            await wait { await !document.isRunning }
            #expect(document.shownTab == document.failedResult.map { .error($0.id) })
        }
    }

    @Test(arguments: ["en", "vi"])
    func theTextsAreTranslated(language: String) throws {
        let file = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Sources/Resources/\(language).lproj/Localizable.strings")
        let strings = try #require(NSDictionary(contentsOf: file) as? [String: String])
        for key in [
            "Error", "Show the error", "Not run", "Stopped", "Results", "Copy", "Statement %lld of %lld", "1 statement was not run.",
            "%lld statements were not run.", "The statement before it ran.", "The %lld statements before it ran.",
            "The first %lld of %lld characters are shown. Copying takes the whole message.",
            "Connection lost", "Detail", "Hint",
            "Table", "Column", "Constraint", "Data Type", "Code", "More", "Context", "Internal Query", "Copy Error", "Copy Message",
            "Copy Error and Statement", "Copy options", "The connection to the server was lost. Connect again to go on.",
            "Go to Statement", "Move the cursor there", "Line %@, column %@", "Line %@", "Procedure", "%@, line %@", "Severity", "State", "The line is counted in the text as it was run.",
            "The server stopped after this word, so something may be missing here. BerryDB added %@ at the end; choose No limit to send only what you wrote.",
        ] {
            #expect(strings[key] != nil, "\(key)")
        }
    }

    // MARK: Pictures, saved only on request (`ViewSnapshot`)

    private func picture(
        _ name: String, _ document: EditorDocument, on session: Session, height: CGFloat = 420, looks: [ViewSnapshot.Look] = [.light],
        atEnd: Bool = false
    ) async throws {
        func scrollViews(in view: NSView) -> [NSScrollView] {
            ((view as? NSScrollView).map { [$0] } ?? []) + view.subviews.flatMap(scrollViews)
        }
        try await ViewSnapshot.write(
            "error-\(name)", size: CGSize(width: 700, height: height), looks: looks,
            prepare: { view in
                guard atEnd, let content = scrollViews(in: view).last?.documentView else { return }
                content.scroll(NSPoint(x: 0, y: content.isFlipped ? content.bounds.maxY : 0))
            },
            EditorTabView(document: document, session: session, confirmReread: { $0() })
        )
    }

    @Test(.enabled(if: ViewSnapshot.folder != nil))
    func pictures() async throws {
        let session = try await sqlite(), document = EditorDocument(title: "Pictures")
        await run("SELECT * FROM custmers", in: document, on: session)
        try await picture("single", document, on: session, looks: ViewSnapshot.Look.allCases)
        await run("SELECT * FROM customers WHERE", in: document, on: session)
        try await picture("unfinished", document, on: session, looks: ViewSnapshot.Look.allCases)
        let cities = String(repeating: "Hà Nội, ", count: 900), joins = String(repeating: "JOIN sqlite_master USING (name) ", count: 40)
        await run("SELECT 'Đặng Thị Hằng', '\(cities)' AS city, x.nmae, 1, 2, 3 FROM sqlite_master x \(joins)", in: document, on: session)
        try await picture("long-line", document, on: session)
        await run("SELECT * FROM custmers", in: document, on: session)
        // The smallest pane.
        try await picture("small", document, on: session, height: 240)
        document.text += " -- edited"
        try await picture("edited", document, on: session, looks: ViewSnapshot.Look.allCases)

        await run("""
            SELECT 1 AS id;
            -- Everybody who bought something this year
            SELECT first_name, last_name, email FROM custmers WHERE last_order >= '2026-01-01' ORDER BY last_name, first_name LIMIT 50;
            SELECT 3; SELECT 4
            """, in: document, on: session)
        try await picture("script", document, on: session, looks: ViewSnapshot.Look.allCases)
        document.pane.selected = .message
        try await picture("script-message", document, on: session, looks: ViewSnapshot.Look.allCases)
        document.pane.selected = .summary
        try await picture("script-summary", document, on: session)
        await run("SELECT 'Hà Nội 😀';\n\n-- the older ones\nUPDATE sqlite_master\n   SET \"nmae\" = '\(String(repeating: "Đặng, ", count: 30))'\n\n WHERE id = 1;\nSELECT 2", in: document, on: session)
        try await picture("whole-statement", document, on: session, height: 560, looks: ViewSnapshot.Look.allCases)

        let stuck = HeldStatement()
        let held = self.session(on: RecordedConnection(matching: .contains, hold: stuck.hold))
        document.text = "SELECT 1; SELECT 2; SELECT 3"
        document.run(.all, on: held)
        await wait { await !document.results.isEmpty }
        document.cancel()
        stuck.release()
        await wait { await !document.isRunning }
        document.pane.selected = .summary
        try await picture("stopped-summary", document, on: session)

        await run(String(repeating: "SELECT 1; ", count: 200) + "SELCT 2; SELECT 3", in: document, on: session)
        try await picture("after-200-results", document, on: session)

        let long = "ERROR: invalid input " + String(repeating: "value 'Oakmont' in column city, ", count: 60)
        for (name, message) in [("long", long), ("very-long", String(repeating: long, count: 500))] {
            let connection = RecordedConnection(matching: .contains, replies: [
                .fails("SELECT", with: DriverError.queryFailed(message: message, code: nil)),
            ])
            await run("SELECT * FROM t", in: document, on: self.session(on: connection))
            try await picture(name, document, on: session, atEnd: name == "very-long")
        }

        var duplicate = ServerErrorFields()
        duplicate.code = "23505"
        duplicate.detail = "Key (email)=(ann@example.com) already exists."
        (duplicate.schema, duplicate.table, duplicate.constraint) = ("public", "customers", "customers_email_key")
        var column = ServerErrorFields()
        column.code = "42703"
        column.hint = "Perhaps you meant to reference the column \"customers.name\"."
        column.place = .scalar(8)
        var inFunction = ServerErrorFields()
        inFunction.code = "22012"
        inFunction.context = "PL/pgSQL function share(integer) line 3 at RETURN"
        inFunction.internalQuery = "SELECT 100 / n"
        var graded = ServerErrorFields()
        (graded.severity, graded.state, graded.place) = (16, 1, .word("", line: 1))
        for (name, error) in [
            ("duplicate", DriverError.queryFailed(
                message: "duplicate key value violates unique constraint \"customers_email_key\"", code: nil, fields: duplicate
            )),
            ("hint", .queryFailed(message: "column \"nmae\" does not exist", code: nil, fields: column)),
            ("in-function", .queryFailed(message: "division by zero", code: nil, fields: inFunction)),
            ("server-line", .queryFailed(message: "Divide by zero error encountered.", code: 8134, fields: graded)),
            ("lost", .connectionLost("PostgreSQL client error: serverClosedConnection")),
            ("long-detail", .queryFailed(message: "duplicate key value violates unique constraint \"notes_key\"", code: nil, fields: longDetail())),
        ] {
            let connection = RecordedConnection(matching: .contains, replies: [.fails("SELECT", with: error)])
            await run("SELECT 1", in: document, on: self.session(on: connection))
            try await picture(name, document, on: session, looks: ViewSnapshot.Look.allCases)
        }
        try await ViewSnapshot.write(
            "error-more", size: CGSize(width: 700, height: 200),
            QueryErrorView(
                failure: QueryFailure(DriverError.queryFailed(message: "division by zero", code: nil, fields: inFunction)),
                statement: ("", nil, nil), showsMore: true
            )
        )

        document.text = "SELECT * FROM custmers"
        let failing = self.session(on: RecordedConnection(matching: .contains, replies: [.fails("EXPLAIN")]))
        document.explain(on: failing)
        await wait { await document.failedResult != nil }
        try await picture("explain", document, on: session)

        try await ViewSnapshot.write(
            "error-of-a-query-tab", size: CGSize(width: 700, height: 200),
            QueryErrorView(message: "Query failed: E11000 duplicate key error collection: shop.customers index: _id_ dup key: { _id: 7 }")
        )
    }
}
