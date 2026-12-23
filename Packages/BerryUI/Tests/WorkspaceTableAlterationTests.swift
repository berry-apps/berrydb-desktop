import BerryCore
import BerryDriverKit
import BerryDriverSQLite
import BerryStore
import Foundation
import Testing

@testable import BerryUI

/// What the "Edit Table" tab gets from the workspace, on a SQLite file.
/// Serialized: every test registers the SQLite driver in the process-wide
/// registry, like the other suites that open an in-process database.
@MainActor
@Suite("Workspace table alteration", .serialized)
struct WorkspaceTableAlterationTests {
    private static let renameRefused = "The name of column \"%@\" was edited. Renaming a column isn't supported yet, so nothing was changed. Restore the name to apply the other edits."

    private func tempPath(_ tag: String) -> String {
        NSTemporaryDirectory() + "berry-\(tag)-\(UUID().uuidString).sqlite"
    }

    /// A workspace connected to a new file with one row in `people`.
    private func workspace() async throws -> WorkspaceViewModel {
        DriverRegistry.register(SQLiteDriver.self)
        let path = tempPath("db")
        FileManager.default.createFile(atPath: path, contents: nil)
        let viewModel = try WorkspaceViewModel(storePath: tempPath("store"))
        await viewModel.connect(profile: ConnectionProfile(driverID: "sqlite", name: "alter", filePath: path))
        _ = try await rows("CREATE TABLE people (id INTEGER PRIMARY KEY, email TEXT)", in: viewModel)
        _ = try await rows("INSERT INTO people VALUES (1, 'ann@example.com')", in: viewModel)
        return viewModel
    }

    private func rows(_ sql: String, in viewModel: WorkspaceViewModel) async throws -> [[BerryValue]] {
        let session = try #require(viewModel.session)
        var rows: [[BerryValue]] = []
        for try await event in session.connection.execute(sql) {
            if case .rows(let batch) = event { rows += batch }
        }
        return rows
    }

    @Test func aRenamedColumnKeepsItsDataAndSaysWhy() async throws {
        let viewModel = try await workspace()
        let original = try #require(await viewModel.tableDesign(of: SchemaObject(kind: .table, name: "people")))
        var edited = original
        let email = try #require(edited.columns.firstIndex { $0.name == "email" })
        edited.columns[email].name = "mail"
        let message = String(format: L(String.LocalizationValue(Self.renameRefused)), "email")

        #expect(viewModel.alterWarnings(original: original, edited: edited) == [message])
        #expect(viewModel.alterStatements(original: original, edited: edited).isEmpty)
        #expect(await viewModel.applyAlteration(original: original, edited: edited) == message)
        #expect(try await rows("SELECT email FROM people", in: viewModel) == [[.text("ann@example.com")]])
        viewModel.disconnect()
    }

    @Test(arguments: ["en", "vi"])
    func theReasonIsInEveryShippedLanguage(language: String) throws {
        let path = try #require(berryModuleBundle.path(forResource: language, ofType: "lproj"))
        let text = try #require(Bundle(path: path)).localizedString(forKey: Self.renameRefused, value: "missing", table: nil)
        #expect(text != "missing")
        #expect(text.contains("%@"))
        #expect((text == Self.renameRefused) == (language == "en"))
    }
}
