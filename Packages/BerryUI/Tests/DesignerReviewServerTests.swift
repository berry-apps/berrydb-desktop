import BerryDiagram
import BerryDriverKit
import BerryDriverMySQL
import BerryDriverTestKit
import BerryStore
import Foundation
import Testing

@testable import BerryCore
@testable import BerryUI

/// A review that fails half-way on MySQL and MariaDB, which commit each
/// statement.
@MainActor
@Suite("Designer review on MySQL", .serialized, .enabled(if: !TestServer.mysqlFamily.isEmpty))
struct DesignerReviewServerTests {
    /// A workspace on a database of its own with `orders`, which has a row
    /// and a key to `customers`.
    private func withWorkspace(_ server: TestServer, _ body: (WorkspaceViewModel, Session) async throws -> Void) async throws {
        DriverRegistry.register(MySQLDriver.self)
        let database = "berry_review_\(UUID().uuidString.prefix(8).lowercased())"
        let setup = try await MySQLDriver().connect(ConnectionConfig(
            driver: .mysql, name: "setup", host: server.host, port: server.port, username: server.username,
            password: server.password, database: server.database
        ))
        func run(_ sql: String) async throws { for try await _ in setup.execute(sql) {} }
        let store = TemporaryStoreFile()
        var failure: (any Error)?
        do {
            try await run("CREATE DATABASE \(database)")
            try await run("CREATE TABLE \(database).customers (id int PRIMARY KEY) ENGINE = InnoDB")
            try await run("""
                CREATE TABLE \(database).orders (id int PRIMARY KEY, customer int, stray int,
                CONSTRAINT to_customer FOREIGN KEY (customer) REFERENCES customers (id)) ENGINE = InnoDB
                """)
            try await run("INSERT INTO \(database).orders VALUES (1, NULL, 9)")
            let workspace = try WorkspaceViewModel(storePath: store.path)
            // As in `WorkspaceCurrentDatabaseTests`: closing the connection of
            // the schema graph while it reads stops a debug build.
            workspace.intelligenceEntitled = false
            let password = server.password
            workspace.secretReader = { kind, _ in kind == .database ? password : nil }
            await workspace.connect(profile: ConnectionProfile(
                driverID: "mysql", name: "review", host: server.host, port: server.port, username: server.username, database: database
            ))
            do {
                try await body(workspace, try #require(workspace.session, "\(workspace.errorMessage ?? "no session")"))
            } catch {
                failure = error
            }
            workspace.disconnect()
            await workspace.closingGraphWork?.value
        } catch {
            failure = error
        }
        _ = try? await run("DROP DATABASE IF EXISTS \(database)")
        await setup.close()
        store.remove()
        if let failure { throw failure }
    }

    private func design(_ name: String, in workspace: WorkspaceViewModel) async throws -> TableDesign {
        let table = try #require(workspace.objects.first { $0.name == name })
        return try #require(await workspace.tableDesign(of: table))
    }

    /// The rename is applied when the statement after it is refused.
    @Test(arguments: TestServer.mysqlFamily)
    func theGridFollowsARenameThatStaysApplied(server: TestServer) async throws {
        try await withWorkspace(server) { workspace, _ in
            workspace.select(try #require(workspace.objects.first { $0.name == "orders" }))
            let orders = try await design("orders", in: workspace), customers = try await design("customers", in: workspace)
            var purchases = orders, broken = customers
            purchases.name = "purchases"
            broken.columns.append(ColumnDesign(name: "x", type: "berry_no_such_type"))
            let review = try #require(workspace.review(TableAlteration(
                original: SchemaDesign(tables: [orders, customers]), edited: SchemaDesign(tables: [purchases, broken]), driver: .mysql
            )) { Issue.record("applied") })
            await review.commit()?.value

            #expect(review.error?.contains("berry_no_such_type") == true)
            guard case .table(let state)? = workspace.activeTab else { Issue.record("no grid"); return }
            #expect(state.object.name == "purchases")
        }
    }

    /// What ran leaves the plan of the diagram, and the rest stays in it for
    /// the names that the server has by now.
    @Test(arguments: TestServer.mysqlFamily)
    func aPlanThatFailsHalfwayKeepsTheRest(server: TestServer) async throws {
        try await withWorkspace(server) { workspace, _ in
            let orders = try #require(workspace.objects.first { $0.name == "orders" })
            workspace.openDiagram(.schema(orders.database, name: "review", catalog: orders.catalog))
            guard case .diagram(let state)? = workspace.activeTab else { Issue.record("no diagram"); return }
            try await waitUntil { state.reading != nil }
            @MainActor func card(_ name: String) -> DiagramNodeID? { state.reading?.model.tables.first { $0.ref.name == name }?.id }

            await workspace.plan(.renameTable(try #require(card("orders"))), on: state)?.value
            guard case .table(let table)? = state.schemaForm else { Issue.record("no form"); return }
            table.design.name = "purchases"
            table.save()
            await workspace.plan(.addColumn(try #require(card("customers"))), on: state)?.value
            guard case .column(let column)? = state.schemaForm else { Issue.record("no form"); return }
            column.column.name = "x"
            column.column.type = "berry_no_such_type"
            column.save()
            let edits = workspace.plannedSchema(in: state.subject.catalog)
            await workspace.reviewPlannedSchema(on: state)
            let review = try #require(state.schemaReview, "\(edits.failure ?? "no review")")
            await review.commit()?.value

            #expect(review.error?.contains("berry_no_such_type") == true)
            #expect(review.isPartlyApplied && !review.canCommit)
            #expect(edits.tables.map(\.name) == ["customers"])
            #expect(edits.tables.flatMap(\.edits).map(\.name) == ["x"])
            try await waitUntil { card("purchases") != nil }
            #expect(card("purchases") != nil && card("orders") == nil)
        }
    }

    /// A new column and a renamed table have the names of removed ones by the
    /// time the last statement fails. Neither may be planned for removal, and
    /// a further run must not cost a row.
    @Test(arguments: TestServer.mysqlFamily)
    func whatTookARemovedNameIsNotRemovedAfterAFailure(server: TestServer) async throws {
        try await withWorkspace(server) { workspace, session in
            for sql in [
                "CREATE TABLE archive (id int PRIMARY KEY)", "CREATE TABLE recent (id int PRIMARY KEY, amount int)",
                "INSERT INTO recent VALUES (7, 70)",
            ] {
                for try await _ in session.connection.execute(sql) {}
            }
            try await workspace.refreshObjects()
            let edits = workspace.plannedSchema(in: nil)
            for name in ["archive", "recent", "orders", "customers"] { _ = edits.take(try await design(name, in: workspace)) }
            edits.change { edited, original in
                let ids = edited.tables.map(\.id)
                edited = edited.removing(table: ids[0], of: original)
                edited = edited.renaming(table: ids[1], to: "archive", from: original)
                for place in edited.tables.indices {
                    if edited.tables[place].id == ids[2] {
                        edited.tables[place].columns.removeAll { $0.name == "stray" }
                        edited.tables[place].columns.append(ColumnDesign(name: "stray", type: "varchar(20)"))
                    }
                    if edited.tables[place].id == ids[3] {
                        edited.tables[place].columns.append(ColumnDesign(name: "x", type: "berry_no_such_type"))
                    }
                }
            }
            for table in edits.tables {
                if table.isRemoved { edits.acknowledge(table.id, true) }
                table.draft.acknowledgedDrops = Set(table.review.droppedColumns)
            }
            let review = try #require(workspace.review(edits.alteration, isPlanned: true) { Issue.record("applied") })
            #expect(review.statements.last?.sql.contains("berry_no_such_type") == true)
            await review.commit()?.value

            #expect(review.error?.contains("berry_no_such_type") == true)
            #expect(review.isPartlyApplied && !edits.isUnread)
            #expect(edits.tables.map(\.name) == ["customers"] && edits.dropped.isEmpty && edits.acknowledged.isEmpty)
            #expect(edits.tables.flatMap(\.edits).map(\.name) == ["x"])
            #expect(edits.drafts.allSatisfy { $0.acknowledgedDrops.isEmpty })

            edits.change { edited, _ in
                guard let place = edited.tables.firstIndex(where: { $0.name == "customers" }) else { return }
                edited.tables[place].columns[edited.tables[place].columns.count - 1].type = "int"
            }
            let again = try #require(workspace.review(edits.alteration, isPlanned: true) {})
            await again.commit()?.value
            #expect(again.error == nil)
            #expect(try await design("archive", in: workspace).columns.map(\.name) == ["id", "amount"])
            #expect(try await design("orders", in: workspace).columns.last?.name == "stray")
            var rows = 0
            for try await event in session.connection.execute("SELECT id FROM archive WHERE amount = 70") {
                if case .rows(let read) = event { rows += read.count }
            }
            #expect(rows == 1)
        }
    }

    /// The message goes with the sheet; the statement that brings the key back
    /// has to outlive it.
    @Test(arguments: TestServer.mysqlFamily)
    func theStatementForALostKeyStaysOpen(server: TestServer) async throws {
        try await withWorkspace(server) { workspace, session in
            let orders = try await design("orders", in: workspace)
            workspace.select(try #require(workspace.objects.first { $0.name == "orders" }))
            let front = workspace.activeTabID
            var edited = orders
            edited.foreignKeys[0].pairs[0].column = "stray"
            let review = try #require(workspace.reviewAlteration(original: orders, edited: edited) { Issue.record("applied") })
            await review.commit()?.value

            #expect(review.error?.contains("Not run:") == false && review.error?.contains("ADD CONSTRAINT") == true)
            #expect(review.isPartlyApplied && !review.canCommit)
            #expect(workspace.activeTabID == front)
            let texts = workspace.tabs.compactMap { if case .editor(let document) = $0 { document.text } else { nil } }
            let restoring = try #require(texts.first { $0.contains("to_customer") })
            for try await _ in session.connection.execute(restoring) {}
            let back = try await design("orders", in: workspace)
            #expect(back.foreignKeys.map(\.constraintName) == ["to_customer"] && back.foreignKeys.first?.column == "customer")
        }
    }
}
