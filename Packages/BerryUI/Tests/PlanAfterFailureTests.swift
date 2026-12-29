import BerryDriverKit
import BerryDriverPostgres
import BerryDriverTestKit
import BerryStore
import Foundation
import Testing

@testable import BerryCore
@testable import BerryGraph
@testable import BerryUI

/// What is left of a plan after a run that stopped where each statement
/// stays: never the removal of something that nobody wanted to remove.
@MainActor
@Suite("Plan after a failed run")
struct PlanAfterFailureTests {
    private typealias Server = SteppedServer

    /// Takes up the tables `names` for a plan, in this order.
    private func plan(for names: [String], in vm: WorkspaceViewModel) async throws -> SchemaEdits {
        let edits = vm.plannedSchema(in: nil)
        for name in names {
            let table = try #require(vm.objects.first { $0.name == name })
            _ = edits.take(try #require(await vm.tableDesign(of: table)))
        }
        return edits
    }

    /// Confirms all that the list asks for.
    private func confirm(_ edits: SchemaEdits) {
        for table in edits.tables {
            if table.isRemoved { edits.acknowledge(table.id, true) }
            table.draft.acknowledgedDrops = Set(table.review.droppedColumns)
            table.draft.acknowledgedConversions = Set(table.review.convertedColumns)
        }
    }

    private func run(_ edits: SchemaEdits, in vm: WorkspaceViewModel) async throws -> ReviewChangesSheetModel {
        confirm(edits)
        #expect(edits.allowsReview(of: edits.tables))
        let review = try #require(vm.review(edits.alteration, isPlanned: true) {})
        await review.commit()?.value
        return review
    }

    private func removals(in edits: SchemaEdits) -> [SchemaChange] {
        edits.alteration.plan.changes.filter { change in
            switch change {
            case .dropTable, .dropColumn: true
            default: false
            }
        }
    }

    private func expectNoTicks(_ edits: SchemaEdits, _ location: SourceLocation = #_sourceLocation) {
        #expect(edits.acknowledged.isEmpty, sourceLocation: location)
        #expect(edits.drafts.allSatisfy { $0.acknowledgedDrops.isEmpty && $0.acknowledgedConversions.isEmpty }, sourceLocation: location)
    }

    enum Taken: CaseIterable, CustomTestStringConvertible {
        case byARenamedColumn, byANewColumn, byEachOther

        var testDescription: String { "\(self)" }

        func edit(_ table: inout TableDesign) {
            switch self {
            case .byARenamedColumn:
                table.columns.remove(at: 1)
                table.columns[1].name = "a"
            case .byANewColumn:
                table.columns.remove(at: 1)
                table.columns.append(ColumnDesign(name: "a", type: "integer"))
            case .byEachOther:
                table.columns[1].name = "b"
                table.columns[2].name = "a"
            }
        }

        var result: [String] {
            switch self {
            case .byARenamedColumn: ["a"]
            case .byANewColumn, .byEachOther: ["b", "a"]
            }
        }
    }

    // MARK: Columns

    /// The table is done and the key after it was refused. With or without a
    /// new reading, nothing of the table is left to do.
    @Test(arguments: Taken.allCases, [false, true])
    func aColumnThatTookAnOldNameIsNotRemoved(taken: Taken, isLost: Bool) async throws {
        let child = Server.table("u", ["t_id"])
        let error: any Error = DriverError.queryFailed(message: "refused by the test", code: nil)
        let server = Server(
            [[Server.table("t", ["a", "b"]), child], [Server.table("t", taken.result), child]],
            failure: .init(statement: 2, error: error, endsReadings: isLost)
        )
        let vm = try await server.workspace()
        let edits = try await plan(for: ["t", "u"], in: vm)
        edits.change { edited, _ in
            taken.edit(&edited.tables[0])
            edited.tables[1].foreignKeys = [ForeignKeyDesign(column: "t_id", referencedTable: "t", referencedColumn: "id")]
        }
        let review = try await run(edits, in: vm)

        #expect(await server.sent.count == 2)
        #expect(review.error?.contains("refused by the test") == true)
        #expect(review.isPartlyApplied && !review.canCommit && review.partialNote != nil)
        #expect(edits.tables.map(\.name) == ["u"])
        #expect(removals(in: edits) == [] && edits.alteration.plan.changes.count == 1)
        expectNoTicks(edits)
        #expect(edits.isUnread == isLost)
        #expect((edits.failure != nil) == isLost)

        // Nor does going back plan what ran the other way round.
        edits.undo()
        #expect(removals(in: edits) == [] && !edits.hasEdits)
        edits.redo()
        #expect(edits.tables.map(\.name) == ["u"] && removals(in: edits) == [])
        vm.disconnect()
    }

    /// All of it ran, and the table was edited further while the review was
    /// open.
    @Test func aRunThatIsCompleteLeavesOnlyTheLaterEdit() async throws {
        let server = Server([[Server.table("t", ["a", "b"])], [Server.table("t", ["a"])]])
        let vm = try await server.workspace()
        let edits = try await plan(for: ["t"], in: vm)
        edits.change { edited, _ in Taken.byARenamedColumn.edit(&edited.tables[0]) }
        confirm(edits)
        let review = try #require(vm.review(edits.alteration, isPlanned: true) {})
        edits.drafts[0].design.columns.append(ColumnDesign(name: "later", type: "integer"))
        await review.commit()?.value
        #expect(review.error == nil)
        #expect(edits.tables.flatMap(\.edits).map(\.name) == ["later"])
        #expect(removals(in: edits) == [])
        expectNoTicks(edits)
        vm.disconnect()
    }

    /// What a new check makes of a table is not followed. All of it ran, so
    /// nothing about the table is unknown and the later edit stays.
    @Test func aRunWithACheckLeavesTheLaterEdit() async throws {
        let table = Server.table("t", ["a"])
        let server = Server([[table], [table]], checks: [[:], ["t": [TableCheck(name: "positive", condition: "a > 0")]]])
        let vm = try await server.workspace()
        let edits = try await plan(for: ["t"], in: vm)
        edits.change { edited, _ in edited.tables[0].checks?.append(CheckDesign(name: "positive", condition: "a > 0")) }
        #expect(edits.tables.flatMap(\.edits).map(\.name) == ["positive"])
        confirm(edits)
        let review = try #require(vm.review(edits.alteration, isPlanned: true) {})
        edits.drafts[0].design.columns.append(ColumnDesign(name: "later", type: "integer"))
        await review.commit()?.value
        #expect(await server.sent.count == 1)
        #expect(review.error == nil && edits.failure == nil)
        #expect(edits.tables.flatMap(\.edits).map(\.name) == ["later"])
        #expect(edits.drafts[0].original.checks?.map(\.name) == ["positive"])
        vm.disconnect()
    }

    /// The limit on waiting stands first and counts for nothing.
    @Test func theGentlerFormLeavesWhatDidNotRun() async throws {
        let (t, u) = (Server.table("t", ["a"]), Server.table("u", ["b"]))
        let server = Server([[t, u], [Server.table("t", ["a", "c"]), u]], failure: .init(statement: 2))
        let vm = try await server.workspace()
        let edits = try await plan(for: ["t", "u"], in: vm)
        edits.change { edited, _ in
            for place in edited.tables.indices { edited.tables[place].columns.append(ColumnDesign(name: "c", type: "integer")) }
        }
        confirm(edits)
        let review = try #require(vm.review(edits.alteration, isPlanned: true) {})
        review.setOnline(true)
        #expect(review.statements.map(\.online) == [.lockLimit, .onlineOrRefused, .onlineOrRefused])
        await review.commit()?.value
        let sent = await server.sent
        #expect(sent.count == 2 && sent.filter { $0.contains("LOCK=NONE") }.count == 2)
        #expect(review.error?.contains("refused by the test") == true)
        #expect(review.isPartlyApplied && !review.canCommit && review.partialNote != nil)
        #expect(edits.tables.map(\.name) == ["u"])
        #expect(edits.tables.flatMap(\.edits).map(\.name) == ["c"])
        vm.disconnect()
    }

    /// The build of an index on PostgreSQL ended early and left an index that
    /// no query uses. The planned one stays planned, and so does what did not
    /// run. With the incomplete one removed, both can run.
    @Test func aStoppedIndexBuildLeavesThePlan() async throws {
        let (t, u) = (Server.table("t", ["a"]), Server.table("u", ["b"]))
        let left = TableDetail(
            ref: t.ref, columns: t.columns, indexes: [IndexInfo(name: "i", isUnique: false, columns: ["a"])], foreignKeys: []
        )
        let server = Server(
            [[t, u], [left, u]], failure: .init(statement: 1, isApplied: true), driver: .postgres, incompleteIndexes: ["i"]
        )
        let vm = try await server.workspace()
        vm.openDiagram(.schema("shop", name: "shop", catalog: nil))
        let state = try diagram(vm.activeTab)
        try await DiagramServer.wait { state.reading != nil }
        let edits = try await plan(for: ["t", "u"], in: vm)
        edits.change { edited, _ in
            edited.tables[0].indexes = [IndexDesign(name: "i", columns: ["a"])]
            edited.tables[1].indexes = [IndexDesign(name: "j", columns: ["b"])]
        }
        let review = try #require(vm.review(edits.alteration, isPlanned: true) {})
        review.setOnline(true)
        #expect(review.statements.count == 3)
        await review.commit()?.value
        let sent = await server.sent
        #expect(sent.count == 1 && sent.first?.contains("CONCURRENTLY") == true)
        #expect(review.error?.contains("refused by the test") == true)
        #expect(edits.tables.map(\.name) == ["t", "u"])
        #expect(edits.tables.flatMap(\.edits).map(\.name) == ["i", "j"])

        // The next review finds the index that nobody planned.
        await vm.reviewPlannedSchema(on: state)
        #expect(state.schemaReview == nil)
        let conflict = try #require(edits.conflicts.first, "\(edits.failure ?? "no conflict")")
        #expect(conflict.name == "t")
        await vm.settle(conflict, keepingPlan: true, in: edits)
        let draft = try #require(edits.drafts.first { $0.original.name == "t" })
        #expect(draft.design.indexes.map(\.name) == ["i", "i"])
        #expect(draft.design.indexes.filter(\.isIncomplete).count == 1)

        draft.design.indexes.removeAll(where: \.isIncomplete)
        let next = try edits.alteration.plannedStatements(dialect: PostgresDialect()).map(\.sql)
        #expect(next.count == 3 && next.first?.hasPrefix("DROP INDEX") == true)
        vm.disconnect()
    }

    /// What was confirmed was the plan as a whole.
    @Test func whatIsStillToBeRemovedHasToBeConfirmedAgain() async throws {
        let (first, second, third) = (Server.table("t", ["a"]), Server.table("u", ["b"]), Server.table("v", ["c"]))
        let server = Server([[first, second, third], [Server.table("t", []), second, third]], failure: .init(statement: 2))
        let vm = try await server.workspace()
        let edits = try await plan(for: ["t", "u", "v"], in: vm)
        edits.change { edited, _ in for place in edited.tables.indices { edited.tables[place].columns.remove(at: 1) } }
        let review = try await run(edits, in: vm)
        #expect(review.isPartlyApplied)
        #expect(edits.tables.map(\.name) == ["u", "v"])
        #expect(removals(in: edits).count == 2)
        expectNoTicks(edits)
        #expect(!edits.allowsReview(of: edits.tables))
        vm.disconnect()
    }

    // MARK: Tables

    /// The table that has the name now has the rows of another one.
    @Test(arguments: [false, true])
    func aTableThatTookAnOldNameIsNotRemoved(isLost: Bool) async throws {
        let (gone, other, third) = (Server.table("a", ["x"]), Server.table("b", ["y"]), Server.table("c", ["a_id"]))
        let server = Server(
            [[gone, other, third], [other, third], [Server.table("a", ["y"]), third]],
            failure: .init(statement: 3, endsReadings: isLost)
        )
        let vm = try await server.workspace()
        let edits = try await plan(for: ["a", "b", "c"], in: vm)
        edits.change { edited, original in
            edited = edited.removing(table: edited.tables[0].id, of: original)
            edited.tables[1].name = "a"
            edited.tables[2].foreignKeys = [ForeignKeyDesign(column: "a_id", referencedTable: "a", referencedColumn: "id")]
        }
        let review = try await run(edits, in: vm)

        #expect(await server.sent.count == 3)
        #expect(review.isPartlyApplied)
        #expect(edits.dropped.isEmpty && removals(in: edits) == [])
        #expect(edits.tables.map(\.name) == ["c"])
        #expect(edits.drafts.filter { $0.design.name == "a" }.count == 1)
        expectNoTicks(edits)
        edits.undo()
        #expect(removals(in: edits) == [])
        vm.disconnect()
    }

    @Test(arguments: [false, true])
    func aNewTableThatTookAnOldNameIsNotRemoved(isLost: Bool) async throws {
        let server = Server(
            [[Server.table("a", ["x"])], [], [Server.table("a", ["y"])]], failure: .init(statement: 3, endsReadings: isLost)
        )
        let vm = try await server.workspace()
        let edits = try await plan(for: ["a"], in: vm)
        var new = TableDesign(name: "a", database: "shop", columns: [
            ColumnDesign(name: "id", type: "integer", isNullable: false, isPrimaryKey: true), ColumnDesign(name: "y", type: "integer", isNullable: false),
        ])
        new.indexes = [IndexDesign(name: "i", columns: ["y"])]
        edits.change { edited, original in
            edited = edited.removing(table: edited.tables[0].id, of: original)
            edited.tables.append(new)
        }
        let review = try await run(edits, in: vm)
        #expect(review.isPartlyApplied)
        #expect(edits.drafts.count == 1 && edits.dropped.isEmpty)
        let draft = try #require(edits.drafts.first)
        #expect(!draft.createsTable && draft.id == new.id)
        #expect(edits.tables.flatMap(\.edits).map(\.name) == ["i"])
        #expect(removals(in: edits) == [])
        vm.disconnect()
    }

    // MARK: Keys

    /// The key was refused after its parent got new names. It means the
    /// column that is called `a` by now, not the one that was.
    @Test(arguments: [false, true])
    func aKeyToASwappedColumnKeepsItsColumn(isLost: Bool) async throws {
        let child = Server.table("u", ["t_a"])
        let server = Server(
            [[Server.table("t", ["a", "b"]), child], [Server.table("t", ["b", "a"]), child]],
            failure: .init(statement: 2, endsReadings: isLost)
        )
        let vm = try await server.workspace()
        let edits = try await plan(for: ["t", "u"], in: vm)
        edits.change { edited, _ in
            Taken.byEachOther.edit(&edited.tables[0])
            edited.tables[1].foreignKeys = [ForeignKeyDesign(column: "t_a", referencedTable: "t", referencedColumn: "a")]
        }
        let review = try await run(edits, in: vm)
        #expect(review.isPartlyApplied)
        #expect(edits.tables.map(\.name) == ["u"])
        let key = try #require(edits.drafts.first { $0.original.name == "u" }?.design.foreignKeys.first)
        #expect(key.referencedTable == "t" && key.referencedColumn == "a")
        vm.disconnect()
    }

    /// "a to c, b to a", and a key to the new a.
    @Test(arguments: [false, true])
    func aKeyToATableThatTookANameKeepsItsTable(isLost: Bool) async throws {
        let (first, second, child) = (Server.table("a", ["x"]), Server.table("b", ["y"]), Server.table("u", ["a_id"]))
        let (third, renamed) = (Server.table("c", ["x"]), Server.table("a", ["y"]))
        let server = Server(
            [[first, second, child], [second, third, child], [renamed, third, child]],
            failure: .init(statement: 3, endsReadings: isLost)
        )
        let vm = try await server.workspace()
        let edits = try await plan(for: ["a", "b", "u"], in: vm)
        edits.change { edited, _ in
            edited.tables[0].name = "c"
            edited.tables[1].name = "a"
            edited.tables[2].foreignKeys = [ForeignKeyDesign(column: "a_id", referencedTable: "a", referencedColumn: "id")]
        }
        let review = try await run(edits, in: vm)
        #expect(review.isPartlyApplied)
        #expect(edits.tables.map(\.name) == ["u"])
        let key = try #require(edits.drafts.first { $0.original.name == "u" }?.design.foreignKeys.first)
        #expect(key.referencedTable == "a" && key.referencedColumn == "id")
        vm.disconnect()
    }

    // MARK: Names and descriptions

    /// The first table got its new name, the second one did not.
    @Test func namesGoAlongOnlyWithTheRenamesThatRan() async throws {
        let server = Server(
            [[Server.table("a", ["x"]), Server.table("b", ["y"])], [Server.table("b", ["y"]), Server.table("c", ["x"])]],
            failure: .init(statement: 2)
        )
        let vm = try await server.savedWorkspace()
        let store = try #require(vm.store), profileID = try #require(vm.activeProfileID)
        let names = SchemaAnnotations(store: store, profileID: profileID, catalog: nil, engine: .mysql)
        let texts = ["a", "b"].map { table in
            SchemaAnnotations.Edit(
                place: SchemaAnnotation.Place(object: SchemaObjectKey(database: "shop", name: table, kind: "table")), field: .displayName,
                value: "Text of \(table)", former: nil
            )
        }
        #expect(try names.confirm(texts, by: nil, seen: [:], at: ObjectSamples.day).isEmpty)

        let edits = try await plan(for: ["a", "b"], in: vm)
        edits.change { edited, _ in
            edited.tables[0].name = "c"
            edited.tables[1].name = "d"
        }
        let review = try await run(edits, in: vm)
        #expect(review.isPartlyApplied)
        let places = Dictionary(try names.all().map { ($0.value, $0.place.object.name) }, uniquingKeysWith: { first, _ in first })
        #expect(places == ["Text of a": "c", "Text of b": "b"])
        vm.disconnect()
    }

    private func names(of table: String, in vm: WorkspaceViewModel) async throws -> AnnotationEditor {
        let object = try #require(vm.objects.first { $0.name == table })
        vm.showObject(object, at: .overview)
        guard case .object(let page)? = vm.activeTab, let names = page.names else { throw DriverError.notConnected }
        await page.waitUntilRead()
        await names.load()
        return names
    }

    /// The page of the removed table closes, so nothing can be typed on it
    /// while the statements run. That of the other one goes on under its name.
    @Test(arguments: [false, true])
    func nothingIsTypedOnAPageThatCloses(isRefused: Bool) async throws {
        let other = Server.table("b", ["y"])
        let server = Server(
            [[Server.table("a", ["x"]), other], [other], [Server.table("a", ["y"])]], failure: isRefused ? Server.Failure(statement: 1) : nil
        )
        let vm = try await server.savedWorkspace()
        let closing = try await names(of: "a", in: vm), going = try await names(of: "b", in: vm)
        let edits = try await plan(for: ["a", "b"], in: vm)
        edits.change { edited, original in
            edited = edited.removing(table: edited.tables[0].id, of: original)
            edited.tables[1].name = "a"
        }
        confirm(edits)
        let review = try #require(vm.review(edits.alteration, isPlanned: true) {})
        await server.holdStatements()
        let commit = review.commit()
        let deadline = ContinuousClock.now + hangLimit
        while await server.sent.isEmpty, ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(2)) }
        #expect(await server.sent.count == 1)

