@testable import BerryCore
import BerryDriverKit
import BerryDriverMySQL
import BerryDriverSQLite
import BerryDriverTestKit
import Foundation
import Testing

@testable import BerryUI

/// A new table set up in the Import CSV tab: what is taken from the file, what
/// can be changed, and what is said before anything is written.
@MainActor
@Suite("New table from a CSV file")
struct ImportCSVNewTableTests {
    private let english: Bundle

    init() throws { english = try ExternalToolFixture.english() }

    /// `body` gets the tab with `text` as `Customers 2026.csv` and New Table
    /// chosen, once the types are found.
    private func open(
        _ text: String, on driver: DriverID = .postgres, existing: [SchemaObject] = [], characterSet: String? = nil,
        _ body: @MainActor (ImportCSVModel, ImportCSVNewTable) async throws -> Void
    ) async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("ImportCSVNewTable-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let url = folder.appendingPathComponent("Customers 2026.csv")
        try Data(text.utf8).write(to: url)
        let model = ImportCSVModel(driver: driver, objects: { existing }, characterSet: { characterSet })
        model.open(url)
        await model.reading?.value
        model.chooseNewTable(schemas: ["audit", "public"])
        let table = try #require(model.newTable)
        await table.profiling?.value
        await table.characterSetReading?.value
        try await body(model, table)
    }

    private func blocking(_ model: ImportCSVModel) -> [String] {
        model.notes(bundle: english).filter(\.isBlocking).map(\.text)
    }

    @Test func theFileNamesTheTableAndItsColumns() async throws {
        try await open("ID,First Name,order\n1,An,00123\n2,,x\n") { model, table in
            #expect(table.name == "customers_2026")
            #expect(table.schema == "public")
            #expect(table.columns.map(\.name) == ["id", "first_name", "order_"])
            #expect(table.design.columns.map(\.type) == ["bigint", "text", "text"])
            #expect(model.canImport)
            #expect(model.mapping.map(\.tableColumn) == ["id", "first_name", "order_"])
            guard case .create(let design) = model.mode else {
                Issue.record("expected a new table, got \(model.mode)")
                return
            }
            #expect(design.name == "customers_2026")
            #expect(model.notes(bundle: english).isEmpty)
        }
    }

