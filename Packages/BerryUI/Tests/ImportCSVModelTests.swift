import AppKit
import BerryDriverKit
import BerryDriverTestKit
import Foundation
import SwiftUI
import Testing

@testable import BerryCore
@testable import BerryUI

/// What the Import CSV tab says about a file and when it lets the rows be
/// written.
@MainActor
@Suite("Import CSV model", .oneKeyboard)
struct ImportCSVModelTests {
    private func open(_ data: Data, on driver: DriverID = .postgres, _ body: @MainActor (ImportCSVModel) async throws -> Void) async throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("berry-\(UUID().uuidString).csv")
        try data.write(to: url)
        defer { try? FileManager.default.removeItem(at: url) }
        let model = ImportCSVModel(driver: driver)
        model.open(url)
        #expect(model.isReading)
        #expect(!model.isFileReady)
        await model.reading?.value
        #expect(!model.isReading)
        try await body(model)
    }

    private func open(_ text: String, _ body: @MainActor (ImportCSVModel) async throws -> Void) async throws {
        try await open(Data(text.utf8), body)
    }

    /// `columns` are those of a table `t`.
    private func open(
        _ text: String, into columns: [ColumnInfo], on driver: DriverID = .postgres,
        _ body: @MainActor (ImportCSVModel) async throws -> Void
    ) async throws {
        try await open(Data(text.utf8), on: driver) { model in
            await model.choose(SchemaObject(kind: .table, name: "t", database: "public")) { _ in columns }
            try await body(model)
        }
    }

    private func column(_ name: String, _ type: String = "text", isNullable: Bool = true) -> ColumnInfo {
        ColumnInfo(name: name, declaredType: type, isNullable: isNullable, defaultValue: nil, isPrimaryKey: false)
    }

    /// None when they cannot be read.
    private func rows(_ model: ImportCSVModel) -> [CSVParser.Record] {
        guard let next = try? model.rows?.makeReader() else { return [] }
        var rows: [CSVParser.Record] = []
        while let row = try? next() { rows.append(row) }
        return rows
    }

    private func english() throws -> Bundle { try ExternalToolFixture.english() }

    /// The import is a tab, so Return can come from anywhere in the window.
    @Test func returnElsewhereInTheWindowImportsNothing() async throws {
        try await open("name\nAn\n", into: [column("name")]) { model in
            try #require(model.canImport)
            var imports = 0
            let sheet = ImportCSVSheet(model: model, tables: [], loadTarget: { _ in ImportTarget(columns: []) }, onImport: { imports += 1 }, onClose: {})
            let window = WorkspacePanes.openWindow(sheet, size: CGSize(width: 900, height: 560))
            defer { window.close() }
            for _ in 0..<10 {
                window.contentView?.layoutSubtreeIfNeeded()
                try await Task.sleep(for: .milliseconds(20))
            }
            window.makeFirstResponder(nil)
            try WorkspacePanes.press("\r", code: 36, in: window)
            #expect(imports == 0)
        }
    }

    @Test func aFileFromExcelIsReadyToImport() async throws {
        try await open("\u{FEFF}code;name\r\n00123;An\r\n00124;Bình\r\n") { model in
            #expect(model.delimiter == ";")
            #expect(model.sourceColumns == ["code", "name"])
            #expect(rows(model).map(\.fields) == [["00123", "An"], ["00124", "Bình"]])
            #expect(model.notes() == [])
            #expect(model.isFileReady)
            model.hasHeader = false
            #expect(model.rows?.count == 3)
            #expect(model.sourceColumns.count == 2)
        }
    }

    /// Excel leaves out the delimiters of empty cells at the end of a row, so
    /// such a file has to stay importable.
    @Test func shortRowsAreSaidAndStayImportable() async throws {
        try await open("a,b,c\n1,2,3\n4,5\n6\n") { model in
            let notes = try model.notes(bundle: english())
            #expect(notes == [.init(
                text: "Line 3 holds fewer values (2) than the first line (3). Other lines like it: 1. "
                    + "The missing values count as empty fields. If that is not right, correct the file and choose it again.",
                isBlocking: false
            )])
            #expect(model.isFileReady)
        }
    }

    @Test func aValueWithoutAColumnStopsTheImport() async throws {
        try await open("a,b\n1,Hanoi, Vietnam\n") { model in
            let notes = try model.notes(bundle: english())
            #expect(notes == [.init(
                text: "Line 2 holds more values (3) than the first line (2). "
                    + "If the columns in the preview look wrong, choose another delimiter. "
                    + "Otherwise put quotes around the value that contains the delimiter, and choose the file again.",
                isBlocking: true
            )])
            #expect(!model.isFileReady)
            model.choose(delimiter: ";")
            await model.reading?.value
            #expect(model.notes() == [])
            #expect(model.sourceColumns == ["a,b"])
        }
    }

    /// An export of this app protects every text a spreadsheet could run. A
    /// file with an unprotected one was not protected, so its apostrophes are
    /// left alone until the person says otherwise.
    @Test func theApostropheOfAnExportIsLeftOut() async throws {
        try await open("phone,n\n\"'+84 90\",-5\n\"''=x\",1\n'tis,2\n") { model in
            #expect(model.file?.protectedValueCount == 2)
            #expect(model.removesFormulaProtection)
            let expected = [["+84 90", "-5"], ["'=x", "1"], ["'tis", "2"]]
            #expect(model.previewRows == expected)
            #expect(rows(model).map(\.fields) == expected)
            #expect(rows(model).map(\.line) == [2, 3, 4])
            model.removesFormulaProtection = false
            #expect(rows(model).first?.fields == ["'+84 90", "-5"])
        }
        try await open("phone\n'+84 90\n+84 91\n") { model in
            #expect(model.file?.protectedValueCount == 1)
            #expect(!model.removesFormulaProtection)
            #expect(rows(model).map(\.fields) == [["'+84 90"], ["+84 91"]])
        }
        // A choice of the person outlasts another reading of the same file.
        try await open("phone\n'+84 90\n") { model in
            #expect(model.removesFormulaProtection)
            model.removesFormulaProtection = false
            model.choose(delimiter: ";")
            await model.reading?.value
            #expect(!model.removesFormulaProtection)
        }
        try await open("a\n'tis\n-5\n") { #expect($0.file?.protectedValueCount == 0) }
    }

    @Test func aFileWithoutRowsSaysSo() async throws {
        try await open("") { model in
            let notes = try model.notes(bundle: english())
            #expect(notes.map(\.text) == ["The file is empty, so there is nothing to import."])
        }
        try await open("a,b\r\n") { model in
            let notes = try model.notes(bundle: english())
            #expect(notes.first?.text.contains("taken as the header") == true)
            #expect(!model.isFileReady)
            model.hasHeader = false
            #expect(model.notes() == [])
            #expect(model.isFileReady)
        }
    }

    @Test func anOpenQuoteStopsTheImport() async throws {
        try await open("a,b\n1,2\n3,\"x\n4,5\n") { model in
            let notes = try model.notes(bundle: english())
            #expect(notes.map(\.isBlocking) == [true])
            #expect(notes.first?.text.contains("line 3") == true)
            #expect(!model.isFileReady)
        }
    }

    @Test func anotherEncodingIsAskedForAndRead() async throws {
        let data = try #require("id;name\r\n1;José\r\n".data(using: .windowsCP1252))
        try await open(data) { model in
            let note = try #require(try model.notes(bundle: english()).first)
            #expect(note.text.contains("Line 2 is not UTF-8"))
            #expect(note.isBlocking)
            #expect(!model.isFileReady)
            model.choose(encoding: .windows1252)
            await model.reading?.value
            #expect(rows(model).map(\.fields) == [["1", "José"]])
            #expect(model.notes() == [])
            #expect(model.isFileReady)
        }
    }

    @Test func aFileThatCannotBeReadSaysWhy() async throws {
        let model = ImportCSVModel(driver: .postgres)
        model.open(URL(fileURLWithPath: "/nonexistent/people.csv"))
        await model.reading?.value
        #expect(model.notes().map(\.isBlocking) == [true])
        #expect(model.file == nil)
    }

    /// The first reading ends later or earlier than the second; its rows are
    /// not those of the choice shown.
    @Test func onlyTheLastChoiceCounts() async throws {
        try await open("a;b,c\n1;2,3\n") { model in
            model.choose(delimiter: ",")
            let first = model.reading
            model.choose(delimiter: ";")
            await model.reading?.value
            await first?.value
            #expect(model.delimiter == ";")
            #expect(model.sourceColumns == ["a", "b,c"])
            #expect(!model.isReading)
        }
    }

    // MARK: Columns

    @Test func columnsAreMatchedByNameAsASpreadsheetWritesIt() async throws {
        let table = [column("id", "integer"), column("first_name"), column("firstname"), column("email"), column("city")]
        try await open("ID,First Name,E-Mail,Thành phố\n1,An,a@example.com,Huế\n", into: table) { model in
            #expect(model.targets == ["id", "first_name", "email", nil])
            let notes = try model.notes(bundle: english())
            #expect(notes == [.init(
                text: "Not imported from the file: “Thành phố”. To import a column, choose where it goes.", isBlocking: false
            )])
            #expect(model.canImport)
            model.choose(target: "city", for: 3)
            #expect(model.notes() == [])
            #expect(model.mapping.map(\.tableColumn) == ["id", "first_name", "email", "city"])
            #expect(model.mapping.first?.catalogType == "integer")
            // One table column cannot take two values.
            model.choose(target: "city", for: 1)
            #expect(model.targets == ["id", "city", "email", nil])
        }
    }

    /// The exact name wins, wherever it stands in the file.
    @Test func theSameNameComesBeforeASimilarOne() async throws {
        try await open("first name,first_name\n1,2\n", into: [column("first_name"), column("firstName")]) { model in
            #expect(model.targets == ["firstName", "first_name"])
        }
        // PostgreSQL has room for both.
        try await open("name,Name\n1,2\n", into: [column("Name"), column("name")]) { model in
            #expect(model.targets == ["name", "Name"])
        }
    }

    @Test func aColumnWithoutANameIsCalledByItsPlace() async throws {
        let key = ColumnInfo(name: "id", declaredType: "String (S)", isNullable: false, defaultValue: nil, isPrimaryKey: true)
        try await open("id, \n1,2\n", into: [key], on: .dynamodb) { model in
            #expect(model.sourceColumns == ["id", L("Column \(2)")])
            #expect(model.targets == ["id", nil])
        }
    }

    /// Taken for data, a header is said to be, since it would go into the
    /// table with the rows.
    @Test func theFirstRowIsAHeaderWhenItNamesAColumn() async throws {
        let table = [column("id"), column("first_name")]
        try await open("Nr;First Name\n1;An\n", into: table) { #expect($0.hasHeader) }
        try await open("1;An\n2;Bình\n") { model in
            // Without a table there is nothing to compare with.
            #expect(model.hasHeader)
            await model.choose(SchemaObject(kind: .table, name: "t", database: "public")) { _ in table }
            #expect(!model.hasHeader)
            #expect(model.rows?.count == 2)
            #expect(model.previewRows.first == ["1", "An"])
            #expect(model.sourceColumns == [L("Column \(1)"), L("Column \(2)")])
            let notes = try model.notes(bundle: english()).map(\.text)
            #expect(notes.first == "No column of the table has a name from the first row, so that row is imported too. "
                + "If it holds names, turn on “First row is header”.")
            // Another file has another first row.
            let url = try #require(model.url)
            try Data("ID;First Name\n1;An\n".utf8).write(to: url)
            model.open(url)
            await model.reading?.value
            #expect(model.hasHeader)
            #expect(model.targets == ["id", "first_name"])
        }
    }

    @Test func aChosenHeaderIsKept() async throws {
        let table = [column("id"), column("name")]
        try await open("1,An\n2,Bình\n", into: table) { model in
            for choice in [true, false] {
                model.hasHeader = choice
                #expect(model.hasHeader == choice)
                let notes = try model.notes(bundle: english())
                #expect(!notes.contains { $0.text.contains("turn on") })
                model.choose(delimiter: ",")
                await model.reading?.value
                #expect(model.hasHeader == choice)
                await model.choose(SchemaObject(kind: .table, name: "u", database: "public")) { _ in [column("1")] }
                #expect(model.hasHeader == choice)
            }
        }
    }

    @Test func withoutAMatchNothingCanBeImported() async throws {
        try await open("a,b\n1,2\n", into: [column("x"), column("y")]) { model in
            #expect(!model.canImport)
            model.choose(target: "x", for: 0)
            #expect(model.canImport)
            await model.choose(nil) { _ in [] }
            #expect(!model.canImport)
        }
    }

    /// Read again with a delimiter that gives the same columns, the file
    /// keeps what was chosen for them.
    @Test func chosenColumnsOutlastAnotherReading() async throws {
        try await open("a,b\n1,2\n", into: [column("x"), column("b")]) { model in
            model.choose(target: "x", for: 0)
            model.choose(delimiter: ",")
            await model.reading?.value
            #expect(model.targets == ["x", "b"])
        }
    }

    /// Its table names only the columns of the key.
    @Test func dynamoDBTakesEveryColumnOfTheFile() async throws {
        let key = ColumnInfo(name: "orderId", declaredType: "String (S)", isNullable: false, defaultValue: nil, isPrimaryKey: true)
        try await open("Order ID,note\n1,x\n", into: [key], on: .dynamodb) { model in
            #expect(model.targets == ["orderId", "note"])
            let notes = try model.notes(bundle: english())
            #expect(notes == [.init(
                text: "Stored as text, numbers too, since the table defines no type for them: “note”.", isBlocking: false
            )])
            model.hasHeader = false
            #expect(model.targets == [nil, nil])
        }
    }

    /// The menus of the columns that are gone ask for their selection once
    /// more.
    @Test(arguments: [false, true])
    func aFileWithFewerColumnsTakesThePlaceOfAWiderOne(isForANewTable: Bool) async throws {
        let names = (1...20).map { "c\($0)" }
        try await open(names.joined(separator: ",") + "\n1\n", into: names.map { column($0) }) { model in
            let creation: ((TableDesign) -> String)? = isForANewTable ? { $0.name } : nil
            let host = NSHostingView(rootView: ImportCSVSheet(
                model: model, tables: [], loadTarget: { _ in ImportTarget() }, creation: creation,
                onImport: {}, onClose: {}
            ))
            if isForANewTable {
                model.chooseNewTable(schemas: [])
                await model.newTable?.profiling?.value
            }
            let window = NSWindow(contentRect: .init(x: 0, y: 0, width: 900, height: 560), styleMask: [.titled], backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            window.contentView = host
            defer { window.contentView = nil }
            host.layoutSubtreeIfNeeded()
            let url = try #require(model.url)
            try Data("c1,c2\n1,2\n".utf8).write(to: url)
            model.open(url)
            host.layoutSubtreeIfNeeded()
            await model.reading?.value
            await model.newTable?.profiling?.value
            host.layoutSubtreeIfNeeded()
            #expect(model.targets == ["c1", "c2"])
        }
    }

    // MARK: Empty fields

    @Test func thePreviewShowsWhatIsStored() async throws {
        let table = [column("n", "integer"), column("a"), column("b", isNullable: false), column("c")]
        try await open("n,a,b,c\n,,,x\n1,\"\",\"\",\\N\n2\n", into: table) { model in
            #expect(model.nullMarker == "\\N")
            #expect(model.previewRows == [[nil, nil, "", "x"], ["1", "", "", nil], ["2", nil, "", nil]])
            #expect(model.emptyFieldChoices(for: 0) == [.null])
            #expect(model.emptyFieldChoices(for: 1) == [.asWritten, .null, .text])
            #expect(model.emptyFieldChoices(for: 3) == [.null, .text])
            model.choose(emptyFields: .null, for: 1)
            model.nullMarker = ""
            #expect(model.previewRows == [[nil, nil, "", "x"], ["1", nil, "", "\\N"], ["2", nil, "", nil]])
            model.choose(target: nil, for: 0)
            #expect(model.emptyFieldChoices(for: 0) == [])
        }
    }

    /// SQL Server stores an empty text as 0 in a column of numbers.
    @Test func anEmptyTextDoesNotFollowToAColumnOfNumbers() async throws {
        try await open("a\n\"\"\n", into: [column("a"), column("n", "integer")]) { model in
            #expect(model.emptyFieldValue(for: 0) == .text)
            model.choose(emptyFields: .text, for: 0)
            model.choose(target: "n", for: 0)
            #expect(model.emptyFieldValue(for: 0) == .null)
            #expect(model.previewRows == [[nil]])
        }
    }

    // MARK: The import

    @Test func aRunningImportCanBeStoppedAndIsNotStartedTwice() async throws {
        try await open("a\n1\n", into: [column("a")]) { model in
            var starts = 0
            @MainActor func start() {
                model.run { onProgress in
                    starts += 1
                    onProgress(7)
                    try? await Task.sleep(for: .seconds(3_600))
                    return ImportOutcome(text: "", kind: Task.isCancelled ? .cancelled : .done)
                }
            }
            start()
            try await until { await model.rowsDone == 7 }
            #expect(model.isRunning)
            #expect(!model.canImport)
            start()
            model.stop()
            try await until { await !model.isRunning }
            #expect(starts == 1)
            #expect(model.outcome?.kind == .cancelled)
            #expect(model.rowsDone == nil)
            #expect(model.canImport)
            model.run { _ in ImportOutcome(text: "", kind: .done) }
            try await until { await model.outcome?.kind == .done }
            // The same rows would be in the table twice.
            #expect(!model.canImport)
        }
    }

    // MARK: Rows that are in the table already

    private static let id = ColumnInfo(name: "id", declaredType: "int", isNullable: false, defaultValue: nil, isPrimaryKey: true)
    private static let keys = [UniqueKey(name: "t_pkey", columns: ["id"]), UniqueKey(name: "t_code", columns: ["code"])]

    /// `id`, `code` and `v`, with what is known about the table.
    private func choose(_ keys: [UniqueKey]?, undoesRows: Bool? = true, in model: ImportCSVModel) async {
        let columns = [Self.id, column("code"), column("v")]
        await model.choose(SchemaObject(kind: .table, name: "t", database: "public"), target: { _ in
            ImportTarget(columns: columns, keys: keys, undoesRows: undoesRows)
        })
    }

    @Test func theKeyDecidesWhatIsImportedHow() async throws {
        try await open("id,code,v\n1,a,x\n") { model in
            await choose(Self.keys, in: model)
            #expect(model.ways == ImportCSVModel.Way.allCases)
            #expect(model.missingWaysReason() == nil)
            #expect(model.mode == .add)
            #expect(model.key == nil)

            model.choose(way: .update)
            #expect(model.mode == .update(key: ["id"]))
            #expect(model.key.map(model.isPrimary) == true)
            model.choose(way: .skip, key: Self.keys[1])
            #expect(model.mode == .skip(key: ["code"]))
            // The chosen key stays, whatever is done by it.
            model.choose(way: .update)
            #expect(model.mode == .update(key: ["code"]))
            model.choose(way: .replace)
            #expect(model.mode == .replace)
            #expect(model.canImport)

            // Nothing is deleted from a table because of a choice for another.
            await choose(Self.keys, in: model)
            #expect(model.mode == .add)
            model.choose(way: .update)
            #expect(model.mode == .update(key: ["id"]))
        }
    }

    @Test func aWayThatTheTableCannotTakeIsNotOffered() async throws {
        try await open("id,code,v\n1,a,x\n") { model in
            let bundle = try english()
            @MainActor func reason() -> String { model.missingWaysReason(bundle: bundle) ?? "" }
            await choose([], in: model)
            #expect(model.ways == [.add, .replace])
            #expect(reason().contains("no primary key or unique constraint"))
            await choose(nil, in: model)
            #expect(model.ways == [.add, .replace])
            #expect(reason().contains("keys of the table could not be read"))
            await choose(Self.keys, undoesRows: false, in: model)
            #expect(model.ways == [.add])
            #expect(reason().contains("cannot undo an import"))
            await choose(Self.keys, undoesRows: nil, in: model)
            #expect(model.ways == [.add])
            #expect(reason().contains("engine of the table could not be read"))
        }
        try await open(Data("id\n1\n".utf8), on: .dynamodb) { model in
            await choose(Self.keys, undoesRows: false, in: model)
            #expect(model.ways.isEmpty)
            #expect(model.missingWaysReason() == nil)
        }
    }

    @Test func theKeyHasToBeInTheFile() async throws {
        try await open("id,v\n1,x\n") { model in
            let bundle = try english()
            await choose(Self.keys, in: model)
            model.choose(way: .update, key: Self.keys[1])
            #expect(!model.canImport)
            #expect(model.notes(bundle: bundle).contains { $0.isBlocking && $0.text.contains("“code”") })
            model.choose(way: .update, key: Self.keys[0])
            #expect(model.canImport)
            model.choose(target: nil, for: 1)
            #expect(!model.canImport)
            #expect(model.notes(bundle: bundle).contains { $0.isBlocking && $0.text.hasPrefix("Only the key") })
            // Rows can be added by their key alone.
            model.choose(way: .skip)
            #expect(model.canImport)
        }
    }

    @Test func anotherWayCanFollowAnImport() async throws {
        try await open("id,v\n1,x\n") { model in
            await choose(Self.keys, in: model)
            model.run { _ in ImportOutcome(text: "", kind: .done) }
            try await until { await model.outcome?.kind == .done }
            #expect(!model.canImport)
            model.choose(way: .update)
            #expect(model.canImport)
        }
    }

    @Test(arguments: ["en", "vi"])
    func messagesAreTranslated(language: String) throws {
        let file = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Sources/Resources/\(language).lproj/Localizable.strings")
        let strings = try #require(NSDictionary(contentsOf: file) as? [String: String])
        for key in [
            "Encoding", "Western (Windows Latin 1)", "Western (Mac OS Roman)", "Comma ( , )", "Semicolon ( ; )", "Tab",
            "A quote opens on line %lld and is never closed, so the rows from there on cannot be told apart. Correct the line and choose the file again.",
            "Line %lld holds more values (%lld) than the first line (%lld).",
            "If the columns in the preview look wrong, choose another delimiter. Otherwise put quotes around the value that contains the delimiter, and choose the file again.",
            "Line %lld holds fewer values (%lld) than the first line (%lld).",
            "The missing values count as empty fields. If that is not right, correct the file and choose it again.",
            "Not imported from the file: %@. To import a column, choose where it goes.", "%lld of %lld rows",
            "Stored as text, numbers too, since the table defines no type for them: %@.",
            "The row that starts on line %lld is longer than 256 MB, so a quote probably opens there and is never closed. Correct the line and choose the file again.",
            "Empty text", #"NULL, "" as empty text"#, "Empty fields", "In the file", "In the table", "(do not import)", "More options", "Text for NULL", "None",
            "A field with exactly this text is imported as NULL.", "Choose a file and a target table to map their columns",
            "Import cancelled. Nothing was imported.",
            "The file has changed since it was chosen. Choose it again to import it. Nothing was imported.",
            "Other lines like it: %lld.",
            "Line %lld is not UTF-8 text. Choose the encoding the file was saved with and check the letters in the preview. Or save the file again as UTF-8, in Excel as “CSV UTF-8 (Comma delimited)”, and choose it again.",
            "Line %lld cannot be read with this encoding. Choose another one.", "The file could not be read: %@",
            "Nothing was pasted: a quote opens on line %lld of the text and is never closed.",
            "Some pasted values were left out: line %lld holds %lld, the grid has %lld columns. Discard the new rows if those values are needed.",
            "Remove the apostrophe before =, +, - and @",
            "Values that start like '=, '+, '- or '@: %lld. An export adds the apostrophe so that a spreadsheet does not run the value as a formula.",
            "The file is empty, so there is nothing to import.",
            "Import mode", "Key columns", "Add rows only", "Update rows by key", "Skip rows by key", "Replace the content",
            "Every row of the table is deleted, then the rows of the file are added. Triggers run for both, and foreign keys can delete or change rows in other tables. If the import fails or is stopped, the earlier rows are still there.",
            "Rows with the same key get the values of the file, and columns that are not imported stay as they are. An empty field that is imported as NULL clears the value in the table. The other rows are added.",
            "Rows of the file whose key is in the table are left out. The others are added.",
            "The storage engine of the table cannot undo an import, so rows can only be added.",
            "The storage engine of the table could not be read, so rows can only be added.",
            "The keys of the table could not be read, so its rows cannot be compared with those of the file.",
            "The table has no primary key or unique constraint, so its rows cannot be compared with those of the file.",
            "Rows are compared by the key, so choose a column of the file for each of its columns: %@.",
            "Only the key is imported, so there is nothing to update. Choose where another column goes.",
            "The file has one row, which is taken as the header, so there is nothing to import.",
        ] {
            #expect(strings[key] != nil, "\(key)")
        }
    }
}

extension ImportCSVModel {
    /// For what does not depend on the keys of the table.
    func choose(_ table: SchemaObject?, columns: (SchemaObject) async -> [ColumnInfo]) async {
        await choose(table, target: { ImportTarget(columns: await columns($0)) })
    }
}