        let title = AnnotationEditor.Spot(column: nil, field: .displayName)
        closing.edit(title)
        closing.toggleNaming()
        #expect(closing.isHeld && closing.draft == nil && !closing.isNaming)
        going.edit(title)
        going.draft?.text = "Bills"
        #expect(!going.isHeld && going.hasUnsavedText)
        await server.release()
        await commit?.value

        #expect((review.error != nil) == isRefused)
        #expect(!closing.isHeld)
        let pages = vm.tabs.compactMap { tab -> ObjectTabState? in
            if case .object(let page) = tab { page } else { nil }
        }
        #expect(pages.map(\.object.name) == (isRefused ? ["a", "b"] : ["a"]))
        #expect(pages.last?.names?.draft?.text == "Bills")
        if isRefused {
            closing.edit(title)
            #expect(closing.draft?.spot == title)
        }
        vm.disconnect()
    }

    // MARK: Open tabs

    private func object(_ name: String) -> SchemaObject { SchemaObject(kind: .table, name: name, database: "shop") }

    /// The grid of a table, once its columns are read.
    private func openGrid(_ name: String, in vm: WorkspaceViewModel) async throws -> TableTabState {
        vm.select(try #require(vm.objects.first { $0.name == name }))
        guard case .table(let grid)? = vm.activeTab else { throw DriverError.notConnected }
        try await DiagramServer.wait { grid.detailLoaded }
        return grid
    }

    /// Stages the deletion of one row.
    private func stage(_ grid: TableTabState) {
        var changes = ChangeSet(table: grid.object.ref, pkColumns: ["id"])
        changes.stageDelete(pk: ["id": .int(1)])
        grid.staging.open(changes, pkColumns: ["id"], buffer: grid.buffer)
        #expect(grid.pendingCount == 1)
    }

    /// Runs the plan, and stages an edit in `grid` while the first statement
    /// has no answer. Staged before the run, it would hold the run back.
    private func run(
        _ edits: SchemaEdits, on server: Server, in vm: WorkspaceViewModel, staging grid: TableTabState?
    ) async throws -> ReviewChangesSheetModel {
        guard let grid else { return try await run(edits, in: vm) }
        confirm(edits)
        let review = try #require(vm.review(edits.alteration, isPlanned: true) {})
        let earlier = await server.sent.count
        await server.holdStatements()
        let commit = review.commit()
        let deadline = ContinuousClock.now + hangLimit
        while await server.sent.count == earlier, ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(2)) }
        #expect(await server.sent.count == earlier + 1)
        stage(grid)
        await server.release()
        await commit?.value
        return review
    }

    /// Every tab once, and the same in the panes.
    private func expectTabs(_ ids: [String], in vm: WorkspaceViewModel, _ location: SourceLocation = #_sourceLocation) {
        #expect(vm.tabs.map(\.id) == ids, sourceLocation: location)
        #expect(vm.groups.flatMap(\.tabIDs) == ids, sourceLocation: location)
    }

    /// The rows of the removed table do not stand under the name that another
    /// one has now, and nothing staged on them reaches its rows.
    @Test(arguments: [false, true])
    func theGridOfARemovedTableDoesNotStandForAnother(isStaged: Bool) async throws {
        let (gone, other) = (Server.table("a", ["x"]), Server.table("b", ["y"]))
        let server = Server([[gone, other], [other], [Server.table("a", ["y"])]])
        let vm = try await server.workspace()
        let stale = try await openGrid("a", in: vm)
        _ = try await openGrid("b", in: vm)
        let edits = try await plan(for: ["a", "b"], in: vm)
        edits.change { edited, original in
            edited = edited.removing(table: edited.tables[0].id, of: original)
            edited.tables[1].name = "a"
        }
        let review = try await run(edits, on: server, in: vm, staging: isStaged ? stale : nil)
        #expect(review.error == nil)
        #expect((edits.failure?.contains("unsaved changes was closed: a.") == true) == isStaged)
        expectTabs([WorkspaceTab.tableID(of: object("a"))], in: vm)
        guard case .table(let left)? = vm.tabs.first else { Issue.record("no grid"); return }
        #expect(left !== stale && left.pendingCount == 0)
        vm.disconnect()
    }

    /// Its grid goes on under the new name, unless edits were staged for the
    /// old one, which another table has now.
    @Test(arguments: [false, true])
    func theGridOfARenamedTableDoesNotStandForAnother(isStaged: Bool) async throws {
        let server = Server([
            [Server.table("a", ["x"]), Server.table("b", ["y"])], [Server.table("b", ["y"]), Server.table("c", ["x"])],
            [Server.table("a", ["y"]), Server.table("c", ["x"])],
        ])
        let vm = try await server.workspace()
        let first = try await openGrid("a", in: vm)
        _ = try await openGrid("b", in: vm)
        let edits = try await plan(for: ["a", "b"], in: vm)
        edits.change { edited, _ in
            edited.tables[0].name = "c"
            edited.tables[1].name = "a"
        }
        let review = try await run(edits, on: server, in: vm, staging: isStaged ? first : nil)
        #expect(review.error == nil)
        #expect((edits.failure?.contains("unsaved changes was closed: a.") == true) == isStaged)
        let left = (isStaged ? ["a"] : ["c", "a"]).map { WorkspaceTab.tableID(of: object($0)) }
        expectTabs(left, in: vm)
        for case .table(let grid) in vm.tabs { #expect(grid !== first && grid.pendingCount == 0) }
        vm.disconnect()
    }

    /// The column with a new name is of the table that took the name of the
    /// first one.
    @Test func aGridIsOrderedByItsOwnColumnAfterTheRenames() async throws {
        let server = Server([
            [Server.table("a", ["x"]), Server.table("b", ["x"])], [Server.table("b", ["x"]), Server.table("c", ["x"])],
            [Server.table("a", ["z"]), Server.table("c", ["x"])],
        ])
        let vm = try await server.workspace()
        let session = try #require(vm.session)
        for name in ["a", "b"] { try await openGrid(name, in: vm).sort(by: "x", ascending: true, session: session) }
        let edits = try await plan(for: ["a", "b"], in: vm)
        edits.change { edited, _ in
            edited.tables[0].name = "c"
            edited.tables[1].name = "a"
            edited.tables[1].columns[1].name = "z"
        }
        let review = try await run(edits, in: vm)
        #expect(review.error == nil)
        expectTabs(["c", "a"].map { WorkspaceTab.tableID(of: object($0)) }, in: vm)
        let order = vm.tabs.map { tab -> String? in
            if case .table(let grid) = tab { grid.sortColumn } else { nil }
        }
        #expect(order == ["x", "z"])
        vm.disconnect()
    }

    /// Nobody else has the name, so the edits stay to be read.
    @Test func theGridOfARemovedTableKeepsItsEdits() async throws {
        let server = Server([[Server.table("a", ["x"]), Server.table("b")], [Server.table("b")]])
        let vm = try await server.workspace()
        let grid = try await openGrid("a", in: vm)
        let edits = try await plan(for: ["a"], in: vm)
        edits.change { $0 = $0.removing(table: $0.tables[0].id, of: $1) }
        let review = try await run(edits, on: server, in: vm, staging: grid)
        #expect(review.error == nil && edits.failure == nil)
        expectTabs([WorkspaceTab.tableID(of: object("a"))], in: vm)
        #expect(grid.pendingCount == 1)
        vm.disconnect()
    }

    enum Taking: CaseIterable, CustomTestStringConvertible {
        case planned, plannedNew, byADesigner

        var testDescription: String { "\(self)" }
    }

    /// The grid of a table that an earlier run removed still has edits. No
    /// statement is sent that would close it, whoever plans that, until they
    /// are discarded.
    @Test(arguments: Taking.allCases)
    func stagedEditsHoldBackWhoTakesTheName(taking: Taking) async throws {
        let (gone, other, new) = (Server.table("a", ["x"]), Server.table("b", ["y"]), Server.table("a", ["y"]))
        let server = Server([[gone, other], [other], taking == .plannedNew ? [other, new] : [new]])
        let vm = try await server.workspace()
        let grid = try await openGrid("a", in: vm)
        let edits = try await plan(for: ["a"], in: vm)
        edits.change { $0 = $0.removing(table: $0.tables[0].id, of: $1) }
        _ = try await run(edits, on: server, in: vm, staging: grid)
        #expect(grid.pendingCount == 1)

        var alteration: TableAlteration
        if taking == .plannedNew {
            var table = TableDesign(name: "a", database: "shop")
            table.columns = [ColumnDesign(name: "id", type: "integer", isNullable: false, isPrimaryKey: true)]
            edits.change { edited, _ in edited.tables.append(table) }
            alteration = edits.alteration
        } else {
            let original = try #require(await vm.tableDesign(of: object("b")))
            var renamed = original
            renamed.name = "a"
            alteration = TableAlteration(original: original, edited: renamed, driver: .mysql)
            if taking == .planned {
                let draft = edits.take(original)
                edits.change { edited, _ in
                    guard let place = edited.tables.firstIndex(where: { $0.id == draft.id }) else { return }
                    edited.tables[place].name = "a"
                }
                alteration = edits.alteration
            }
        }
        let isPlanned = taking != .byADesigner
        #expect(vm.unsavedGridReason(in: alteration, isPlanned: isPlanned)?.contains("had this name before") == true)
        let review = try #require(vm.review(alteration, isPlanned: isPlanned) {})
        await review.commit()?.value
        #expect(review.error?.contains("had this name before") == true)
        #expect(!review.isPartlyApplied && review.canCommit)
        #expect(await server.sent.count == 1)
        #expect(grid.pendingCount == 1 && vm.tabs.count == 1)

        grid.staging.discard()
        await review.commit()?.value
        #expect(review.error == nil)
        #expect(await server.sent.count == 2)
        #expect(vm.tabs.isEmpty)
        vm.disconnect()
    }

    /// The same for the details of the tables. What is open of the removed
    /// one closes also where no other table takes its name.
    @Test(arguments: [false, true])
    func theDetailsOfARemovedTableDoNotStandForAnother(takesName: Bool) async throws {
        let (gone, other) = (Server.table("a", ["x"]), Server.table("b", ["y"]))
        let vm = try await Server([[gone, other], [other], [Server.table("a", ["y"])]]).workspace()
        for name in ["a", "b"] {
            let state = try #require(vm.newObjectState(of: object(name), at: .definition))
            vm.openTab(.object(state))
        }
        guard case .object(let stale)? = vm.tabs.first else { Issue.record("no details"); return }
        let edits = try await plan(for: takesName ? ["a", "b"] : ["a"], in: vm)
        edits.change { edited, original in
            edited = edited.removing(table: edited.tables[0].id, of: original)
            if takesName { edited.tables[1].name = "a" }
        }
        let review = try await run(edits, in: vm)
        #expect(review.error == nil)
        expectTabs([WorkspaceTab.objectID(of: object(takesName ? "a" : "b"))], in: vm)
        guard case .object(let left)? = vm.tabs.first else { Issue.record("no details are left"); return }
        #expect(left !== stale && left.section == .definition)
        vm.disconnect()
    }

    /// The same for the diagrams around one table each.
    @Test func theDiagramOfARemovedTableDoesNotStandForAnother() async throws {
        let (gone, other) = (Server.table("a", ["x"]), Server.table("b", ["y"]))
        let vm = try await Server([[gone, other], [other], [Server.table("a", ["y"])]]).workspace()
        for name in ["a", "b"] { vm.openDiagram(.table(object(name))) }
        guard case .diagram(let shown)? = vm.activeTab else { Issue.record("no diagram"); return }
        #expect(vm.tabs.count == 2)
        let edits = try await plan(for: ["a", "b"], in: vm)
        edits.change { edited, original in
            edited = edited.removing(table: edited.tables[0].id, of: original)
            edited.tables[1].name = "a"
        }
        let review = try await run(edits, in: vm)
        #expect(review.error == nil)
        expectTabs([WorkspaceTab.diagramID(of: .table(object("a")))], in: vm)
        guard case .diagram(let left)? = vm.tabs.first else { Issue.record("no diagram is left"); return }
        #expect(left === shown)
        vm.disconnect()
    }

    // MARK: Windows of their own

    private func diagram(_ tab: WorkspaceTab?) throws -> DiagramTabState {
        guard case .diagram(let state)? = tab else { throw DriverError.notConnected }
        return state
    }

    /// The last diagram lists what is still planned and shows the review, so
    /// it keeps its window, also beside a table that takes the old name.
    @Test(arguments: [false, true])
    func theWindowOfADiagramKeepsTheRestOfThePlan(takesName: Bool) async throws {
        let (first, second, third) = (Server.table("a", ["x"]), Server.table("b", ["y"]), Server.table("d"))
        let (moved, taken) = (Server.table("c", ["x"]), Server.table("a", ["y"]))
        let steps = takesName ? [[first, second, third], [moved, second, third], [moved, taken, third]] : [[first, third], [moved, third]]
        let vm = try await Server(steps, failure: .init(statement: steps.count)).workspace()
        var windows: [String] = []
        for name in takesName ? ["a", "b"] : ["a"] {
            vm.openDiagram(.table(object(name)))
            windows.append(vm.detachTab(try #require(vm.activeTabID)))
        }
        let shown = try vm.tabs.map { try diagram($0) }
        let edits = try await plan(for: takesName ? ["a", "b", "d"] : ["a", "d"], in: vm)
        edits.change { edited, _ in
            edited.tables[0].name = "c"
            if takesName { edited.tables[1].name = "a" }
            edited.tables[edited.tables.count - 1].columns.append(ColumnDesign(name: "z", type: "integer"))
        }
        let review = try await run(edits, in: vm)

        #expect(review.isPartlyApplied && review.partialNote != nil)
        #expect(edits.tables.map(\.name) == ["d"])
        #expect(vm.plannedSchema(in: nil) === edits)
        #expect(vm.tabs.map(\.id) == windows)
        #expect(vm.detachedTabIDs == Set(windows) && vm.groups.isEmpty)
        let left = try vm.tabs.map { try diagram($0) }
        #expect(left.map { ObjectIdentifier($0) } == shown.map { ObjectIdentifier($0) })
        let names = (takesName ? ["c", "a"] : ["c"]).map { WorkspaceTab.diagramID(of: .table(object($0))) }
        #expect(left.map { WorkspaceTab.diagramID(of: $0.subject) } == names)

        // The sidebar still finds it, by the new name.
        var opened: [String] = []
        vm.showDetachedTab = { opened.append($0) }
        vm.openDiagram(.table(object("c")))
        #expect(opened == [windows[0]] && vm.tabs.count == windows.count)

        for window in windows {
            #expect(edits.hasEdits)
            vm.closeDetachedTab(window)
        }
        #expect(!edits.hasEdits && vm.tabs.isEmpty)
        vm.disconnect()
    }

    /// Another designer renames the table, and that succeeds.
    @Test func theWindowOfADiagramKeepsThePlanOfAnotherTable() async throws {
        let (table, other) = (Server.table("a", ["x"]), Server.table("d"))
        let vm = try await Server([[table, other], [Server.table("c", ["x"]), other]]).workspace()
        vm.openDiagram(.table(object("a")))
        let window = vm.detachTab(try #require(vm.activeTabID))
        let edits = try await plan(for: ["d"], in: vm)
        edits.change { edited, _ in edited.tables[0].columns.append(ColumnDesign(name: "z", type: "integer")) }

        let original = try #require(await vm.tableDesign(of: object("a")))
        var renamed = original
        renamed.name = "c"
        let review = try #require(vm.reviewAlteration(original: original, edited: renamed) {})
        await review.commit()?.value
        #expect(review.error == nil)
        #expect(edits.tables.map(\.name) == ["d"])
        #expect(vm.tabs.map(\.id) == [window])
        #expect(try diagram(vm.tabs.first).subject == .table(object("c")))
        vm.disconnect()
    }

    /// The designer of a renamed table shows the review and its error too.
    @Test func theWindowOfADesignerStaysAfterARename() async throws {
        let (table, other) = (Server.table("a", ["x"]), Server.table("d"))
        let server = Server([[table, other], [Server.table("c", ["x"]), other]], failure: .init(statement: 2))
        let vm = try await server.workspace()
        let edits = try await plan(for: ["a", "d"], in: vm)
        let draft = edits.drafts[0]
        vm.showDesigner(draft)
        let window = vm.detachTab(try #require(vm.activeTabID))
        edits.change { edited, _ in
            edited.tables[0].name = "c"
            edited.tables[1].columns.append(ColumnDesign(name: "z", type: "integer"))
        }
        let review = try await run(edits, in: vm)
        #expect(review.isPartlyApplied)
        #expect(vm.tabs.map(\.id) == [window] && vm.detachedTabIDs == [window])
        #expect(vm.hasDesigner(of: draft) && draft.original.name == "c")

        // Opened again it is an ordinary tab, whose ID has the name.
        vm.closeDetachedTab(window)
        vm.showDesigner(draft)
        #expect(vm.tabs.map(\.id) == [WorkspaceTab.alterID(of: draft.original)])
        vm.disconnect()
    }

    /// The review is open on the diagram of the removed table, and has the
    /// error of a later statement.
    @Test func theDiagramWithTheReviewStays() async throws {
        let (gone, other, third) = (Server.table("a", ["x"]), Server.table("b", ["y"]), Server.table("d"))
        let steps = [[gone, other, third], [other, third], [Server.table("a", ["y"]), third]]
        let vm = try await Server(steps, failure: .init(statement: 3)).workspace()
        for name in ["a", "b"] { vm.openDiagram(.table(object(name))) }
        let shown = try diagram(vm.tabs.first)
        let edits = try await plan(for: ["a", "b", "d"], in: vm)
        edits.change { edited, original in
            edited = edited.removing(table: edited.tables[0].id, of: original)
            edited.tables[1].name = "a"
            edited.tables[2].columns.append(ColumnDesign(name: "z", type: "integer"))
        }
        confirm(edits)
        let review = try #require(vm.review(edits.alteration, isPlanned: true) {})
        shown.schemaReview = review
        await review.commit()?.value
        #expect(review.isPartlyApplied && review.error != nil)
        expectTabs([WorkspaceTab.diagramID(of: .table(object("a")))], in: vm)
        let left = try diagram(vm.tabs.first)
        #expect(left === shown && left.schemaReview === review)
        #expect(edits.tables.map(\.name) == ["d"])
        vm.disconnect()
    }

    /// And for the designers, where a part of the plan is left.
    @Test func theDesignerOfARemovedTableDoesNotStandForAnother() async throws {
        let (gone, other, third) = (Server.table("a", ["x"]), Server.table("b", ["y"]), Server.table("c", ["a_id"]))
        let server = Server(
            [[gone, other, third], [other, third], [Server.table("a", ["y"]), third]], failure: .init(statement: 3)
        )
        let vm = try await server.workspace()
        let edits = try await plan(for: ["a", "b", "c"], in: vm)
        edits.change { edited, original in
            edited = edited.removing(table: edited.tables[0].id, of: original)
            edited.tables[1].name = "a"
            edited.tables[2].foreignKeys = [ForeignKeyDesign(column: "a_id", referencedTable: "a", referencedColumn: "id")]
        }
        let renamed = edits.drafts[1]
        vm.showDesigner(edits.drafts[0])
        vm.showDesigner(renamed)
        #expect(vm.tabs.count == 2)
        let review = try await run(edits, in: vm)
        #expect(review.isPartlyApplied)
        expectTabs([WorkspaceTab.alterTable(renamed).id], in: vm)
        guard case .alterTable(let left)? = vm.tabs.first else { Issue.record("no designer is left"); return }
        #expect(left === renamed && left.original.name == "a")
        vm.disconnect()
    }

    /// Each designer stays in its pane under the new name, also when the
    /// table that takes a name was planned before the one that gives it up.
    @Test func theDesignersOfRenamedTablesBothStay() async throws {
        let (first, second, third) = (Server.table("a", ["x"]), Server.table("b", ["y"]), Server.table("d"))
        let (moved, taking) = (Server.table("c", ["x"]), Server.table("a", ["y"]))
        let server = Server(
            [[first, second, third], [second, moved, third], [taking, moved, third]], failure: .init(statement: 3)
        )
        let vm = try await server.workspace()
        let edits = try await plan(for: ["b", "a", "d"], in: vm)
        edits.change { edited, _ in
            edited.tables[0].name = "a"
            edited.tables[1].name = "c"
            edited.tables[2].columns.append(ColumnDesign(name: "z", type: "integer"))
        }
        let designers = Array(edits.drafts.prefix(2))
        for draft in designers { vm.showDesigner(draft) }
        let review = try await run(edits, in: vm)
        #expect(review.isPartlyApplied)
        #expect(designers.map(\.original.name) == ["a", "c"])
        expectTabs(designers.map { WorkspaceTab.alterID(of: $0.original) }, in: vm)
        vm.disconnect()
    }

    // MARK: Nobody knows

    /// The connection went before the answer. Whether the column is gone or
    /// not, it is not planned for removal any more, and the plan says so.
    @Test(arguments: [false, true])
    func aStatementWithoutAnAnswerEndsThePlanOfItsTable(isApplied: Bool) async throws {
        let (first, second, third) = (Server.table("t", ["a"]), Server.table("u", ["b"]), Server.table("v"))
        let done = Server.table("t", [])
        let server = Server(
            [[first, second, third], [done, second, third], [done, Server.table("u", []), third]],
            failure: .init(statement: 2, error: DriverError.connectionLost("reset"), isApplied: isApplied)
        )
        let vm = try await server.workspace()
        let edits = try await plan(for: ["t", "u", "v"], in: vm)
        edits.change { edited, _ in
            for place in 0..<2 { edited.tables[place].columns.remove(at: 1) }
            edited.tables[2].columns.append(ColumnDesign(name: "c", type: "integer"))
        }
        let review = try await run(edits, in: vm)
        #expect(review.isPartlyApplied && !review.canCommit)
        #expect(edits.tables.map(\.name) == ["v"])
        #expect(removals(in: edits) == [])
        #expect(edits.failure?.contains(": u.") == true && review.partialNote?.contains(": u.") == true)
        let read = try #require(edits.drafts.first { $0.original.name == "u" })
        #expect(read.original.columns.map(\.name) == (isApplied ? ["id"] : ["id", "b"]))
        edits.undo()
        #expect(removals(in: edits) == [])
        vm.disconnect()
    }

    /// Stop, with nothing before it. The same statements must not run again.
    @Test func aFirstStatementThatWasStoppedCannotBeRepeated() async throws {
        let server = Server([[Server.table("t", ["a"])]], failure: .init(statement: 1, error: DriverError.cancelled))
        let vm = try await server.workspace()
        let edits = try await plan(for: ["t"], in: vm)
        edits.change { edited, _ in edited.tables[0].columns.remove(at: 1) }
        let review = try await run(edits, in: vm)
        #expect(review.isPartlyApplied && !review.canCommit)
        #expect(!edits.hasEdits && edits.failure?.contains(": t.") == true)
        vm.disconnect()
    }

    /// The table is not what the statements should have made of it, so what
    /// ran is not known either.
    @Test func aReadingThatDoesNotFitEndsThePlanOfItsTable() async throws {
        let other = Server.table("u")
        let server = Server([[Server.table("t", ["a", "b"]), other], [Server.table("t", ["z"]), other]], failure: .init(statement: 2))
        let vm = try await server.workspace()
        let edits = try await plan(for: ["t", "u"], in: vm)
        // The key comes last, so a part of the plan for t is left.
        edits.change { edited, _ in
            edited.tables[0].columns.remove(at: 1)
            edited.tables[0].foreignKeys = [ForeignKeyDesign(column: "b", referencedTable: "u", referencedColumn: "id")]
            edited.tables[1].columns.append(ColumnDesign(name: "c", type: "integer"))
        }
        let review = try await run(edits, in: vm)
        #expect(review.isPartlyApplied)
        #expect(edits.tables.map(\.name) == ["u"])
        #expect(edits.failure?.contains(": t.") == true)
        #expect(edits.drafts.first { $0.original.name == "t" }?.design.columns.map(\.name) == ["id", "z"])
        #expect(removals(in: edits) == [])
        vm.disconnect()
    }

    /// Whether the statement ran or not, it is not planned any more.
    @Test func aRunThatOutlivesItsConnectionReachesThePlan() async throws {
        let server = Server([[Server.table("t", ["a"])], [Server.table("t", [])]])
        let vm = try await server.workspace()
        let edits = try await plan(for: ["t"], in: vm)
        edits.change { edited, _ in edited.tables[0].columns.remove(at: 1) }
        confirm(edits)
        let review = try #require(vm.review(edits.alteration, isPlanned: true) {})
        await server.holdStatements()
        let run = review.commit()
        let deadline = ContinuousClock.now + hangLimit
        while await server.sent.isEmpty, ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(2)) }
        #expect(await server.sent.count == 1)
        vm.disconnect()
        await server.release()
        await run?.value
        #expect(!edits.hasEdits && removals(in: edits) == [])
        expectNoTicks(edits)
    }

    /// A stop that comes before anything was sent leaves the plan, and says
    /// that nothing is in the database.
    @Test func aStopBeforeTheRunSaysThatNothingWasApplied() async throws {
        let server = Server([[Server.table("t", ["a"])]])
        let vm = try await server.workspace()
        let edits = try await plan(for: ["t"], in: vm)
        edits.change { edited, _ in edited.tables[0].columns.remove(at: 1) }
        confirm(edits)
        let review = try #require(vm.review(edits.alteration, isPlanned: true) {})
        let commit = review.commit()
        commit?.cancel()
        await commit?.value
        #expect(await server.sent.isEmpty)
        #expect(review.error == "The run was stopped before its changes were saved, so nothing was applied.")
        #expect(!review.isPartlyApplied && removals(in: edits).count == 1)
        vm.disconnect()
    }

    /// The statements that bring a key back belong to the connection of the
    /// run, and another one can be open when it ends.
    @Test func whatBringsAKeyBackSaysWhereItBelongs() async throws {
        let (server, other) = (Server([[Server.table("t")]]), Server([[Server.table("t")]]))
        let (vm, workspace) = (try await server.workspace(), try await other.workspace())
        let (own, former) = (try #require(vm.session), try #require(workspace.session))
        let key = "ALTER TABLE t ADD CONSTRAINT k FOREIGN KEY (a) REFERENCES u (a)"
        vm.openRestoring([key], of: own)
        vm.openRestoring([key], of: former)
        #expect(vm.tabs.map(\.title) == ["Restore foreign key", "Restore foreign key (\(former.displayName))"])
        vm.disconnect()
        workspace.disconnect()
    }

    // MARK: Read again

    /// Nothing is left to do for the table, and its designer goes on with the
    /// words of the server.
    @Test func aTableThatIsDoneIsReadAgain() async throws {
        let (table, other) = (Server.table("t"), Server.table("u", ["b"]))
        let server = Server([[table, other], [Server.table("t", ["c"]), other]], failure: .init(statement: 2))
        let vm = try await server.workspace()
        let edits = try await plan(for: ["t", "u"], in: vm)
        edits.change { edited, _ in
            // Added columns come in the order of the tables.
            edited.tables[0].columns.append(ColumnDesign(name: "c", type: "int", isNullable: false))
            edited.tables[1].columns.append(ColumnDesign(name: "d", type: "int"))
        }
        let done = edits.drafts[0]
        vm.showDesigner(done)
        let review = try await run(edits, in: vm)
        #expect(review.isPartlyApplied)
        #expect(edits.tables.map(\.name) == ["u"])
        #expect(done.original.columns.map(\.type) == ["integer", "integer"])
        #expect(!done.isWorkedOut && !done.hasEdits && edits.draftWith(id: done.id) === done)
        vm.disconnect()
    }

    /// Somebody else gave a column another type while the plan ran. The next
    /// review has to show that.
    @Test func whatOthersChangedInAnotherTableIsLeftToTheReview() async throws {
        let (table, other) = (Server.table("t", ["a"]), Server.table("u", ["b"]))
        let changed = TableDetail(
            ref: other.ref, columns: other.columns.map { column in
                ColumnInfo(
                    name: column.name, declaredType: column.name == "b" ? "bigint" : column.declaredType, isNullable: column.isNullable,
                    defaultValue: column.defaultValue, isPrimaryKey: column.isPrimaryKey
                )
            }, indexes: [], foreignKeys: [], uniqueKeys: other.uniqueKeys
        )
        let server = Server([[table, other], [Server.table("t", []), changed]], failure: .init(statement: 2))
        let vm = try await server.workspace()
        let edits = try await plan(for: ["t", "u"], in: vm)
        edits.change { edited, _ in for place in edited.tables.indices { edited.tables[place].columns.remove(at: 1) } }
        let review = try await run(edits, in: vm)
        #expect(review.isPartlyApplied && !edits.isUnread)
        let left = try #require(edits.drafts.first { $0.original.name == "u" })
        #expect(edits.tables.map(\.name) == ["u"] && left.original.columns.map(\.type) == ["integer", "integer"])
        #expect(edits.failure == nil)
        vm.disconnect()
    }

    // MARK: Without a reading

    /// In a transaction of PostgreSQL a table that cannot be read is not one
    /// that is gone, and the refused reading does not end the transaction.
    @Test func aRefusedReadingInATransactionIsNoRemoval() async throws {
        let connection = RecordedConnection(matching: .contains, replies: [])
        let vm = try WorkspaceViewModel(storePath: ":memory:")
        let session = Session(
            id: UUID(), profileID: nil, isProduction: false, config: ConnectionConfig(driver: .postgres, name: "Shop", database: "shop"),
            connection: connection, capabilities: Capabilities(transactions: true), dialect: PostgresDialect(),
            driverDisplayName: "PostgreSQL", tunnel: nil, recordHistory: false
        )
        vm.session = session
        vm.catalog = SchemaCatalog(session: session)
        #expect(await vm.transaction.begin(session: session))
        #expect(vm.transaction.isActive)
        let edits = SchemaEdits(database: nil, driver: .postgres)
        let error = await #expect(throws: DriverError.self) {
            _ = try await vm.currentDesign(of: TableRef(database: "public", name: "t"), in: edits)
        }
        // The connection of the test has no table to tell of.
        guard case .unsupported? = error else { Issue.record("another error"); return }
        let sent = connection.statements
        let set = try #require(sent.firstIndex { $0.hasPrefix("SAVEPOINT") })
        let undone = try #require(sent.firstIndex { $0.hasPrefix("ROLLBACK TO") })
        #expect(set < undone)
        #expect(!sent.contains("ROLLBACK") && vm.transaction.isActive)
    }

    /// The table is there, whatever becomes of the list, and is not made
    /// twice.
    @Test func aRunThatIsDoneIsNoFailureWithoutTheList() async throws {
        let server = Server([[Server.table("t")], [Server.table("t"), Server.table("n")]])
        await server.endReadings(at: 1)
        let vm = try await server.workspace()
        let edits = vm.plannedSchema(in: nil)
        var new = TableDesign(name: "n", database: "shop")
        new.columns = [ColumnDesign(name: "id", type: "integer", isNullable: false, isPrimaryKey: true)]
        edits.change { edited, _ in edited.tables.append(new) }
        var isApplied = false
        let review = try #require(vm.review(edits.alteration, isPlanned: true) { isApplied = true })
        await review.commit()?.value
        #expect(review.error == nil && isApplied && !edits.hasEdits)
        #expect(await server.sent.count == 1)
        vm.disconnect()
    }

    /// The next review reads first, and what goes is confirmed after that.
    @Test func thePlanIsReadBeforeTheNextReview() async throws {
        let (first, second) = (Server.table("t", ["a"]), Server.table("u", ["b"]))
        let server = Server(
            [[first, second], [Server.table("t", []), second]], failure: .init(statement: 2, endsReadings: true)
        )
        let vm = try await server.workspace()
        let edits = try await plan(for: ["t", "u"], in: vm)
        edits.change { edited, _ in for place in edited.tables.indices { edited.tables[place].columns.remove(at: 1) } }
        let review = try await run(edits, in: vm)
        #expect(review.partialNote?.contains("could not be read again") == true)
        #expect(edits.isUnread && edits.failure?.contains("could not be read again") == true)
        #expect(edits.tables.map(\.name) == ["u"])
        expectNoTicks(edits)

        // Nothing has to be confirmed for the reading.
        #expect(edits.allowsReview(of: edits.tables))
        #expect(await vm.readAgain(edits).isEmpty && edits.isUnread)
        await server.answerReadings()
        #expect(await vm.readAgain(edits).isEmpty && !edits.isUnread)
        #expect(edits.tables.map(\.name) == ["u"] && !edits.allowsReview(of: edits.tables))
        vm.disconnect()
    }
}
