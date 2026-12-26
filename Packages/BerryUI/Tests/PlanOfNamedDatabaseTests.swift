import BerryDriverKit
import Foundation
import Testing

@testable import BerryCore
@testable import BerryUI

/// On MySQL the name of an object carries its database, so the objects and
/// diagrams have no catalog, and a design that is about to run has one.
@MainActor
@Suite("Plan of a database that names carry")
struct PlanOfNamedDatabaseTests {
    private func design(_ name: String, in vm: WorkspaceViewModel) async throws -> TableDesign {
        let table = try #require(vm.objects.first { $0.name == name })
        return try #require(await vm.tableDesign(of: table))
    }

    private func columns(of table: String, on state: DiagramTabState) -> [String]? {
        state.reading?.model.tables.first { $0.ref.name == table }?.columns.map(\.name)
    }

    /// Two designers run together, and one of them is open for a table that
    /// was changed on the diagram.
    @Test func designersThatRunTogetherReachThePlanAndTheDiagram() async throws {
        let (orders, customers) = (SteppedServer.table("orders"), SteppedServer.table("customers"))
        let (noted, taxed) = (SteppedServer.table("orders", ["note"]), SteppedServer.table("customers", ["vat"]))
        let server = SteppedServer([[orders, customers], [noted, customers], [noted, taxed]])
        let vm = try await server.workspace()
        vm.openDiagram(.schema("shop", name: "shop", catalog: nil))
        guard case .diagram(let state)? = vm.activeTab else { Issue.record("no diagram"); return }
        try await DiagramServer.wait { state.reading != nil }
        #expect(columns(of: "orders", on: state) == ["id"])

        let edits = vm.plannedSchema(in: state.subject.catalog)
        let first = edits.take(try await design("orders", in: vm))
        edits.change { edited, _ in edited.tables[0].columns.append(ColumnDesign(name: "note", type: "integer")) }
        vm.showDesigner(first)
        vm.openAlterTable(try await design("customers", in: vm))
        let second = try #require(edits.drafts.last)
        second.design.columns.append(ColumnDesign(name: "vat", type: "integer"))
        #expect(vm.plan(for: state) != nil)

        let review = try #require(vm.review([first, second]) {})
        await review.commit()?.value
        #expect(review.error == nil)
        #expect(await server.sent.count == 2)
        #expect(!edits.hasEdits && vm.plan(for: state) == nil)
        try await DiagramServer.wait { columns(of: "orders", on: state)?.contains("note") == true }
        #expect(columns(of: "customers", on: state) == ["id", "vat"])
        vm.disconnect()
    }

    /// The name of the database reaches the key of the plan in every way that
    /// it is written.
    @Test func aDatabaseHasOnePlan() async throws {
        let vm = try await SteppedServer([[SteppedServer.table("orders")]]).workspace()
        #expect(vm.listedDatabase == "shop")
        #expect(vm.plannedSchema(in: "shop") === vm.plannedSchema(in: nil))
        vm.disconnect()
    }
}
