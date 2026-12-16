import BerryCore
import BerryDriverKit
import BerryDriverSQLite
import Foundation
import Testing
@testable import BerryUI

@Suite("ImportSQLSheet Tests")
struct ImportSQLSheetTests {
    @Test("Import options default to pureSwift and stopOnError")
    func testDefaultOptions() {
        let options = ImportSQLOptions()
        #expect(options.stopOnError == true)
        #expect(options.useCLIIfAvailable == false)
        #expect(options.wrapInTransaction == false)
    }

    @Test("Custom options retain configured values")
    func testCustomOptions() {
        let options = ImportSQLOptions(stopOnError: false, useCLIIfAvailable: true, wrapInTransaction: true)
        #expect(options.stopOnError == false)
        #expect(options.useCLIIfAvailable == true)
        #expect(options.wrapInTransaction == true)
    }

    @Test("Import options conform to Equatable")
    func testOptionsEquatable() {
        let opt1 = ImportSQLOptions(stopOnError: true, useCLIIfAvailable: false, wrapInTransaction: true)
        let opt2 = ImportSQLOptions(stopOnError: true, useCLIIfAvailable: false, wrapInTransaction: true)
        let opt3 = ImportSQLOptions(stopOnError: false, useCLIIfAvailable: true, wrapInTransaction: false)
        #expect(opt1 == opt2)
        #expect(opt1 != opt3)
    }

    @Test("A command-line import runs the script the way the options ask", arguments: [true, false], [true, false])
    func cliScriptOptions(stopOnError: Bool, wrapInTransaction: Bool) {
        let options = ImportSQLOptions(stopOnError: stopOnError, useCLIIfAvailable: true, wrapInTransaction: wrapInTransaction)
        #expect(options.cliScriptOptions == CLIScriptOptions(stopOnError: stopOnError, singleTransaction: wrapInTransaction))
    }

    @Test("No client option without a client located for the driver")
    func cliClientRequiresALocatedClient() {
        #expect(ImportSQLSheet.cliClient(for: .mysql, find: { _ in nil }) == nil)
        #expect(ImportSQLSheet.cliClient(for: .mongodb, find: { _ in URL(fileURLWithPath: "/usr/bin/true") }) == nil)

        let found = ImportSQLSheet.cliClient(for: .mysql, find: { executable in
            executable == .mysql ? URL(fileURLWithPath: "/opt/homebrew/bin/mysql") : nil
        })
        #expect(found?.executable == .mysql)
        #expect(found?.url.path == "/opt/homebrew/bin/mysql")
    }

    @Test("A failed statement's message names the line it starts on")
    func failureMessageNamesTheLine() {
        let message = ImportSQLSheet.failureMessage("syntax error near 'x'", line: 12)
        #expect(message.contains("12"))
        #expect(message.contains("syntax error near 'x'"))
    }

    @Test("A client that cannot wrap the import names the sheet's toggles as they are labelled")
    func singleTransactionUnsupportedMessage() throws {
        // Resolved against vi.lproj: in English the translated message and
        // BerryCore's own description read the same, so only another
        // language shows which of the two the sheet used.
        let path = try #require(berryModuleBundle.path(forResource: "vi", ofType: "lproj"))
        let vi = try #require(Bundle(path: path))
        let template = "%@ cannot run the import inside a single transaction. Turn off \"%@\", or turn off \"%@\" to import without the command-line client."
        let translated = vi.localizedString(forKey: template, value: nil, table: nil)
        try #require(translated != template)
        let wrap = vi.localizedString(forKey: "Wrap in single transaction", value: nil, table: nil)
        let useCLI = String(format: vi.localizedString(forKey: "Import with %@", value: nil, table: nil), "mysql")

        let error = CLIScriptOptionError.singleTransactionUnsupported(.mysql)
        let message = ImportSQLSheet.cliFailureMessage(error, bundle: vi)
        #expect(message == String(format: translated, "mysql", wrap, useCLI))
        #expect(message != error.localizedDescription)
    }

    @Test("Other command-line import failures keep their own description")
    func otherCLIFailureMessage() {
        let error = NSError(domain: "SQLCLIImporter", code: 1, userInfo: [NSLocalizedDescriptionKey: "psql: error: boom"])
        #expect(ImportSQLSheet.cliFailureMessage(error) == "psql: error: boom")
    }

    @Test("The sheet's strings have a Vietnamese entry")
    func sheetStringsAreLocalized() throws {
        let path = try #require(berryModuleBundle.path(forResource: "vi", ofType: "lproj"))
        let bundle = try #require(Bundle(path: path))
        for key in [
            "Import with %@",
            "Import failed at line %lld: %@",
            "%@ cannot run the import inside a single transaction. Turn off \"%@\", or turn off \"%@\" to import without the command-line client.",
        ] {
            let missing = "\u{0}missing"
            #expect(bundle.localizedString(forKey: key, value: missing, table: nil) != missing, "vi.lproj has no entry for \(key)")
        }
    }

    @Test("ImportSQLSheet initializes with initialFileURL and onSuccess callback")
    @MainActor
    func testSheetInitWithOptions() async throws {
        DriverRegistry.register(SQLiteDriver.self)
        let path = NSTemporaryDirectory() + "berrydb-import-test-\(UUID().uuidString).sqlite"
        FileManager.default.createFile(atPath: path, contents: nil)
        defer { try? FileManager.default.removeItem(atPath: path) }
        let session = try await ConnectionManager().open(.sqlite(path: path))

        var called = false
        let dummyURL = URL(fileURLWithPath: "/tmp/dummy.sql")
        let sheet = ImportSQLSheet(session: session, initialFileURL: dummyURL, onDismiss: {}, onSuccess: { called = true })
        sheet.onSuccess?()
        #expect(called == true)
    }
}