    /// Nothing is read then, so nothing may look as if it were.
    @Test func aFileWithOnlyAHeaderIsNotReadForTypes() async throws {
        try await open("id,name\n") { model, _ in
            #expect(!model.isReadingTypes)
            #expect(!model.canImport)
            #expect(blocking(model)
                == ["The file has one row, which is taken as the header, so there is nothing to import."])
        }
        try await open("id,name\n1,An\n") { model, table in
            #expect(!model.isReadingTypes)
            table.readTypes(of: model.rows, nullMarker: "", after: .seconds(60))
            #expect(model.isReadingTypes)
            table.stop()
        }
    }

    @Test func everythingCanBeChangedBeforehand() async throws {
        try await open("id,name,on\n1,An,true\n2,Chi,false\n") { model, table in
            #expect(model.mapping.last?.isTruthValue == true)
            table.columns[0].isKey = true
            table.columns[1].name = "full_name"
            table.columns[1].isNullable = false
            table.columns[2].chosenKind = .text
            #expect(model.canImport)
            #expect(table.design.columns.map(\.isPrimaryKey) == [true, false, false])
            #expect(table.design.columns.map(\.isNullable) == [false, false, true])
            #expect(table.design.columns.last?.type == "text")
            #expect(model.mapping.last?.isTruthValue == false)
            table.columns[2].isIncluded = false
            #expect(table.design.columns.map(\.name) == ["id", "full_name"])
            #expect(model.mapping.map(\.csvIndex) == [0, 1])
            #expect(model.targets == ["id", "full_name", nil])
        }
    }

    /// The statement that is shown is the one that runs, so it says so there.
    @Test func aNarrowDatabaseIsMadeUpForInTheStatement() async throws {
        let file = "id,note\n1,An\n"
        try await open(file, on: .mysql, characterSet: "latin1") { model, table in
            #expect(table.design.columns.map(\.type) == ["bigint", "text CHARACTER SET utf8mb4"])
            #expect(model.mapping.map(\.catalogType) == ["bigint", "text"])
            let sql = try table.design.statements(driver: .mysql, dialect: MySQLDialect()).joined()
            #expect(sql.contains("`note` text CHARACTER SET utf8mb4"))
        }
        try await open(file, on: .mysql, characterSet: "utf8mb4") { _, table in
            #expect(table.design.columns.map(\.type) == ["bigint", "text"])
        }
    }

    /// Each choice is checked against every value before anything is created.
    @Test func aChoiceThatLosesAValueNamesIt() async throws {
        try await open("a,b\n1,5\n2,\nn/a,6\n") { model, table in
            table.columns[0].chosenKind = .wholeNumber
            #expect(blocking(model)
                == ["Line 4: “n/a” in the column “a” does not fit the type bigint. Choose another type, such as text."])
            #expect(!model.canImport)
            table.columns[0].chosenKind = nil
            table.columns[1].isKey = true
            #expect(blocking(model) == ["Line 3 has no value for the column “b”, which does not take NULL."])
            // A text can be empty and still be a value.
            table.columns[1].chosenKind = .text
            #expect(blocking(model).isEmpty)
        }
        try await open("a\n\(String(repeating: "x", count: 500))\n", on: .sqlserver) { model, table in
            #expect(model.canImport)
            table.columns[0].isKey = true
            #expect(blocking(model).first?.contains("longer than the 450 characters") == true)
        }
    }

    @Test func namesAreCheckedBeforehand() async throws {
        let existing = [
            SchemaObject(kind: .view, name: "Orders", database: "public"), SchemaObject(kind: .table, name: "log", database: "audit"),
            SchemaObject(kind: .function, name: "total", database: "public"),
        ]
        try await open("a,b\n1,2\n", existing: existing) { model, table in
            table.name = "Orders"
            #expect(blocking(model).first?.hasPrefix("“Orders” exists already") == true)
            for free in ["orders", "total"] {
                table.name = free
                #expect(model.canImport, "\(free)")
            }
            table.name = "log"
            #expect(model.canImport)
            table.schema = "audit"
            #expect(!model.canImport)
            table.name = " "
            table.columns[0].name = ""
            #expect(blocking(model) == ["The new table needs a name.", "The column for “a” needs a name."])
            table.name = "t"
            table.columns[0].name = "B"
            // PostgreSQL keeps two names apart that differ in case.
            #expect(model.canImport)
            table.columns[0].name = "b"
            #expect(blocking(model) == ["Two columns are called “b”."])
            table.columns[0].isIncluded = false
            table.columns[1].isIncluded = false
            #expect(blocking(model) == ["The new table needs a column."])
        }
    }

    /// Whether such a name is free on the other engines is for the server's
    /// settings to say, and SQL Server gives a table no name that a procedure
    /// has.
    @Test func aNameThatMayBeTakenIsRefusedElsewhere() async throws {
        let existing = [SchemaObject(kind: .table, name: "Orders"), SchemaObject(kind: .procedure, name: "total")]
        for (driver, isTotalFree) in [(DriverID.mysql, true), (.sqlite, true), (.sqlserver, false)] {
            try await open("a,b\n1,2\n", on: driver, existing: existing) { model, table in
                table.schema = nil
                table.name = "orders"
                #expect(!model.canImport)
                table.name = "total"
                #expect(model.canImport == isTotalFree)
                table.name = "t"
                table.columns[0].name = "B"
                #expect(blocking(model) == ["Two columns are called “b”."])
            }
        }
    }

    @Test func aFileWithoutAHeaderGetsNumberedColumns() async throws {
        try await open("5,An\n6,Chi\n") { model, table in
            #expect(!model.hasHeader)
            #expect(table.columns.map(\.name) == ["column_1", "column_2"])
            #expect(model.notes(bundle: english).contains { !$0.isBlocking && $0.text.contains("numbered") })
            #expect(model.rows?.count == 2)
            model.hasHeader = true
            await table.profiling?.value
            #expect(table.columns.map(\.name) == ["_5", "an"])
            #expect(model.canImport)
        }
    }

    /// The types are those of the values as they are stored.
    @Test func aChoiceAboutTheFileIsFollowedByTheTypes() async throws {
        try await open("a,b\n1,'=x\nnone,'=y\n") { model, table in
            #expect(table.kind(of: 0) == .text)
            model.nullMarker = "none"
            // Until the file is read again, nothing is known about it.
            #expect(!model.canImport)
            await table.profiling?.value
            #expect(table.kind(of: 0) == .wholeNumber)
            #expect(model.canImport)
        }
    }

    @Test func anotherTargetPutsTheNewTableAside() async throws {
        try await open("a\n1\n") { model, _ in
            let column = ColumnInfo(name: "a", declaredType: "int", isNullable: true, defaultValue: nil, isPrimaryKey: false)
            await model.choose(SchemaObject(kind: .table, name: "t", database: "public")) { _ in [column] }
            #expect(model.newTable == nil)
            #expect(model.mode == .add)
            #expect(model.targets == ["a"])
        }
    }

    // MARK: In a workspace

    /// `body` gets a workspace without tables, and its Import CSV tab about to
    /// make the table `people`.
    private func inWorkspace(
        _ body: @MainActor (WorkspaceViewModel, ImportCSVModel, Session) async throws -> Void
    ) async throws {
        DriverRegistry.register(SQLiteDriver.self)
        let manager = ConnectionManager()
        let session = try await manager.open(.sqlite(path: ":memory:"))
        let vm = try WorkspaceViewModel(storePath: ":memory:")
        vm.session = session
        vm.catalog = SchemaCatalog(session: session)
        #expect(vm.importableTables().isEmpty)
        #expect(vm.canImportCSV)
        vm.openTool(.importCSV)
        let model = try #require(vm.csvImport)
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("people \(UUID().uuidString.prefix(4)).csv")
        defer { try? FileManager.default.removeItem(at: url) }
        try Data("id,ok\n1,true\n2,false\n".utf8).write(to: url)
        model.open(url)
        await model.reading?.value
        model.chooseNewTable(schemas: vm.availableSchemas)
        await model.newTable?.profiling?.value
        model.newTable?.name = "people"
        try await body(vm, model, session)
        vm.disconnect()
        await manager.close(session.id)
    }

    /// A database without tables can be imported into, and the table is shown.
    @Test func theTableIsMadeFilledAndOpened() async throws {
        try await inWorkspace { vm, model, _ in
            let design = try #require(model.newTable).design
            #expect(vm.creationText(of: design).hasPrefix("CREATE TABLE"))

            vm.startCSVImport(presenter: nil)
            try await until { await model.outcome != nil }

            #expect(model.outcome?.kind == .done, "\(model.outcome?.text ?? "")")
            #expect(vm.importableTables().map(\.name) == ["people"])
            guard case .table(let state)? = vm.activeTab else {
                Issue.record("the table is not in front")
                return
            }
            #expect(state.object.name == "people")
            // It exists because of the import, which is no problem to report.
            #expect(model.notes().isEmpty)
            #expect(!model.canImport)
            state.buffer.cancel()
        }
    }

    @Test func aTableThatWasRemovedIsNotSaidToBeThere() async throws {
        try await inWorkspace { vm, model, session in
            for try await _ in session.connection.execute("CREATE TABLE people (id INT)") {}
            let left = SchemaObject(kind: .table, name: "people")
            model.run { _ in ImportOutcome(text: "", kind: .failed, leftTable: left) }
            try await until { await model.outcome != nil }

            await vm.removeTableLeftByImport(left, presenter: RecordingToolPrompter(.declined))
            #expect(model.outcome?.leftTable == left)
            #expect(!model.canImport)
            await vm.removeTableLeftByImport(left, presenter: RecordingToolPrompter(.approved(typed: nil)))
            #expect(model.outcome == nil)
            #expect(vm.importableTables().isEmpty)
            #expect(model.canImport)
        }
    }

    /// Imports one row into the new table `t` of a MySQL server.
    private func importIntoNewTable(
        _ replies: [RecordedConnection.Reply]
    ) async throws -> (outcome: ImportOutcome, logged: String?) {
        let connection = RecordedConnection(
            matching: .contains, replies: [.noTransactionIsOpen(.mysql)] + replies,
            tableStats: TableStats(
                estimatedRowCount: 0, sizeBytes: 0, engine: "InnoDB", engineSupportsTransactions: true, comment: nil
            )
        )
        let vm = try WorkspaceViewModel(storePath: ":memory:")
        let session = Session(
            id: UUID(), profileID: UUID(), isProduction: false, config: ConnectionConfig(driver: .mysql, name: "Shop"),
            connection: connection, capabilities: Capabilities(transactions: true), dialect: MySQLDialect(),
            driverDisplayName: "MySQL", tunnel: nil, recordHistory: false
        )
        vm.session = session
        defer { SessionStateTracker.shared.forget(sessionID: session.id) }
        let object = SchemaObject(kind: .table, name: "t")
        let design = TableDesign(name: "t", columns: [ColumnDesign(name: "a", type: "text")])

        let outcome = await vm.runImport(
            records: [CSVParser.Record(line: 2, fields: ["x"])], from: .init(name: "t.csv"), into: object,
            mapping: [.init(csvIndex: 0, tableColumn: "a")], mode: .create(design), presenter: nil
        )

        let logged = try #require(vm.store).recentWorkspaceActions(profileID: vm.activeProfileID)
        return (outcome, logged.first?.description)
    }

    private static let stays = "The new table was created and is still there, since this server saves a CREATE TABLE at once. Remove it before you import the file again."
    private static let mayStay = "The server may have created the table all the same. Look for it before you import the file again."

    /// MySQL saves the table before the rows, and cannot take it back.
    @Test func aTableThatStaysIsSaidToAndCanBeRemoved() async throws {
        let refused = DriverError.queryFailed(message: "refused", code: nil)
        let (outcome, logged) = try await importIntoNewTable([.fails("INSERT", with: refused)])
        #expect(outcome.kind == .failed)
        #expect(outcome.leftTable?.name == "t")
        #expect(outcome.text.contains("refused"))
        #expect(outcome.text.contains(L(String.LocalizationValue(Self.stays))))
        #expect(logged == #"CSV import of 1 rows from "t.csv" into "t", creating it: failed at line 2, rows imported: 0"#)
    }

    /// Stopped, or without a connection, while the server made the table.
    @Test func aCreationWithoutAnAnswerIsNotCalledUndone() async throws {
        let stopped = try await importIntoNewTable([.fails("CREATE TABLE", with: DriverError.cancelled)])
        #expect(stopped.outcome.kind == .cancelled)
        #expect(stopped.outcome.leftTable?.name == "t")
        #expect(stopped.outcome.text.hasSuffix(L(String.LocalizationValue(Self.stays))))
        #expect(stopped.logged?.hasSuffix("the table stays") == true)

        let lost = try await importIntoNewTable([
            .fails("CREATE TABLE", with: DriverError.connectionLost("gone")), .fails("SELECT *", with: DriverError.notConnected),
        ])
        #expect(lost.outcome.kind == .failed)
        #expect(lost.outcome.leftTable == nil)
        #expect(lost.outcome.text.hasSuffix(L(String.LocalizationValue(Self.mayStay))))
        #expect(lost.logged?.hasSuffix("the table may stay") == true)
    }

    @Test(arguments: ["en", "vi"])
    func messagesAreTranslated(language: String) throws {
        let file = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Sources/Resources/\(language).lproj/Localizable.strings")
        let strings = try #require(NSDictionary(contentsOf: file) as? [String: String])
        for key in [
            "New table",
            "Reading every row to find the types…",
            "The suggested types fit every value: all %lld rows were read. Numbers that start with 0 stay text.",
            "The column takes NULL",
            "Whole number",
            "Decimal number",
            "Floating point number",
            "True or false",
            "Date and time",
            "Date and time with offset",
            "This statement creates the table before the rows are added:",
            "Remove Table…",
            "The new table needs a name.",
            "The new table needs a column.",
            "“%@” exists already, and an import never replaces a table. Choose another name, or choose the table as the target.",
            "The column for “%@” needs a name.",
            "Two columns are called “%@”.",
            "Line %lld: “%@” in the column “%@” does not fit the type %@. Choose another type, such as text.",
            "Line %lld has no value for the column “%@”, which does not take NULL.",
            "Line %lld: the text in the column “%@” is longer than the %lld characters that a key can have.",
            "The first row holds a number or a date, so it is imported as a row and the columns are numbered. If it holds names, turn on “First row is header”.",
            "The table does not exist yet. It is created with %lld column(s), then the rows are added.",
            "The new table was created and is still there, since this server saves a CREATE TABLE at once. Remove it before you import the file again.",
            "The table was not created.",
            Self.mayStay,
            "Saving…", "Comparing with the table and saving…",
        ] {
            #expect(strings[key] != nil, "\(key)")
        }
    }
}

