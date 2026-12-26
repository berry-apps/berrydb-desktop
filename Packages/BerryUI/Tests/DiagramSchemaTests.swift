import BerryCredentials
import BerryDiagram
import BerryDriverKit
import BerryDriverSQLite
import BerryStore
import Foundation
import Testing

@testable import BerryCore
@testable import BerryUI

/// Changing the tables of a diagram, from a command to the statements and
/// back to what the server has then.
@MainActor
@Suite("Changing tables on a diagram")
struct DiagramSchemaTests {
    @MainActor
    private struct Shop {
        let workspace: WorkspaceViewModel
        let state: DiagramTabState
        let session: Session

        var edits: SchemaEdits { workspace.plannedSchema(in: state.subject.catalog) }

        func perform(_ command: DiagramSchemaCommand) async { await workspace.plan(command, on: state)?.value }

        func run(_ sql: String) async throws { for try await _ in session.connection.execute(sql) {} }

        func columns(of table: String) async throws -> [BerryValue] {
            var names: [BerryValue] = []
            for try await event in session.connection.execute("SELECT name FROM pragma_table_info('\(table)') ORDER BY cid") {
                if case .rows(let rows) = event { names += rows.map { $0[0] } }
            }
            return names
        }
    }

    private static func id(_ name: String) -> DiagramNodeID { DiagramNodeID(TableRef(name: name)) }
    private static let (customers, orders, notes) = (id("customers"), id("orders"), id("notes"))

