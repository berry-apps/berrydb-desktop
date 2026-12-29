@testable import BerryCore
import BerryDriverKit
import BerryDriverMySQL
import BerryDriverPostgres
import BerryDriverTestKit
import BerryStore
import Foundation
import Testing

@testable import BerryUI

/// A CSV import started from the workspace: the one line it leaves in the
/// action log, which the assistant can read, and what its confirmation says.
@MainActor
@Suite("Workspace CSV import", .serialized)
struct WorkspaceCSVImportTests {
    /// Stands for a value of the file, and for the server's message that
    /// quotes it.
    private static let value = "lan.nguyen@example.com"
    private static let duplicate = DriverError.queryFailed(
        message: "duplicate key value: Key (email)=(\(value)) already exists.", code: nil
    )

    private func workspace(
        _ replies: [RecordedConnection.Reply], isProduction: Bool = true
    ) throws -> (WorkspaceViewModel, Session) {
        let vm = try WorkspaceViewModel(storePath: NSTemporaryDirectory() + "berry-csv-\(UUID().uuidString).sqlite")
        let session = Session(
            id: UUID(), profileID: UUID(), isProduction: isProduction,
            config: ConnectionConfig(driver: .postgres, name: "Shop", database: "shop"),
            connection: RecordedConnection(matching: .contains, replies: replies),
            capabilities: Capabilities(transactions: true), dialect: PostgresDialect(),
            driverDisplayName: "PostgreSQL", tunnel: nil, recordHistory: true
        )
        vm.session = session
        return (vm, session)
    }

    private func importTwoRows(_ vm: WorkspaceViewModel, presenter: (any WritePrompter)?) async -> ImportOutcome {
        await vm.runImport(
            records: [
                CSVParser.Record(line: 2, fields: ["an@example.com"]), CSVParser.Record(line: 3, fields: [Self.value]),
            ],
            from: CSVImporter.SourceFile(name: "people.csv", byteCount: 64),
            into: SchemaObject(kind: .table, name: "people", database: "public"),
            mapping: [.init(csvIndex: 0, tableColumn: "email")], batchSize: 100, presenter: presenter
        )
    }

    private func logged(_ vm: WorkspaceViewModel) throws -> [String] {
        try #require(vm.store).recentWorkspaceActions(profileID: vm.activeProfileID)
            .filter { $0.kind == "csv_import" }.map(\.description)
    }

