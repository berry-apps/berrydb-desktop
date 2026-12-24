import BerryDriverKit
import Foundation
import Testing

@testable import BerryCore
@testable import BerryUI

/// What the Import CSV tab says about a file and when it lets the rows be
/// written.
@MainActor
@Suite("Import CSV model")
struct ImportCSVModelTests {
    private func open(_ data: Data, _ body: @MainActor (ImportCSVModel) async throws -> Void) async throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("berry-\(UUID().uuidString).csv")
        try data.write(to: url)
        defer { try? FileManager.default.removeItem(at: url) }
        let model = ImportCSVModel()
        model.open(url)
        #expect(model.isReading)
        #expect(!model.canImport)
        await model.reading?.value
        #expect(!model.isReading)
        try await body(model)
    }

    private func open(_ text: String, _ body: @MainActor (ImportCSVModel) async throws -> Void) async throws {
        try await open(Data(text.utf8), body)
    }

    private func english() throws -> Bundle { try ExternalToolFixture.english() }

    @Test func aFileFromExcelIsReadyToImport() async throws {
        try await open("\u{FEFF}code;name\r\n00123;An\r\n00124;Bình\r\n") { model in
            #expect(model.delimiter == ";")
            #expect(model.sourceColumns == ["code", "name"])
            #expect(model.rows.map(\.fields) == [["00123", "An"], ["00124", "Bình"]])
            #expect(model.notes() == [])
            #expect(model.canImport)
            model.hasHeader = false
            #expect(model.rows.count == 3)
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
                    + "The missing values are imported as NULL. If that is not right, correct the file and choose it again.",
                isBlocking: false
            )])
            #expect(model.canImport)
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
            #expect(!model.canImport)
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
            #expect(model.previewRows.map(\.fields) == expected)
            #expect(await model.rowsToImport().value.map(\.fields) == expected)
            #expect(await model.rowsToImport().value.map(\.line) == [2, 3, 4])
            model.removesFormulaProtection = false
            #expect(await model.rowsToImport().value.first?.fields == ["'+84 90", "-5"])
        }
        try await open("phone\n'+84 90\n+84 91\n") { model in
            #expect(model.file?.protectedValueCount == 1)
            #expect(!model.removesFormulaProtection)
            #expect(await model.rowsToImport().value.map(\.fields) == [["'+84 90"], ["+84 91"]])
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
            #expect(!model.canImport)
            model.hasHeader = false
            #expect(model.notes() == [])
            #expect(model.canImport)
        }
    }

    @Test func anOpenQuoteStopsTheImport() async throws {
        try await open("a,b\n1,2\n3,\"x\n4,5\n") { model in
            let notes = try model.notes(bundle: english())
            #expect(notes.map(\.isBlocking) == [true])
            #expect(notes.first?.text.contains("line 3") == true)
            #expect(!model.canImport)
        }
    }

    @Test func anotherEncodingIsAskedForAndRead() async throws {
        let data = try #require("id;name\r\n1;José\r\n".data(using: .windowsCP1252))
        try await open(data) { model in
            let note = try #require(try model.notes(bundle: english()).first)
            #expect(note.text.contains("Line 2 is not UTF-8"))
            #expect(note.isBlocking)
            #expect(model.asksForEncoding)
            #expect(!model.canImport)
            model.choose(encoding: .windows1252)
            await model.reading?.value
            #expect(model.rows.map(\.fields) == [["1", "José"]])
            #expect(model.notes() == [])
            #expect(model.canImport)
        }
    }

    @Test func aFileThatCannotBeReadSaysWhy() async throws {
        let model = ImportCSVModel()
        model.open(URL(fileURLWithPath: "/nonexistent/people.csv"))
        await model.reading?.value
        #expect(model.notes().map(\.isBlocking) == [true])
        #expect(!model.asksForEncoding)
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
            "The missing values are imported as NULL. If that is not right, correct the file and choose it again.",
            "Other lines like it: %lld.",
            "Line %lld is not UTF-8 text. Choose the encoding the file was saved with and check the letters in the preview. Or save the file again as UTF-8, in Excel as “CSV UTF-8 (Comma delimited)”, and choose it again.",
            "The file cannot be read with this encoding. Choose another one.", "The file could not be read: %@",
            "Nothing was pasted: a quote opens on line %lld of the text and is never closed.",
            "Some pasted values were left out: line %lld holds %lld, the grid has %lld columns. Discard the new rows if those values are needed.",
            "Remove the apostrophe before =, +, - and @",
            "Values that start like '=, '+, '- or '@: %lld. An export adds the apostrophe so that a spreadsheet does not run the value as a formula.",
            "The file is empty, so there is nothing to import.",
            "The file has one row, which is taken as the header, so there is nothing to import.",
        ] {
            #expect(strings[key] != nil, "\(key)")
        }
    }
}
