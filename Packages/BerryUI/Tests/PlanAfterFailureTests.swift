import BerryDriverKit
import Foundation
import Testing

@testable import BerryCore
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

    // MARK: Without a reading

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