    @Test func aFinishedImportIsLoggedWithoutItsValues() async throws {
        let (vm, session) = try workspace([.noTransactionIsOpen(.postgres)])
        defer { SessionStateTracker.shared.forget(sessionID: session.id) }

        let recorded = try await HistoryRecorder.statements(of: session, control: "SELECT 1") {
            let outcome = await importTwoRows(vm, presenter: RecordingToolPrompter(.approved(typed: nil)))
            #expect(outcome.kind == .done)
        }

        #expect(try logged(vm).allSatisfy {
            $0 == #"CSV import of 2 rows from "people.csv" into "public.people": rows imported: 2"#
        })
        #expect(try !logged(vm).isEmpty)
        #expect(recorded == ["SELECT 1", "SELECT 1"])
    }

    /// The sheet shows the server's message; the log names the line only.
    @Test func aFailedImportIsLoggedByItsLine() async throws {
        let (vm, session) = try workspace([.noTransactionIsOpen(.postgres), .fails(Self.value, with: Self.duplicate)])
        defer { SessionStateTracker.shared.forget(sessionID: session.id) }

        let message = await importTwoRows(vm, presenter: RecordingToolPrompter(.approved(typed: nil)))

        #expect(message.text.contains(Self.value))
        #expect(message.kind == .failed)
        #expect(try logged(vm) == [
            #"CSV import of 2 rows from "people.csv" into "public.people": failed at line 3, rows imported: 0"#,
        ])
    }

    @Test func aDeclinedImportInsertsNothingAndIsLogged() async throws {
        let (vm, session) = try workspace([.noTransactionIsOpen(.postgres)])
        defer { SessionStateTracker.shared.forget(sessionID: session.id) }

        let message = await importTwoRows(vm, presenter: RecordingToolPrompter(.declined))

        #expect(message == ImportOutcome(text: L("Import cancelled. Nothing was imported."), kind: .cancelled))
        #expect(try logged(vm) == [
            #"CSV import of 2 rows from "people.csv" into "public.people": cancelled, rows imported: 0"#,
        ])
        let sent = try #require(session.connection as? RecordedConnection).statements
        #expect(!sent.contains { $0.hasPrefix("INSERT") })
    }

    /// The rows wait for the user's COMMIT, and the log must not call them
    /// saved.
    @Test func anImportInAnOpenTransactionIsLoggedAsNotCommitted() async throws {
        let (vm, session) = try workspace([])
        defer { SessionStateTracker.shared.forget(sessionID: session.id) }
        #expect(await vm.transaction.begin(session: session))

        _ = await importTwoRows(vm, presenter: RecordingToolPrompter(.approved(typed: nil)))

        #expect(try logged(vm) == [
            #"CSV import of 2 rows from "people.csv" into "public.people": rows imported: 2 (not committed yet)"#,
        ])
        #expect(vm.transaction.isActive)
    }

    /// The rows that the refused statement stored are to be seen, although
    /// none is known to be there.
    @Test func anOpenTableIsReadAgainWhenRowsMayHaveStayed() async throws {
        let myISAM = TableStats(
            estimatedRowCount: 0, sizeBytes: 0, engine: "MyISAM", engineSupportsTransactions: false, comment: nil
        )
        let connection = RecordedConnection(
            matching: .contains, replies: [.noTransactionIsOpen(.mysql), .fails(Self.value, with: Self.duplicate)],
            tableStats: myISAM
        )
        let vm = try WorkspaceViewModel(storePath: NSTemporaryDirectory() + "berry-csv-\(UUID().uuidString).sqlite")
        let session = Session(
            id: UUID(), profileID: UUID(), isProduction: false, config: ConnectionConfig(driver: .mysql, name: "Shop"),
            connection: connection, capabilities: Capabilities(transactions: true), dialect: MySQLDialect(),
            driverDisplayName: "MySQL", tunnel: nil, recordHistory: false
        )
        vm.session = session
        defer { SessionStateTracker.shared.forget(sessionID: session.id) }
        vm.openTab(.table(TableTabState(object: SchemaObject(kind: .table, name: "people", database: "public"))))

        let outcome = await importTwoRows(vm, presenter: nil)

        #expect(outcome.kind == .failed)
        try await until { connection.statements.contains { $0.hasPrefix("SELECT * FROM") } }
    }

    @Test func logEntryTellsWhatStaysInTheTable() {
        func entry(_ outcome: Result<CSVImporter.Result, any Error>, isUncommitted: Bool = false) -> String {
            let text = WorkspaceViewModel.importLogEntry(
                file: .init(name: "people.csv"), table: TableRef(name: "people"), rowCount: 300, outcome: outcome,
                isUncommitted: isUncommitted
            )
            let prefix = #"CSV import of 300 rows from "people.csv" into "people": "#
            #expect(text.hasPrefix(prefix))
            #expect(!text.contains(Self.value))
            return String(text.dropFirst(prefix.count))
        }
        let batch = CSVImporter.Failure(line: 102, lastLine: 201, message: Self.duplicate.localizedDescription)

        #expect(entry(.success(.init(insertedRows: 300, failure: nil)), isUncommitted: true)
            == "rows imported: 300 (not committed yet)")
        // A ROLLBACK does not take these out of the table.
        #expect(entry(.success(.init(insertedRows: 300, failure: nil, mayOutliveRollback: true)), isUncommitted: true)
            == "rows imported: 300")
        #expect(entry(.success(.init(insertedRows: 100, failure: batch)))
            == "failed between lines 102 and 201, rows imported: 100")
        let partway = CSVImporter.Failure(
            line: 102, lastLine: 201, message: Self.value, cause: .failedPartway(maximum: 99)
        )
        #expect(entry(.success(.init(insertedRows: 100, failure: partway)))
            == "failed between lines 102 and 201, rows imported: 100 to 199")
        #expect(!entry(.success(.init(insertedRows: 100, failure: partway)), isUncommitted: true).contains("not committed"))
        let unknown = CSVImporter.Failure(line: nil, message: Self.value, cause: .unanswered)
        #expect(entry(.success(.init(insertedRows: 0, failure: unknown))) == "result unknown, rows imported: unknown")
        let sent = CSVImporter.Failure(line: 102, message: Self.value, cause: .unanswered)
        #expect(entry(.success(.init(insertedRows: 100, failure: sent))) == "result unknown at line 102, rows imported: 100")
        let stopped = CSVImporter.Failure(line: nil, message: Self.value, cause: .stopped)
        #expect(entry(.success(.init(insertedRows: 100, failure: stopped))) == "stopped, rows imported: 100")
        #expect(entry(.failure(Self.duplicate), isUncommitted: true) == "failed, rows imported: 0")
        #expect(entry(.failure(CancellationError())) == "cancelled, rows imported: 0")
        #expect(entry(.failure(DriverError.connectionLost(Self.value))) == "connection lost, rows imported: unknown")
        // libSQL reports a COMMIT that got no answer this way.
        #expect(entry(.failure(DriverError.connectionFailed(Self.value))) == "connection lost, rows imported: unknown")
    }

    /// The mode and the counts, and no value of the key.
    @Test func logEntryTellsWhatHappenedToTheRowsThatWereThere() {
        func entry(_ mode: CSVImporter.Mode, _ changes: CSVImporter.Changes?, isUncommitted: Bool = false) -> String {
            let failure = changes == nil
                ? CSVImporter.Failure(line: 2, lastLine: 5, message: Self.value, kind: .duplicateKey) : nil
            let text = WorkspaceViewModel.importLogEntry(
                file: .init(name: "p.csv"), table: TableRef(name: "t"), rowCount: 9, mode: mode,
                outcome: .success(.init(insertedRows: changes == nil ? 0 : 3, failure: failure, changes: changes)),
                isUncommitted: isUncommitted
            )
            #expect(!text.contains(Self.value))
            return String(text.dropFirst(#"CSV import of 9 rows from "p.csv" into "t", "#.count))
        }
        #expect(entry(.update(key: ["id"]), .init(updated: 6), isUncommitted: true)
            == "updating by id: rows added: 3, updated: 6 (not committed yet)")
        #expect(entry(.skip(key: ["a", "b"]), .init(skipped: 6)) == "skipping by a, b: rows added: 3, skipped: 6")
        #expect(entry(.replace, .init(removed: 4)) == "replacing its rows: rows added: 3, deleted before: 4")
        #expect(entry(.replace, .init(isCounted: false)) == "replacing its rows: done, rows changed: unknown")
        #expect(entry(.update(key: ["id"]), nil) == "updating by id: failed between lines 2 and 5, rows imported: 0")
    }

    /// Stopped, refused or failed: that the rows are still there is said.
    @Test func aReplacementThatDoesNotHappenSaysTheRowsAreThere() async throws {
        for (answer, reply) in [
            (WritePromptAnswer.declined, RecordedConnection.Reply.noTransactionIsOpen(.postgres)),
            (.approved(typed: "shop"), .fails("DELETE FROM", with: Self.duplicate)),
        ] {
            let count = RecordedConnection.Reply.rows("SELECT COUNT(*)", columns: ["n"], rows: [[.int(4)]])
            let (vm, session) = try workspace([.noTransactionIsOpen(.postgres), count, reply], isProduction: false)
            defer { SessionStateTracker.shared.forget(sessionID: session.id) }
            let outcome = await vm.runImport(
                records: [CSVParser.Record(line: 2, fields: ["x"])], from: .init(name: "people.csv"),
                into: SchemaObject(kind: .table, name: "people", database: "public"),
                mapping: [.init(csvIndex: 0, tableColumn: "email")], mode: .replace,
                presenter: RecordingToolPrompter(answer)
            )
            #expect(outcome.kind != .done)
            #expect(outcome.text.hasSuffix(L("The rows that were in the table before are unchanged.")))
            let sent = try #require(session.connection as? RecordedConnection).statements
            #expect(!sent.contains { $0.hasPrefix("INSERT") })
        }
    }

    /// What the transaction had done to the rows before is gone as well.
    @Test func aLostTransactionDoesNotLeaveTheRowsUnchanged() async throws {
        let (vm, session) = try workspace([
            .fails("CREATE TEMPORARY TABLE", with: Self.duplicate), .fails("ROLLBACK TO", with: Self.duplicate),
        ])
        defer { SessionStateTracker.shared.forget(sessionID: session.id) }
        #expect(await vm.transaction.begin(session: session))
        let outcome = await vm.runImport(
            records: [CSVParser.Record(line: 2, fields: ["x"])], from: .init(name: "people.csv"),
            into: SchemaObject(kind: .table, name: "people", database: "public"),
            mapping: [.init(csvIndex: 0, tableColumn: "email")], mode: .update(key: ["email"]),
            presenter: RecordingToolPrompter(.approved(typed: nil))
        )
        #expect(outcome.kind == .failed)
        #expect(outcome.text == writeFailureMessage(OpenTransactionLost(cause: Self.duplicate)))
    }

    @Test func theConfirmationNamesTheModeAndWhatIsDeleted() throws {
        func lines(_ mode: CSVImporter.Mode, _ removal: RowImportEstimate.Removal?) throws -> [String] {
            var prompt = WritePrompt(
                level: .safe, operations: [], scriptName: nil, byteCount: nil,
                target: WriteTarget(sessionID: UUID(), connectionName: "", databaseName: "", driver: .postgres),
                protection: ConnectionProtection(isProduction: true)
            )
            prompt.estimate = .rowImport(
                RowImportEstimate(table: "t", rowCount: 5, tableContents: .holdsRows, mode: mode, removal: removal)
            )
            return Array(try WriteEstimateText.lines(for: prompt, bundle: ExternalToolFixture.english()).dropFirst())
        }
        #expect(try lines(.update(key: ["a", "b"]), nil) == [
            "Update by key (a, b): rows with the same key are changed, the others are added.", "The table already holds rows.",
        ])
        #expect(try lines(.skip(key: ["a"]), nil).first
            == "Skip by key (a): rows whose key is in the table are left out, the others are added.")
        let dependents = [
            DependentTable(table: TableRef(database: "public", name: "orders"), effect: .deletesRows),
            DependentTable(table: TableRef(name: "log"), effect: .clearsReference),
        ]
        #expect(try lines(.replace, .init(rowCount: 12, dependents: dependents)) == [
            "Replace the content: every row of the table is deleted, then the rows of the file are added.",
            "Rows that will be deleted: 12", "Rows that refer to them are deleted too, in: public.orders",
            "Rows that refer to them lose the reference, in: log",
        ])
        #expect(try lines(.replace, .init(rowCount: nil, dependents: nil)).suffix(2) == [
            "BerryDB did not count the rows that will be deleted.",
            "The foreign keys could not be read. Rows in other tables may be deleted or changed too.",
        ])
    }

    @Test func theButtonSaysWhatIsApproved() {
        func title(_ mode: CSVImporter.Mode) -> String {
            var prompt = WritePrompt(
                level: .safe, operations: [], scriptName: nil, byteCount: nil,
                target: WriteTarget(sessionID: UUID(), connectionName: "", databaseName: "", driver: .postgres),
                protection: ConnectionProtection(isProduction: true)
            )
            prompt.estimate = .rowImport(RowImportEstimate(table: "t", rowCount: 5, tableContents: .holdsRows, mode: mode))
            return AlertWritePrompter.approvalTitle(for: prompt)
        }
        #expect(title(.replace) == L("Replace Rows"))
        #expect(title(.update(key: ["a"])) == L("Import"))
    }

    /// A refused file is answered in the user's words, and the log names
    /// none of its values.
    @Test func aShortenedBinaryValueIsRefusedByLine() async throws {
        let (vm, session) = try workspace([])
        defer { SessionStateTracker.shared.forget(sessionID: session.id) }
        let message = await vm.runImport(
            records: [CSVParser.Record(line: 2, fields: ["0x01…"])], from: CSVImporter.SourceFile(name: "people.csv"),
            into: SchemaObject(kind: .table, name: "people", database: "public"),
            mapping: [.init(csvIndex: 0, tableColumn: "photo", catalogType: "bytea")], batchSize: 100, presenter: nil
        )
        #expect(message == ImportOutcome(
            text: writeFailureMessage(CSVImporter.IncompleteBinaryValue(line: 2, column: "photo")), kind: .failed
        ))
        #expect(message.text.contains("photo"))
        #expect(try logged(vm) == [
            #"CSV import of 1 rows from "people.csv" into "public.people": failed, rows imported: 0"#,
        ])
        #expect(try #require(session.connection as? RecordedConnection).statements.isEmpty)
    }

    @Test(arguments: ["en", "vi"])
    func binaryValueMessagesAreTranslated(language: String) throws {
        let file = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Sources/Resources/\(language).lproj/Localizable.strings")
        let strings = try #require(NSDictionary(contentsOf: file) as? [String: String])
        for key in [
            "Nothing was pasted: a value for the binary column “%@” is not complete hexadecimal text such as 0x48656C6C6F.",
            "A binary value is typed as complete hexadecimal text, such as 0x48656C6C6F. Nothing was changed.",
            "The cell only names a value that cannot be shown here. Replace the whole text to set a new value. Nothing was changed.",
            "Line %lld: the value for the binary column “%@” is not complete hexadecimal text such as 0x48656C6C6F. An export of an earlier version holds only the start of a long binary value; export the table again. Nothing was imported.",
        ] {
            #expect(strings[key] != nil, "\(key)")
        }
    }

    // MARK: The confirmation

    private func prompt(tableHoldsRows: Bool) async throws -> WritePrompt {
        let row = RecordedConnection.Reply.rows("SELECT *", columns: ["email"], rows: [[.text("a@example.com")]])
        let (vm, session) = try workspace([.noTransactionIsOpen(.postgres)] + (tableHoldsRows ? [row] : []))
        defer { SessionStateTracker.shared.forget(sessionID: session.id) }
        let prompter = RecordingToolPrompter(.declined)
        _ = await importTwoRows(vm, presenter: prompter)
        #expect(prompter.prompts.count == 1)
        return try #require(prompter.prompts.first)
    }

    @Test func theConfirmationNamesTheTableAndTheRowCount() async throws {
        let holdsRows = try await prompt(tableHoldsRows: true)
        let empty = try await prompt(tableHoldsRows: false)
        let path = try #require(berryModuleBundle.path(forResource: "vi", ofType: "lproj"))
        let vietnamese = try #require(Bundle(path: path))

        #expect(holdsRows.level == .typedConfirm(objectName: "shop", reason: .importOnProduction(table: "public.people")))
        #expect(holdsRows.scriptName == "people.csv")
        #expect(try WriteEstimateText.lines(for: holdsRows, bundle: ExternalToolFixture.english()) == [
            "2 row(s) into table “public.people”", "The table already holds rows.",
        ])
        #expect(WriteEstimateText.lines(for: holdsRows, bundle: vietnamese).last == "Bảng đã có dữ liệu.")
        #expect(empty.level == .confirm(.importOnProduction(table: "public.people")))
        #expect(try WriteEstimateText.lines(for: empty, bundle: ExternalToolFixture.english()) == [
            "2 row(s) into table “public.people”", "The table is empty.",
        ])
        #expect(WriteEstimateText.lines(for: empty, bundle: vietnamese) == [
            "2 dòng vào bảng “public.people”", "Bảng đang trống.",
        ])

        var unreadable = empty
        unreadable.estimate = .rowImport(RowImportEstimate(table: "people", rowCount: 2, tableContents: .unknown))
        #expect(try WriteEstimateText.lines(for: unreadable, bundle: ExternalToolFixture.english()).last
            == "The table could not be read, so it may already hold rows.")
        #expect(WriteEstimateText.lines(for: unreadable, bundle: vietnamese).last
            == "Không đọc được bảng nên có thể bảng đã có dữ liệu.")
    }
}