    /// A database with `orders`, which refers to `customers`, and `notes`,
    /// with the diagram of all.
    private func withShop(isReadOnly: Bool = false, isProduction: Bool = false, _ body: (Shop) async throws -> Void) async throws {
        DriverRegistry.register(SQLiteDriver.self)
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("berry-diagram-edit-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let database = folder.appendingPathComponent("data.sqlite").path
        FileManager.default.createFile(atPath: database, contents: nil)
        let setup = try await SQLiteDriver().connect(.sqlite(path: database))
        for sql in [
            "CREATE TABLE customers (id INTEGER PRIMARY KEY, name TEXT)",
            "CREATE TABLE orders (id INTEGER PRIMARY KEY, customer_id INTEGER REFERENCES customers (id))",
            "CREATE TABLE notes (id INTEGER PRIMARY KEY, body TEXT)",
        ] {
            for try await _ in setup.execute(sql) {}
        }
        await setup.close()
        let workspace = try WorkspaceViewModel(storePath: folder.appendingPathComponent("store.sqlite").path)
        var profile = ConnectionProfile(driverID: "sqlite", name: "Shop", filePath: database)
        profile.isReadOnly = isReadOnly
        if isProduction { profile.environment = .production }
        workspace.save(profile: profile, secrets: ConnectionSecrets())
        await workspace.connect(profile: profile)
        let session = try #require(workspace.session, "\(workspace.errorMessage ?? "no session")")
        let table = try #require(workspace.objects.first { $0.name == "orders" })
        workspace.openDiagram(.schema(table.database, name: "Shop", catalog: table.catalog))
        guard case .diagram(let state)? = workspace.activeTab else { Issue.record("no diagram"); return }
        try await waitUntil { state.reading != nil }
        try #require(state.reading != nil)
        try await body(Shop(workspace: workspace, state: state, session: session))
        workspace.disconnect()
    }

    /// Plans another column for `orders` through its form.
    private func planColumn(_ name: String, in shop: Shop) async throws {
        await shop.perform(.addColumn(Self.orders))
        guard case .column(let form)? = shop.state.schemaForm else { Issue.record("no form"); return }
        form.column.name = name
        form.save()
        shop.state.schemaForm = nil
    }

    private func shownColumns(of table: DiagramNodeID, on state: DiagramTabState) -> [String] {
        state.reading?.model.tables.first { $0.id == table }?.columns.map(\.name) ?? []
    }

    // MARK: To the server and back

    @Test func aPlannedColumnIsSentFromTheReviewOnly() async throws {
        try await withShop { shop in
            try await planColumn("note", in: shop)
            #expect(shop.edits.tables.map(\.name) == ["orders"])
            #expect(try await shop.columns(of: "orders") == [.text("id"), .text("customer_id")])

            await shop.workspace.reviewPlannedSchema(on: shop.state)
            let review = try #require(shop.state.schemaReview, "\(shop.edits.failure ?? "no review")")
            #expect(try await shop.columns(of: "orders") == [.text("id"), .text("customer_id")])
            await review.commit()?.value

            #expect(review.error == nil)
            #expect(try await shop.columns(of: "orders") == [.text("id"), .text("customer_id"), .text("note")])
            #expect(!shop.edits.hasEdits && shop.edits.done.isEmpty)
            #expect(shop.state.schemaReview == nil)
            // What is shown now was read from the server.
            try await waitUntil { shownColumns(of: Self.orders, on: shop.state).contains("note") }
            #expect(shownColumns(of: Self.orders, on: shop.state) == ["id", "customer_id", "note"])
        }
    }

    @Test func aRenameIsARenameStatement() async throws {
        try await withShop { shop in
            await shop.perform(.renameTable(Self.notes))
            guard case .table(let form)? = shop.state.schemaForm else { Issue.record("no form"); return }
            form.design.name = "memos"
            form.save()
            await shop.workspace.reviewPlannedSchema(on: shop.state)
            let review = try #require(shop.state.schemaReview, "\(shop.edits.failure ?? "no review")")
            // The first one makes SQLite check the views and triggers.
            #expect(review.statements.map(\.sql) == ["PRAGMA legacy_alter_table = OFF", #"ALTER TABLE "notes" RENAME TO "memos""#])
            await review.commit()?.value
            #expect(review.error == nil)
            #expect(try await shop.columns(of: "memos") == [.text("id"), .text("body")])
            try await waitUntil { !shownColumns(of: Self.id("memos"), on: shop.state).isEmpty }
            #expect(shownColumns(of: Self.id("memos"), on: shop.state) == ["id", "body"])
            #expect(shownColumns(of: Self.notes, on: shop.state).isEmpty)
        }
    }

    @Test func aNewTableIsMade() async throws {
        try await withShop { shop in
            await shop.perform(.newTable)
            guard case .table(let form)? = shop.state.schemaForm else { Issue.record("no form"); return }
            form.design.name = "made"
            form.save()
            let plan = try #require(shop.workspace.plan(for: shop.state))
            let card = DiagramPlan.node(ofNew: form.design.id)
            shop.state.show(plan)
            try await waitUntil { shop.state.drawing?.frame(of: card) != nil }
            #expect(shop.state.drawing?.frame(of: card) != nil)

            await shop.workspace.reviewPlannedSchema(on: shop.state)
            let review = try #require(shop.state.schemaReview, "\(shop.edits.failure ?? "no review")")
            await review.commit()?.value
            #expect(review.error == nil)
            #expect(try await shop.columns(of: "made") == [.text("id")])
            try await waitUntil { !shownColumns(of: Self.id("made"), on: shop.state).isEmpty }
            #expect(shownColumns(of: Self.id("made"), on: shop.state) == ["id"])
        }
    }

    @Test func aTableIsRemovedOnlyAfterItsNameWasConfirmed() async throws {
        try await withShop { shop in
            await shop.perform(.removeTable(Self.notes))
            #expect(shop.edits.tables.map(\.isRemoved) == [true])
            await shop.workspace.reviewPlannedSchema(on: shop.state)
            #expect(shop.state.schemaReview == nil)

            shop.edits.acknowledge(try #require(shop.edits.tables.first?.id), true)
            await shop.workspace.reviewPlannedSchema(on: shop.state)
            let review = try #require(shop.state.schemaReview, "\(shop.edits.failure ?? "no review")")
            await review.commit()?.value
            #expect(review.error == nil)
            #expect(try await shop.columns(of: "notes").isEmpty)
            #expect(!shop.edits.hasEdits)
        }
    }

    /// Their keys go first, so they are part of the plan and are shown in it.
    @Test func theTablesThatReferToARemovedOneAreTakenIn() async throws {
        try await withShop { shop in
            await shop.perform(.removeTable(Self.customers))
            #expect(Set(shop.edits.tables.map(\.name)) == ["customers", "orders"])
            let orders = try #require(shop.edits.draftOf(TableRef(name: "orders")))
            #expect(orders.design.foreignKeys.isEmpty && !orders.original.foreignKeys.isEmpty)
            await shop.perform(.takeBack(.table(Self.customers)))
            #expect(!shop.edits.hasEdits)
        }
    }

    /// The file has what the review shows, and nothing ran for it.
    @Test func thePlanIsSavedAsAFile() async throws {
        try await withShop { shop in
            try await planColumn("note", in: shop)
            await shop.workspace.reviewPlannedSchema(on: shop.state)
            let review = try #require(shop.state.schemaReview, "\(shop.edits.failure ?? "no review")")
            let file = FileManager.default.temporaryDirectory.appendingPathComponent("berry-plan-\(UUID().uuidString).sql")
            defer { try? FileManager.default.removeItem(at: file) }
            review.save { _ in file.deletingLastPathComponent().appendingPathComponent("no such folder/plan.sql") }
            #expect(review.fileError != nil)
            review.save { _ in file }
            #expect(review.fileError == nil)
            #expect(try String(contentsOf: file, encoding: .utf8) == review.script + "\n")
            #expect(review.script.contains("ADD COLUMN"))
            #expect(try await shop.columns(of: "orders") == [.text("id"), .text("customer_id")])
            #expect(shop.edits.hasEdits)

            // A designer has one table, and its review no file.
            let draft = try #require(shop.edits.draftOf(TableRef(name: "orders")))
            let designer = try #require(shop.workspace.reviewAlteration(original: draft.original, edited: draft.design) {})
            #expect(designer.fileName == nil)
        }
    }

    /// Under the names that they will have, each once.
    @Test func aKeyCanReferToEveryTableOfThePlan() async throws {
        try await withShop { shop in
            await shop.perform(.newTable)
            guard case .table(let new)? = shop.state.schemaForm else { Issue.record("no form"); return }
            new.design.name = "made"
            new.save()
            await shop.perform(.renameTable(Self.customers))
            guard case .table(let renamed)? = shop.state.schemaForm else { Issue.record("no form"); return }
            renamed.design.name = "clients"
            renamed.save()
            await shop.perform(.addKey(from: DiagramPlan.node(ofNew: new.design.id), column: "id", to: nil, referencedColumn: nil))
            guard case .key(let key)? = shop.state.schemaForm else { Issue.record("no form"); return }
            #expect(key.tables.map(\.name) == ["clients", "made", "notes", "orders"])
            key.target = key.tables.first
            await key.loadParent()
            #expect(key.parent?.name == "clients" && key.key.referencedColumn == "id")
        }
    }

    // MARK: What stops it

    /// The question of the designer, once for the whole plan.
    @Test func aProtectedConnectionAsksAsForTheDesigner() async throws {
        try await withShop(isProduction: true) { shop in
            try await planColumn("note", in: shop)
            try await planColumn("remark", in: shop)
            await shop.workspace.reviewPlannedSchema(on: shop.state)
            let review = try #require(shop.state.schemaReview, "\(shop.edits.failure ?? "no review")")
            let draft = try #require(shop.edits.draftOf(TableRef(name: "orders")))
            let designer = try #require(shop.workspace.reviewAlteration(original: draft.original, edited: draft.design) {})
            #expect(review.level == designer.level)
            #expect(review.question != nil && review.question == designer.question)
            let name = try #require(review.expectedName)
            #expect(name == designer.expectedName)

            #expect(!review.canCommit)
            #expect(review.commit() == nil)
            #expect(try await shop.columns(of: "orders") == [.text("id"), .text("customer_id")])
            review.typedName = name
            await review.commit()?.value
            #expect(review.error == nil)
            #expect(try await shop.columns(of: "orders").suffix(2) == [.text("note"), .text("remark")])
        }
    }

    /// SQLite adds no key to a table that is there.
    @Test func anEditTheEngineCannotMakeHoldsTheReviewBack() async throws {
        try await withShop { shop in
            try await planColumn("note", in: shop)
            // The copy of the table is made before the column is added.
            await shop.perform(.addKey(from: Self.orders, column: "note", to: Self.customers, referencedColumn: "id"))
            guard case .key(let form)? = shop.state.schemaForm else { Issue.record("no form"); return }
            await form.loadParent()
            #expect(form.canSave)
            form.save()
            let planned = try #require(shop.edits.tables.first { $0.name == "orders" })
            #expect(planned.blocked.map(\.reason) == [.usesNewColumn("note")])
            #expect(SchemaChangesBar.reason(in: shop.edits.tables, of: shop.edits) != nil)
            // Also for the column, which could be added by itself.
            await shop.workspace.reviewPlannedSchema(on: shop.state)
            #expect(shop.state.schemaReview == nil)
            #expect(try await shop.columns(of: "orders") == [.text("id"), .text("customer_id")])

            shop.edits.undo()
            await shop.workspace.reviewPlannedSchema(on: shop.state)
            #expect(shop.state.schemaReview != nil)
        }
    }

    /// Between the review and its Commit.
    @Test func aTableThatChangesBehindTheReviewStopsIt() async throws {
        try await withShop { shop in
            try await planColumn("note", in: shop)
            await shop.workspace.reviewPlannedSchema(on: shop.state)
            let review = try #require(shop.state.schemaReview, "\(shop.edits.failure ?? "no review")")
            try await shop.run("ALTER TABLE orders ADD COLUMN theirs TEXT")
            await review.commit()?.value
            #expect(review.error?.contains("orders") == true && review.error?.contains("nothing was applied") == true)
            #expect(!review.isPartlyApplied)
            #expect(try await shop.columns(of: "orders").last == .text("theirs"))
            #expect(shop.edits.tables.flatMap(\.edits).map(\.name) == ["note"])

            shop.state.schemaReview = nil
            await shop.workspace.reviewPlannedSchema(on: shop.state)
            #expect(shop.state.schemaReview == nil && shop.edits.conflicts.map(\.name) == ["orders"])
        }
    }

    @Test func aTableThatChangedMeanwhileIsShownBeforeTheReview() async throws {
        try await withShop { shop in
            try await planColumn("note", in: shop)
            try await shop.run("ALTER TABLE orders ADD COLUMN theirs TEXT")
            await shop.workspace.reviewPlannedSchema(on: shop.state)
            #expect(shop.state.schemaReview == nil)
            let conflict = try #require(shop.edits.conflicts.first)
            guard case .changed(let differences) = conflict.kind else { Issue.record("\(conflict.kind)"); return }
            #expect(differences.map(\.name) == ["theirs"])

            await shop.workspace.settle(conflict, keepingPlan: true, in: shop.edits)
            #expect(shop.edits.conflicts.isEmpty)
            await shop.workspace.reviewPlannedSchema(on: shop.state)
            let review = try #require(shop.state.schemaReview, "\(shop.edits.failure ?? "no review")")
            #expect(review.statements.count == 1)
            await review.commit()?.value
            #expect(review.error == nil)
            #expect(try await shop.columns(of: "orders").suffix(2) == [.text("theirs"), .text("note")])
        }
    }

    @Test func aPlanForATableThatIsGoneCanOnlyBeDropped() async throws {
        try await withShop { shop in
            await shop.perform(.removeTable(Self.notes))
            shop.edits.acknowledge(try #require(shop.edits.tables.first?.id), true)
            try await shop.run("DROP TABLE notes")
            await shop.workspace.reviewPlannedSchema(on: shop.state)
            let conflict = try #require(shop.edits.conflicts.first)
            #expect(conflict.kind == .missing)
            await shop.workspace.settle(conflict, keepingPlan: false, in: shop.edits)
            #expect(!shop.edits.hasEdits && shop.edits.conflicts.isEmpty)
        }
    }

    /// The name is taken by a view, which no reading of the tables finds.
    @Test func aFailureNamesItsStatementAndLeavesThePlan() async throws {
        try await withShop { shop in
            try await shop.run("CREATE VIEW made AS SELECT id FROM notes")
            try await planColumn("note", in: shop)
            await shop.perform(.newTable)
            guard case .table(let form)? = shop.state.schemaForm else { Issue.record("no form"); return }
            form.design.name = "made"
            form.save()
            await shop.workspace.reviewPlannedSchema(on: shop.state)
            let review = try #require(shop.state.schemaReview, "\(shop.edits.failure ?? "no review")")
            await review.commit()?.value
            let error = try #require(review.error)
            #expect(error.contains("of 2 failed"))
            #expect(error.contains("CREATE TABLE"))
            #expect(try await shop.columns(of: "orders") == [.text("id"), .text("customer_id")])
            #expect(Set(shop.edits.tables.map(\.name)) == ["orders", "made"])
        }
    }

    @Test func aReadOnlyConnectionSaysWhyNothingCanBeChanged() async throws {
        try await withShop(isReadOnly: true) { shop in
            #expect(shop.workspace.schemaRefusal(on: shop.state) == ReadOnlyText.reason)
            #expect(shop.workspace.plan(.newTable, on: shop.state) == nil)
            #expect(shop.state.schemaForm == nil && !shop.edits.hasEdits)
        }
    }

    // MARK: The draft and its tabs

    @Test func aDesignerAndTheDiagramHaveOneDraft() async throws {
        try await withShop { shop in
            try await planColumn("note", in: shop)
            await shop.perform(.editTable(Self.orders))
            guard case .alterTable(let draft)? = shop.workspace.activeTab else { Issue.record("no designer"); return }
            #expect(draft.design.columns.map(\.name) == ["id", "customer_id", "note"])
            draft.design.columns.append(ColumnDesign(name: "typed"))
            #expect(shop.edits.tables.first?.edits.map(\.name) == ["note", "typed"])

            // The diagram goes on with what was typed.
            shop.workspace.closeDesigner(of: draft)
            #expect(shop.edits.tables.first?.edits.count == 2)
        }
    }

    @Test func closingTheLastDiagramAsksForWhatIsPlanned() async throws {
        try await withShop { shop in
            let tab = WorkspaceTab.diagram(shop.state)
            #expect(shop.workspace.unsavedWork(in: [tab], before: .closingTabs).items.isEmpty)
            try await planColumn("note", in: shop)
            let losses: [(tabs: [WorkspaceTab]?, step: UnsavedWork.Step)] = [([tab], .closingTabs), (nil, .disconnecting), (nil, .quitting)]
            for loss in losses {
                let items = shop.workspace.unsavedWork(in: loss.tabs, before: loss.step).items
                #expect(items.contains { if case .plannedChanges(let count, _) = $0 { count == 1 } else { false } })
            }
            shop.workspace.closeTab(id: tab.id)
            #expect(!shop.edits.hasEdits)
        }
    }

    /// By the name of its connection, which is not open any more.
    @Test func thePlanOfAClosedConnectionIsNamedAfterIt() async throws {
        try await withShop { shop in
            try await planColumn("note", in: shop)
            shop.workspace.disconnect()
            #expect(shop.workspace.unsavedWork(before: .quitting).items == [.plannedChanges(count: 1, in: "Shop")])
        }
    }

    /// The question before the main window closed was about the plan too.
    @Test func quittingDoesNotAskAgainAfterTheMainWindowClosed() async throws {
        try await withShop { shop in
            try await planColumn("note", in: shop)
            shop.workspace.openTool(.history)
            shop.workspace.detachTab(try #require(shop.workspace.activeTabID))
            #expect(shop.workspace.unsavedWork(before: .closingWindow).items.contains(.plannedChanges(count: 1, in: "Shop")))
            shop.workspace.closeWorkspace()
            #expect(shop.workspace.unsavedWork(before: .quitting).items.isEmpty)
        }
    }

    /// The same tables in another file are not the ones that were confirmed.
    @Test func aConnectionToAnotherFileHasNothingConfirmed() async throws {
        try await withShop { shop in
            await shop.perform(.removeTable(Self.notes))
            let edits = shop.edits
            edits.acknowledge(try #require(edits.tables.first?.id), true)
            var profile = try #require(shop.workspace.profiles.first { $0.name == "Shop" })
            let file = try #require(profile.filePath)
            shop.workspace.disconnect()
            try FileManager.default.copyItem(atPath: file, toPath: file + ".copy")
            profile.filePath = file + ".copy"
            // As the connection window does: the bookmark opens the first file.
            profile.fileBookmark = nil
            shop.workspace.save(profile: profile, secrets: ConnectionSecrets())
            await shop.workspace.connect(profile: profile)
            #expect(edits.tables.map(\.isRemoved) == [true])
            #expect(edits.acknowledged.isEmpty && edits.failure?.contains("another server, database or file") == true)
        }
    }

    /// The same tables in another database are not the ones that were
    /// confirmed, whatever else the settings have in common.
    @Test func aPlanTellsWhereItsConnectionGoes() {
        func server(
            _ driver: DriverID, database: String? = nil, user: String? = nil, known: String? = nil, ssh: SSHConfig? = nil
        ) -> PlannedServer {
            PlannedServer(
                ConnectionConfig(driver: driver, name: "Shop", host: "db.test", port: 1, username: user, database: database, ssh: ssh),
                known: known
            )
        }
        let staging = server(.postgres, database: "staging", user: "ann")
        #expect(staging != server(.postgres, database: "shop", user: "ann"))
        #expect(staging == server(.postgres, database: "staging", user: "bob"))
        // Without a name it is the database of the user.
        #expect(server(.postgres, user: "ann") != server(.postgres, user: "bob"))
        #expect(server(.postgres, database: "", user: "ann") == server(.postgres, database: "ann", user: "bob"))
        // The names of the tables say which one it is, or the key of the plan.
        #expect(server(.mysql, database: "staging") == server(.mysql, database: "shop"))
        #expect(server(.sqlserver, database: "staging", known: "a") == server(.sqlserver, database: "shop", known: "a"))
        #expect(server(.sqlserver, database: "staging") != server(.sqlserver, database: "shop"))

        func through(_ port: Int, _ jumps: [SSHJumpHost] = []) -> PlannedServer {
            server(.postgres, database: "shop", ssh: SSHConfig(host: "bastion.test", port: port, username: "ann", jumpHosts: jumps))
        }
        #expect(through(22) == through(22))
        #expect(through(22) != through(2222))
        #expect(through(22) != through(22, [SSHJumpHost(host: "jump.test", username: "ann")]))
        #expect(through(22) != server(.postgres, database: "shop"))
    }

    /// The path of a file can be spelled in two ways.
    @Test func aPlanKnowsItsFileByEveryPath() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("berry-plan-file-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let (file, link) = (folder.appendingPathComponent("shop.sqlite"), folder.appendingPathComponent("link.sqlite"))
        for url in [file, folder.appendingPathComponent("other.sqlite")] {
            #expect(FileManager.default.createFile(atPath: url.path, contents: nil))
        }
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: file)
        func server(_ path: String) -> PlannedServer { PlannedServer(.sqlite(path: path), known: nil) }
        #expect(server(file.path) == server(link.path))
        #expect(server(file.path) != server(folder.appendingPathComponent("other.sqlite").path))
    }

    /// The plan goes on after a lost connection, and what it removes is looked
    /// at once more.
    @Test func whatIsRemovedIsConfirmedAgainAfterConnecting() async throws {
        try await withShop { shop in
            await shop.perform(.removeTable(Self.notes))
            let edits = shop.edits
            edits.acknowledge(try #require(edits.tables.first?.id), true)
            let profile = try #require(shop.workspace.profiles.first { $0.name == "Shop" })
            await shop.workspace.connect(profile: profile)
            #expect(shop.edits === edits)
            #expect(edits.tables.map(\.isRemoved) == [true])
            #expect(edits.acknowledged.isEmpty && edits.failure == nil)
        }
    }

    /// The changes are still there on the same diagram.
    @Test func thePlanOutlivesALostConnection() async throws {
        try await withShop { shop in
            try await planColumn("note", in: shop)
            let profile = try #require(shop.workspace.profiles.first { $0.name == "Shop" })
            await shop.workspace.connect(profile: profile)
            try await waitUntil {
                if case .diagram? = shop.workspace.activeTab { true } else { false }
            }
            guard case .diagram(let again)? = shop.workspace.activeTab else { Issue.record("no diagram"); return }
            #expect(again !== shop.state)
            #expect(shop.edits.tables.flatMap(\.edits).map(\.name) == ["note"])
        }
    }
}