/// A new table that an import leaves behind, as the workspace sees it.
@MainActor
@Suite("CSV file into a new table, workspace on MySQL and MariaDB", .serialized, .enabled(if: !TestServer.mysqlFamily.isEmpty))
struct MySQLCSVNewTableWorkspaceTests {
    /// Stop cancels the task that lists the tables again.
    @Test(arguments: TestServer.mysqlFamily)
    func aTableLeftByAStoppedImportIsListed(server: TestServer) async throws {
        DriverRegistry.register(MySQLDriver.self)
        let manager = ConnectionManager()
        let session = try await manager.open(ConnectionConfig(
            driver: .mysql, name: "MySQL", host: server.host, port: server.port, username: server.username,
            password: server.password, database: server.database
        ))
        let vm = try WorkspaceViewModel(storePath: ":memory:")
        vm.session = session
        vm.catalog = SchemaCatalog(session: session)
        let name = "berry_left_\(UUID().uuidString.prefix(8).lowercased())"
        let design = TableDesign(name: name, columns: [ColumnDesign(name: "a", type: "text")])
        let outcome = await Task {
            await vm.runImport(
                records: (2...4).map { CSVParser.Record(line: $0, fields: ["x"]) }, from: .init(name: "t.csv"),
                into: SchemaObject(kind: .table, name: name), mapping: [.init(csvIndex: 0, tableColumn: "a")],
                mode: .create(design), batchSize: 1, presenter: nil,
                onProgress: { _ in withUnsafeCurrentTask { $0?.cancel() } }
            )
        }.value
        #expect(outcome.kind == .cancelled)
        let listed = vm.importableTables().first { $0.name == name }
        #expect(listed != nil)
        #expect(outcome.leftTable == listed)
        for try await _ in session.connection.execute("DROP TABLE IF EXISTS \(name)") {}
        vm.disconnect()
        await manager.close(session.id)
    }
}
