import BerryDriverKit
import BerryDriverSQLite
import Foundation
import Testing

@testable import BerryCore
@testable import BerryUI

/// The table designers run their statements only from the review sheet.
@MainActor
@Suite("Designer review")
struct DesignerReviewTests {
    private func withWorkspace(_ body: (WorkspaceViewModel, Session) async throws -> Void) async throws {
        DriverRegistry.register(SQLiteDriver.self)
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("berry-design-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let database = folder.appendingPathComponent("data.sqlite").path
        FileManager.default.createFile(atPath: database, contents: nil)
        let setup = try await SQLiteDriver().connect(.sqlite(path: database))
        for try await _ in setup.execute("CREATE TABLE t (id INTEGER PRIMARY KEY, name TEXT)") {}
        await setup.close()
        let workspace = try WorkspaceViewModel(storePath: folder.appendingPathComponent("store.sqlite").path)
        await workspace.openSQLiteFile(at: URL(fileURLWithPath: database))
        let session = try #require(workspace.session, "\(workspace.errorMessage ?? "no session")")
        try await body(workspace, session)
        workspace.disconnect()
    }

    private func columns(of table: String, on session: Session) async throws -> [BerryValue] {
        var names: [BerryValue] = []
        for try await event in session.connection.execute("SELECT name FROM pragma_table_info('\(table)') ORDER BY cid") {
            if case .rows(let rows) = event { names += rows.map { $0[0] } }
        }
        return names
    }

    @Test func aNewTableIsCreatedFromItsReview() async throws {
        try await withWorkspace { workspace, session in
            let design = TableDesign(
                name: "made", columns: [ColumnDesign(name: "id", type: "INTEGER", isNullable: false, isPrimaryKey: true)]
            )
            var applied = 0
            let review = try #require(workspace.reviewNewTable(design) { applied += 1 })
            #expect(try review.statements.map(\.sql) == design.statements(driver: .sqlite, dialect: session.dialect))
            #expect(review.summary == nil)
            #expect(try await columns(of: "made", on: session).isEmpty)

            await review.commit()?.value

            #expect(review.error == nil)
            #expect(applied == 1)
            #expect(try await columns(of: "made", on: session) == [.text("id")])

            // The table exists by now, so the same statements fail and the
            // designer stays open.
            let again = try #require(workspace.reviewNewTable(design) { applied += 1 })
            await again.commit()?.value
            #expect(again.error?.contains("made") == true)
            #expect(applied == 1)
        }
    }

    @Test func aNewTableKeepsTheKeyThatWasPicked() async throws {
        try await withWorkspace { workspace, session in
            for sql in ["CREATE TABLE a (code INTEGER PRIMARY KEY)", "CREATE VIEW w AS SELECT id FROM t"] {
                for try await _ in session.connection.execute(sql) {}
            }
            try await workspace.refreshObjects()
            #expect(workspace.referenceableTables == [TableRef(name: "a"), TableRef(name: "t")])
            #expect(await workspace.columns(ofReferenced: TableRef(name: "a")) == ["code"])
            #expect(await workspace.columns(ofReferenced: TableRef(database: "other", name: "a")).isEmpty)

            var design = TableDesign(name: "made", columns: [ColumnDesign(name: "a_code", type: "INTEGER")])
            design.foreignKeys = [ForeignKeyDesign(column: "a_code", referencedTable: "a", onDelete: .cascade)]
            #expect(workspace.newTableReview(design).blocked.map(\.reason) == [.incomplete])
            design.foreignKeys[0].referencedColumn = "code"
            #expect(workspace.newTableReview(design) == AlterationReview())

            let review = try #require(workspace.reviewNewTable(design) {})
            await review.commit()?.value

            #expect(review.error == nil)
            let keys = try await session.connection.introspector.tableDetail(TableRef(name: "made")).foreignKeys
            #expect(keys == [ForeignKeyInfo(
                column: "a_code", referencedTable: "a", referencedColumn: "code", onDelete: .cascade, onUpdate: .noAction
            )])
        }
    }

    @Test func anAlterationIsAppliedFromItsReview() async throws {
        try await withWorkspace { workspace, session in
            let table = try #require(workspace.objects.first { $0.name == "t" })
            let original = try #require(await workspace.tableDesign(of: table))
            #expect(workspace.reviewAlteration(original: original, edited: original) {} == nil)

            var edited = original
            edited.columns.append(ColumnDesign(name: "added", type: "TEXT", isNullable: true, isPrimaryKey: false))
            var applied = 0
            let review = try #require(workspace.reviewAlteration(original: original, edited: edited) { applied += 1 })
            #expect(review.statements == workspace.plannedAlteration(original: original, edited: edited))
            #expect(try await columns(of: "t", on: session) == [.text("id"), .text("name")])

            await review.commit()?.value

            #expect(review.error == nil)
            #expect(applied == 1)
            #expect(try await columns(of: "t", on: session) == [.text("id"), .text("name"), .text("added")])
        }
    }

    /// The approval belongs to the connection the statements were shown for.
    @Test func aReviewDoesNotRunOnAnotherConnection() async throws {
        try await withWorkspace { workspace, session in
            let design = TableDesign(
                name: "made", columns: [ColumnDesign(name: "id", type: "INTEGER", isNullable: false, isPrimaryKey: true)]
            )
            let review = try #require(workspace.reviewNewTable(design) { Issue.record("applied") })
            workspace.disconnect()
            await review.commit()?.value
            #expect(review.error == L("No connection"))
        }
    }
}
