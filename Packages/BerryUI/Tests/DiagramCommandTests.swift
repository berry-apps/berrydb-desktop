import BerryDiagram
import BerryDriverKit
import Foundation
import Testing

@testable import BerryCore
@testable import BerryUI

/// Commands on a diagram that read tables, and what they are not to be asked
/// for: names that are taken, and tables that are to go.
@MainActor
@Suite("Commands that change tables on a diagram")
struct DiagramCommandTests {
    @MainActor
    private struct Shop {
        let vm: WorkspaceViewModel
        let state: DiagramTabState
        var edits: SchemaEdits { vm.plannedSchema(in: state.subject.catalog) }

        func card(_ name: String) -> DiagramNodeID { DiagramNodeID(TableRef(database: "shop", name: name)) }
        func perform(_ command: DiagramSchemaCommand) async { await vm.plan(command, on: state)?.value }
    }

    private func shop(_ server: SteppedServer) async throws -> Shop {
        let vm = try await server.workspace()
        vm.openDiagram(.schema("shop", name: "shop", catalog: nil))
        guard case .diagram(let state)? = vm.activeTab else { throw DriverError.notConnected }
        try await DiagramServer.wait { state.reading != nil }
        return Shop(vm: vm, state: state)
    }

    private func tables(_ names: String...) -> [TableDetail] { names.map { SteppedServer.table($0) } }

    // MARK: While tables are read

    @Test func aCommandThatIsStoppedPlansNothing() async throws {
        let server = SteppedServer([tables("orders", "customers")])
        let shop = try await shop(server)
        let edits = shop.edits
        await server.hold()
        let task = try #require(shop.vm.plan(.removeTable(shop.card("orders")), on: shop.state))
        try await DiagramServer.wait { edits.isReadingSlow }
        #expect(edits.reading != nil)

        edits.stopReading()
        #expect(edits.reading == nil && !edits.isReadingSlow)
        await server.release()
        await task.value
        #expect(!edits.hasEdits && edits.failure == nil && edits.drafts.isEmpty)
        shop.vm.disconnect()
    }

    /// Only the form that was asked for last opens.
    @Test func aLaterCommandTakesThePlaceOfOneThatReads() async throws {
        let server = SteppedServer([tables("orders", "customers")])
        let shop = try await shop(server)
        await server.hold()
        let first = shop.vm.plan(.addColumn(shop.card("orders")), on: shop.state)
        let second = shop.vm.plan(.renameTable(shop.card("customers")), on: shop.state)
        await server.release()
        await first?.value
        await second?.value
        guard case .table(let form)? = shop.state.schemaForm else { Issue.record("no form"); return }
        #expect(form.design.name == "customers")
        #expect(shop.edits.reading == nil)
        shop.vm.disconnect()
    }

    /// A form names a column by its id, also after the table was read again.
    @Test func aFormSavesAfterItsTableWasReadAgain() async throws {
        let shop = try await shop(SteppedServer([tables("orders")]))
        await shop.perform(.editColumn("id", of: shop.card("orders")))
        guard case .column(let form)? = shop.state.schemaForm else { Issue.record("no form"); return }
        await shop.perform(.editTable(shop.card("orders")))
        form.column.name = "number"
        form.save()
        #expect(shop.edits.tables.flatMap(\.edits).map(\.name) == ["number"])
        shop.vm.disconnect()
    }

    // MARK: Names

    @Test func aNameThatAnotherTableHasIsRefused() async throws {
        let server = SteppedServer([tables("orders", "customers")])
        let shop = try await shop(server)
        await shop.perform(.renameTable(shop.card("orders")))
        guard case .table(let form)? = shop.state.schemaForm else { Issue.record("no form"); return }
        #expect(form.problem == nil)
        form.design.name = "customers"
        #expect(form.problem != nil)
        form.save()
        #expect(!shop.edits.hasEdits)

        // The form is not the only way: a designer takes any name.
        let draft = try #require(shop.edits.drafts.first)
        draft.design.name = "customers"
        draft.isHeldByDiagram = true
        await shop.vm.reviewPlannedSchema(on: shop.state)
        #expect(shop.state.schemaReview == nil)
        #expect(shop.edits.failure?.contains("“customers”") == true)
        #expect(await server.sent.isEmpty)
        shop.vm.disconnect()
    }

    /// The name is free once the plan takes it from its table.
    @Test func aNameThatThePlanFreesIsNotTaken() async throws {
        let shop = try await shop(SteppedServer([tables("orders", "customers")]))
        await shop.perform(.renameTable(shop.card("customers")))
        guard case .table(let freed)? = shop.state.schemaForm else { Issue.record("no form"); return }
        freed.design.name = "clients"
        freed.save()
        await shop.perform(.renameTable(shop.card("orders")))
        guard case .table(let form)? = shop.state.schemaForm else { Issue.record("no form"); return }
        form.design.name = "customers"
        #expect(form.problem == nil)
        shop.vm.disconnect()
    }

    // MARK: A table that is to go

    /// Its designer says so, and applying a change there does not take the
    /// removal back, nor confirm it.
    @Test func theDesignerOfATableToBeRemovedLeavesTheRemoval() async throws {
        let server = SteppedServer([tables("orders"), [SteppedServer.table("orders", ["note"])]])
        let shop = try await shop(server)
        await shop.perform(.removeTable(shop.card("orders")))
        let edits = shop.edits
        let id = try #require(edits.tables.first?.id)
        edits.acknowledge(id, true)

        let object = try #require(shop.vm.objects.first { $0.name == "orders" })
        shop.vm.openAlterTable(try #require(await shop.vm.tableDesign(of: object)))
        guard case .alterTable(let draft)? = shop.vm.activeTab else { Issue.record("no designer"); return }
        #expect(shop.vm.removal(of: draft) === edits)
        draft.design.columns.append(ColumnDesign(name: "note", type: "integer"))
        let review = try #require(shop.vm.reviewAlteration(original: draft.original, edited: draft.design) {})
        await review.commit()?.value
        #expect(review.error == nil)
        #expect(edits.tables.map(\.isRemoved) == [true] && edits.acknowledged.isEmpty)
        #expect(draft.original.columns.map(\.name) == ["id", "note"])

        shop.vm.keepTable(of: draft, in: edits)
        #expect(shop.vm.removal(of: draft) == nil && !edits.hasEdits)
        shop.vm.disconnect()
    }
}
