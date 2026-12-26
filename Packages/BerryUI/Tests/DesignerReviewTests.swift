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

    /// SQLite removes the column without a word, and then the trigger of the
    /// other table stops every write there.
    @Test func aTriggerThatOnlySetsARemovedColumnIsNamedFirst() async throws {
        try await withWorkspace { workspace, session in
            for sql in [
                "CREATE TABLE log (x INT)", "CREATE TRIGGER g AFTER INSERT ON log BEGIN UPDATE t SET name = 'a'; END",
            ] { for try await _ in session.connection.execute(sql) {} }
            let table = try #require(workspace.objects.first { $0.name == "t" })
            let original = try #require(await workspace.tableDesign(of: table))
            var edited = original
            edited.columns.removeAll { $0.name == "name" }

            let alteration = workspace.alterReview(original: original, edited: edited)
            #expect(alteration.blocked.isEmpty && !alteration.allowsApply(acknowledging: []))
            #expect(alteration.allowsApply(acknowledging: ["name"]))
            let uses = try #require(alteration.columnUses.first)
            for (language, words) in [("en", "stop working"), ("vi", "sẽ lỗi")] {
                let path = try #require(berryModuleBundle.path(forResource: language, ofType: "lproj"))
                let bundle = try #require(Bundle(path: path))
                let notes = removedColumnNotes(uses, column: "name", bundle: bundle)
                #expect(notes.count == 1 && notes[0].contains(words) && notes[0].contains("trigger g on log"))
            }

            let review = try #require(workspace.reviewAlteration(original: original, edited: edited) {})
            #expect(review.warnings.contains { $0.contains("trigger g on log") })
            review.typedName = review.expectedName ?? ""
            await review.commit()?.value
            #expect(review.error == nil)
            #expect(try await columns(of: "t", on: session) == [.text("id")])
            await #expect(throws: (any Error).self) {
                for try await _ in session.connection.execute("INSERT INTO log VALUES (1)") {}
            }
        }
    }

    /// The grid of the table goes on under the new name, unless it holds
    /// edits: those are written for the old one.
    @Test func theOpenGridFollowsARenamedTable() async throws {
        try await withWorkspace { workspace, session in
            let table = try #require(workspace.objects.first { $0.name == "t" })
            workspace.select(table)
            let old = WorkspaceTab.tableID(of: table)
            #expect(workspace.tab(for: old) != nil)
            let original = try #require(await workspace.tableDesign(of: table))
            var edited = original
            edited.name = "people"
            let review = try #require(workspace.reviewAlteration(original: original, edited: edited) {})
            #expect(review.warnings.count == 1)
            await review.commit()?.value

            #expect(review.error == nil)
            #expect(workspace.tab(for: old) == nil)
            guard case .table(let state)? = workspace.activeTab else { Issue.record("no grid"); return }
            #expect(state.object.name == "people")
            #expect(try await columns(of: "people", on: session) == [.text("id"), .text("name")])
        }
    }

    /// Its edits are written for the old name.
    @Test func aRenameWaitsForTheEditsOfTheOpenGrid() async throws {
        try await withWorkspace { workspace, session in
            for try await _ in session.connection.execute("INSERT INTO t VALUES (1, 'a')") {}
            let table = try #require(workspace.objects.first { $0.name == "t" })
            workspace.select(table)
            guard case .table(let grid)? = workspace.activeTab else { Issue.record("no grid"); return }
            await grid.buffer.waitUntilFinished()
            try await waitUntil { grid.canEdit }
            grid.stageEdit(row: 0, column: 1, text: "b")
            #expect(grid.pendingCount == 1)
            let original = try #require(await workspace.tableDesign(of: table))
            var edited = original
            edited.columns.append(ColumnDesign(name: "added"))
            #expect(workspace.alterReview(original: original, edited: edited) == AlterationReview())
            edited.name = "people"
            let review = workspace.alterReview(original: original, edited: edited)
            #expect(review.unsavedGrid == "t" && !review.allowsApply(acknowledging: []))
        }
    }

    /// The review does not hold back a grid in another window.
    @Test func editsStagedDuringTheReviewAreKept() async throws {
        try await withWorkspace { workspace, session in
            for try await _ in session.connection.execute("INSERT INTO t VALUES (1, 'a')") {}
            let table = try #require(workspace.objects.first { $0.name == "t" })
            workspace.select(table)
            guard case .table(let grid)? = workspace.activeTab else { Issue.record("no grid"); return }
            await grid.buffer.waitUntilFinished()
            try await waitUntil { grid.canEdit }
            let original = try #require(await workspace.tableDesign(of: table))
            var edited = original
            edited.name = "people"
            let review = try #require(workspace.reviewAlteration(original: original, edited: edited) {})
            grid.stageEdit(row: 0, column: 1, text: "b")
            await review.commit()?.value

            #expect(review.error == nil)
            guard case .table(let kept)? = workspace.activeTab else { Issue.record("no grid"); return }
            #expect(kept === grid && kept.pendingCount == 1)
        }
    }

    @Test(arguments: ["label", nil] as [String?])
    func theGridKeepsItsOrderUnderTheNewName(newColumn: String?) async throws {
        try await withWorkspace { workspace, session in
            let table = try #require(workspace.objects.first { $0.name == "t" })
            workspace.select(table)
            guard case .table(let grid)? = workspace.activeTab else { Issue.record("no grid"); return }
            grid.sort(by: "name", ascending: false, session: session)
            let original = try #require(await workspace.tableDesign(of: table))
            var edited = original
            edited.name = "people"
            if let newColumn { edited.columns[1].name = newColumn } else { edited.columns.remove(at: 1) }
            let review = try #require(workspace.reviewAlteration(original: original, edited: edited) {})
            await review.commit()?.value

            #expect(review.error == nil)
            guard case .table(let state)? = workspace.activeTab else { Issue.record("no grid"); return }
            #expect(state.object.name == "people")
            #expect(state.sortColumn == newColumn && !state.sortAscending)
        }
    }

    @Test func theDiagramFollowsARenamedTable() async throws {
        try await withWorkspace { workspace, _ in
            let table = try #require(workspace.objects.first { $0.name == "t" })
            workspace.openDiagram(of: table)
            let original = try #require(await workspace.tableDesign(of: table))
            var edited = original
            edited.name = "people"
            await workspace.reviewAlteration(original: original, edited: edited) {}?.commit()?.value
            guard case .diagram(let state)? = workspace.activeTab, case .table(let subject) = state.subject else {
                Issue.record("no diagram")
                return
            }
            #expect(subject.name == "people")
        }
    }

    @Test func theDetailsFollowARenamedTable() async throws {
        try await withWorkspace { workspace, _ in
            let table = try #require(workspace.objects.first { $0.name == "t" })
            workspace.showObject(table, at: .definition)
            let original = try #require(await workspace.tableDesign(of: table))
            var edited = original
            edited.name = "people"
            await workspace.reviewAlteration(original: original, edited: edited) {}?.commit()?.value
            guard case .object(let state)? = workspace.activeTab else { Issue.record("no details"); return }
            #expect(state.object.name == "people" && state.section == .definition && !state.isGone)
        }
    }

    /// Each could run by itself.
    @Test func designersThatSwapNamesAreHeldBackTogether() async throws {
        try await withWorkspace { workspace, session in
            for try await _ in session.connection.execute("CREATE TABLE u (id INTEGER PRIMARY KEY)") {}
            try await workspace.refreshObjects()
            var drafts: [TableDesignDraft] = []
            for (name, new) in [("t", "u"), ("u", "t")] {
                let table = try #require(workspace.objects.first { $0.name == name })
                let draft = TableDesignDraft(try #require(await workspace.tableDesign(of: table)))
                draft.design.name = new
                #expect(workspace.review(of: draft).blocked.isEmpty)
                drafts.append(draft)
            }
            #expect(workspace.blockedTogether(drafts).map(\.reason) == [.renameCycle(["t", "u"])])
        }
    }

    @Test func designsThatReferToEachOtherAreAppliedTogether() async throws {
        try await withWorkspace { workspace, session in
            workspace.openTool(.newTable)
            workspace.openAnotherNewTable()
            let first = try #require(workspace.newTableDraft)
            guard case .alterTable(let second)? = workspace.activeTab else { Issue.record("no designer"); return }
            for (draft, name, other) in [(first, "teams", "members"), (second, "members", "teams")] {
                #expect(workspace.designs(beside: draft).isEmpty == (name == "teams"))
                draft.design.name = name
                draft.design.columns.append(ColumnDesign(name: "other_id", type: "INTEGER"))
                draft.design.foreignKeys = [ForeignKeyDesign(column: "other_id", referencedTable: other, referencedColumn: "id")]
            }
            #expect(workspace.designs(beside: first).map(\.design.name) == ["members"])
            #expect(Set(workspace.plannedTables.map(\.name)) == ["teams", "members"])
            var closed = 0
            let review = try #require(workspace.review([first, second]) { closed += 1 })
            #expect(Set(review.notes.values) == ["teams", "members"])
            await review.commit()?.value

            #expect(review.error == nil && closed == 1)
            #expect(workspace.tab(for: WorkspaceTab.alterTable(second).id) == nil)
            for name in ["teams", "members"] {
                #expect(try await columns(of: name, on: session) == [.text("id"), .text("other_id")])
            }
        }
    }

    /// What was entered after the review opened did not run.
    @Test func aDesignerEditedDuringTheReviewStaysOpen() async throws {
        try await withWorkspace { workspace, session in
            workspace.openTool(.newTable)
            workspace.openAnotherNewTable()
            let first = try #require(workspace.newTableDraft)
            guard case .alterTable(let second)? = workspace.activeTab else { Issue.record("no designer"); return }
            first.design.name = "teams"
            second.design.name = "members"
            let review = try #require(workspace.review([first, second]) {})
            second.design.columns.append(ColumnDesign(name: "late", type: "TEXT"))
            await review.commit()?.value

            #expect(review.error == nil)
            #expect(try await columns(of: "members", on: session) == [.text("id")])
            #expect(workspace.tab(for: WorkspaceTab.alterTable(second).id) != nil)
            #expect(second.design.columns.last?.name == "late")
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
