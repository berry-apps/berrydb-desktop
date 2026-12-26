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
