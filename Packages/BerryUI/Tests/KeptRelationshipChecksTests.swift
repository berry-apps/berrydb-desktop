import BerryCore
import BerryCredentials
import BerryDriverKit
import BerryDriverPostgres
import BerryDriverTestKit
import BerryStore
import Foundation
import Testing

@testable import BerryGraph
@testable import BerryUI

/// What the rows of a relationship said, after the window that read them.
/// `DriverRegistry` is shared, so these run one after another.
@MainActor
@Suite("Checks of rows that are kept", .serialized)
struct KeptRelationshipChecksTests {
    private struct Shop {
        let fixture: UnsavedWorkFixture
        let profile: ConnectionProfile
        let subject: RelationshipSubject
        var place: RelationshipPlace { .columns(subject) }

        /// Another window on the same store, or the app after a restart.
        @MainActor func newWindow() async throws -> WorkspaceViewModel {
            let window = try WorkspaceViewModel(storePath: fixture.folder.appendingPathComponent("store.sqlite").path)
            window.secretReader = { _, _ in nil }
            await window.connect(profile: try #require(window.profiles.first { $0.id == profile.id }))
            try #require(window.session != nil, "\(window.errorMessage ?? "no session")")
            return window
        }
    }

    private func exec(_ sql: String, in workspace: WorkspaceViewModel) async throws {
        let session = try #require(workspace.session)
        for try await _ in session.connection.execute(sql) {}
    }

    /// Of four orders one has no customer, and one refers to a customer that is
    /// not there.
    private func makeTables(in workspace: WorkspaceViewModel) async throws {
        for sql in [
            "CREATE TABLE customers (id INTEGER PRIMARY KEY, name TEXT)",
            "CREATE TABLE orders (id INTEGER PRIMARY KEY, customer_id INTEGER)",
            "INSERT INTO customers (id) VALUES (1)", "INSERT INTO orders (customer_id) VALUES (1), (1), (9), (NULL)",
        ] { try await exec(sql, in: workspace) }
        await list(workspace)
    }

    /// Reads the schema and lists the findings, as Insights does.
    private func list(_ workspace: WorkspaceViewModel) async {
        await workspace.refreshSchemaAndWait()
        await workspace.statisticsRefresh?.value
        await listAgain(workspace)
    }

    private func listAgain(_ workspace: WorkspaceViewModel) async {
        await workspace.findingsModel.load { try await workspace.findings(isWhole: $0) }
    }

    private func withShop(_ body: (WorkspaceViewModel, Shop) async throws -> Void) async throws {
        try await UnsavedWorkFixture.with { fixture in
            let workspace = fixture.workspace, profile = try await fixture.profile("shop")
            try await fixture.connect(profile)
            try await makeTables(in: workspace)
            let items = workspace.findingsModel.report?.items ?? []
            let finding = try #require(items.first { $0.finding.check == .likelyRelationship }?.finding)
            try await body(workspace, Shop(fixture: fixture, profile: profile, subject: try #require(RelationshipSubject(finding))))
        }
    }

    /// Reads every row, from the button to the store, and closes the panel.
    private func check(_ place: RelationshipPlace, in workspace: WorkspaceViewModel) async throws -> RelationshipCheck {
        let asked = try await count(place, in: workspace), rows = workspace.relationshipRows
        rows.close()
        return try #require(place.subject(of: asked).flatMap { rows.checks[$0] })
    }

    /// The same with the panel still open.
    @discardableResult
    private func count(_ place: RelationshipPlace, in workspace: WorkspaceViewModel) async throws -> RelationshipRows {
        let rows = workspace.relationshipRows, asked = try #require(await workspace.rows(of: place))
        rows.openCheck(place, asked)
        let reading = try #require(rows.open?.reading)
        reading.load()
        await reading.settle()
        reading.way = .whole
        reading.start()
        await reading.settle()
        #expect(reading.isKept == true)
        return asked
    }

    /// `bills`, whose foreign key one of two rows breaks. Returns its place.
    private func makeBills(in workspace: WorkspaceViewModel) async throws -> RelationshipPlace {
        for sql in [
            "PRAGMA foreign_keys = OFF", "CREATE TABLE bills (id INTEGER PRIMARY KEY, customer_id INTEGER REFERENCES customers (id))",
            "INSERT INTO bills (customer_id) VALUES (1), (9)",
        ] { try await exec(sql, in: workspace) }
        await list(workspace)
        return .columns(FoundThings.bills)
    }

    private func broken(_ workspace: WorkspaceViewModel) -> Finding? {
        workspace.findingsModel.report?.items.map(\.finding).first { $0.check == .rowsWithoutParent }
    }

    private func isSame(_ shown: RelationshipCheck?, as check: RelationshipCheck) -> Bool {
        shown?.rows == check.rows && shown?.empty == check.empty && shown?.withoutParent == check.withoutParent && shown?.evidence == check.evidence
    }

    @Test func aRestartShowsTheLastCheck() async throws {
        try await withShop { workspace, shop in
            let check = try await self.check(shop.place, in: workspace)
            #expect(check.rows == 4 && check.empty == 1 && check.withoutParent == 1)
            workspace.disconnect()
            #expect(workspace.relationshipRows.checks.isEmpty)

            let later = try await shop.newWindow()
            await list(later)
            let rows = later.relationshipRows
            #expect(isSame(rows.checks[shop.subject], as: check))
            #expect(rows.known.change(of: shop.subject) == nil && rows.open == nil)
            later.disconnect()
        }
    }

    /// What a diagram has before the schema was read again.
    private func names(of workspace: WorkspaceViewModel) -> SchemaSnapshot {
        SchemaSnapshot(
            engine: .sqlite, version: "", readAt: Date(), schemas: [],
            objects: workspace.objects.filter(\.kind.isRelational).map {
                SchemaSnapshot.Object(key: SchemaObjectKey($0), definition: nil, rules: nil)
            },
            facts: nil
        )
    }

    private func openDiagram(in window: WorkspaceViewModel) async throws -> DiagramTabState {
        let orders = try #require(window.objects.first { $0.name == "orders" })
        window.openDiagram(try #require(window.diagramSchema(of: orders)))
        guard case .diagram(let state)? = window.activeTab else { throw DriverError.notConnected }
        try await DiagramServer.wait { state.canChange }
        state.toggleLikely()
        try await DiagramServer.wait { state.showsLikely && state.canChange }
        return state
    }

    /// The schema that was stored before tells the rest.
    @Test func theNamesOfTheTablesAreEnough() async throws {
        try await withShop { workspace, shop in
            let check = try await self.check(shop.place, in: workspace)
            let names = self.names(of: workspace), later = try await shop.newWindow(), session = try #require(later.session)
            #expect(later.relationshipRows.checks.isEmpty)
            await later.showKeptChecks(in: names, of: session)
            let rows = later.relationshipRows
            #expect(isSame(rows.checks[shop.subject], as: check) && rows.checks[shop.subject]?.declaration == .notDeclared)
            #expect(rows.known.change(of: shop.subject) == nil)
            try await exec("ALTER TABLE orders ADD COLUMN note TEXT", in: later)
            await list(later)
            #expect(rows.known.change(of: shop.subject) == .table)
            // They say less than what is known by now.
            await later.showKeptChecks(in: names, of: session)
            #expect(rows.known.change(of: shop.subject) == .table && rows.checks[shop.subject]?.declaration == .notDeclared)
            later.disconnect()
            // What was asked for the connection before is not shown.
            await later.showKeptChecks(in: names, of: session)
            #expect(later.relationshipRows.checks.isEmpty)
        }
    }

    @Test func anotherWindowHearsOfACheck() async throws {
        try await withShop { workspace, shop in
            let other = try await shop.newWindow()
            await list(other)
            #expect(other.relationshipRows.checks.isEmpty)
            let (own, theirs) = (workspace.annotationsRevision, other.annotationsRevision), counts = other.findingsKey.checked.measurements
            let check = try await self.check(shop.place, in: workspace)
            // Which both the list and a diagram follow.
            #expect(other.annotationsRevision > theirs && workspace.annotationsRevision == own)
            #expect(other.findingsKey.checked.measurements > counts)
            await listAgain(other)
            let guess = other.findingsModel.report?.items.first { $0.finding.check == .likelyRelationship }?.finding
            #expect(guess?.counted?.check.withoutParent == 1)
            #expect(isSame(other.relationshipRows.checks[shop.subject], as: check))
            // The own window keeps the one that it read.
            await listAgain(workspace)
            #expect(workspace.relationshipRows.checks[shop.subject] == check)
            other.disconnect()
        }
    }

    /// The other checks look at no row, and a large schema takes them long.
    @Test func aCountLetsOnlyTheChecksOfTheRowsRunAgain() async throws {
        try await withShop { workspace, _ in
            let place = try await makeBills(in: workspace)
            workspace.openGraphView()
            await listAgain(workspace)
            let runs = workspace.findingRuns, key = workspace.findingsKey.checked
            #expect(broken(workspace) == nil)
            _ = try await self.check(place, in: workspace)
            let now = workspace.findingsKey.checked
            #expect(now != key && now.differsAtMostInCounts(from: key))
            await listAgain(workspace)
            #expect(broken(workspace).flatMap { RelationshipPlace($0) } == place && workspace.findingRuns == runs)
            // Its number stands once in the row, and whole for the assistant.
            let finding = try #require(broken(workspace)), beside = workspace.relationshipRows.check(beside: finding)
            #expect(beside?.withoutParent == 1 && FindingWords.explanation(finding, beside: beside).isEmpty)
            #expect(FindingWords.explanation(finding, in: .english).contains("Counted on "))
            #expect(workspace.findingChecks?.key == now)
            // The guesses that took the longest are still there.
            #expect(workspace.findingsModel.report?.items.contains { $0.finding.check == .likelyRelationship } == true)
            workspace.closeGraphView()
        }
    }

    /// The finding that the panel stands in ends with the count, and is there
    /// until the person closes the panel.
    @Test func theListWaitsWhileACheckIsOpen() async throws {
        try await withShop { workspace, _ in
            let place = try await makeBills(in: workspace), model = workspace.findingsModel, rows = workspace.relationshipRows
            // As while the tab is there.
            workspace.openGraphView()
            _ = try await self.check(place, in: workspace)
            await listAgain(workspace)
            let row = FindingsModel.RowID.finding(try #require(broken(workspace)).id)
            model.setOpen(row, true)
            model.selection = row
            try await exec("DELETE FROM bills WHERE customer_id = 9", in: workspace)
            let key = workspace.findingsKey, other = try #require(rows.checks.values.first { $0.key.source.name == "bills" })
            #expect(other.withoutParent == 1)

            try await count(place, in: workspace)
            let reading = try #require(rows.open?.reading)
            #expect(reading.result?.isOver == true && workspace.findingsKey == key)
            // The list can be read again for another reason.
            await listAgain(workspace)
            #expect(rows.open?.reading === reading && model.selection == row && model.isOpen(row))

            rows.close()
            #expect(workspace.findingsKey.checked.measurements == key.checked.measurements + 1)
            await listAgain(workspace)
            #expect(broken(workspace) == nil && rows.open == nil)
            // Without a count since then nothing moves.
            let last = workspace.findingsKey
            rows.close()
            #expect(workspace.findingsKey == last)
            workspace.closeGraphView()
        }
    }

    /// A check that makes room for the next one does not change the list under
    /// that one.
    @Test func theNextCheckKeepsTheListWaiting() async throws {
        try await withShop { workspace, shop in
            let place = try await makeBills(in: workspace), rows = workspace.relationshipRows, key = workspace.findingsKey
            try await count(place, in: workspace)
            let asked = try #require(await workspace.rows(of: shop.place))
            rows.openCheck(shop.place, asked)
            #expect(rows.open?.place == shop.place && workspace.findingsKey == key)
            rows.close()
            #expect(workspace.findingsKey.checked.measurements == key.checked.measurements + 1)
        }
    }

    @Test func aDiagramOfAnotherWindowFollows() async throws {
        try await withShop { workspace, shop in
            let other = try await shop.newWindow()
            await list(other)
            let state = try await openDiagram(in: other), rows = try #require(state.relationships?.rows)
            #expect(rows.checks.isEmpty)
            let check = try await self.check(shop.place, in: workspace)
            state.decideAgain()
            await state.deciding?.value
            #expect(isSame(rows.checks[shop.subject], as: check))
            other.disconnect()
        }
    }

    /// A diagram asks with each decision, and not when the schema was read.
    @Test func aDiagramHearsOfAChangedTable() async throws {
        try await withShop { workspace, shop in
            let check = try await self.check(shop.place, in: workspace), later = try await shop.newWindow()
            await later.refreshSchemaAndWait()
            let rows = try #require(try await openDiagram(in: later).relationships?.rows)
            #expect(isSame(rows.checks[shop.subject], as: check) && rows.known.change(of: shop.subject) == nil)
            try await exec("ALTER TABLE orders ADD COLUMN note TEXT", in: later)
            await later.refreshSchemaAndWait()
            #expect(rows.known.change(of: shop.subject) == .table && later.findingsModel.report == nil)
            later.disconnect()
        }
    }

    /// Nothing reads a production database but a person who asks for it, so
    /// what is stored of it stays as it was.
    @Test func whatWasReadOfProductionCountsMoreThanTheStore() async throws {
        try await withShop { workspace, shop in
            let check = try await self.check(shop.place, in: workspace)
            try await exec("ALTER TABLE orders ADD COLUMN note TEXT", in: workspace)
            workspace.disconnect()
            var production = shop.profile
            production.envColor = "production"
            workspace.save(profile: production, secrets: ConnectionSecrets())

            let later = try await shop.newWindow(), session = try #require(later.session), rows = later.relationshipRows
            #expect(later.isSchemaReadOff)
            try await later.checkOnce()
            await listAgain(later)
            @MainActor func expectChange(_ when: String) {
                #expect(isSame(rows.checks[shop.subject], as: check), "\(when)")
                #expect(rows.known.change(of: shop.subject) == .table, "\(when)")
                #expect(rows.checks[shop.subject]?.declaration == .notDeclared, "\(when)")
            }
            expectChange("Insights")
            await later.showKeptChecks(in: names(of: later), of: session)
            expectChange("a diagram")
            later.disconnect()
        }
    }

    /// The schema can be read again between two questions.
    @Test func theLastQuestionCounts() {
        let subject = RelationshipSubject(
            table: FoundThings.table("orders"), columns: ["customer"],
            target: RelationshipTarget(table: TableRef(database: "shop", name: "customers"), columns: ["id"])
        )
        func found(_ subject: RelationshipSubject, now own: String) -> KeptRelationship {
            let evidence = Evidence(count: .exact, source: .query, readAt: FoundThings.day), then = RelationshipCheck.Marks(own: "a", target: "t")
            let check = RelationshipCheck(key: subject.key, rows: 4, withoutParent: 1, evidence: evidence, marks: then)
            return KeptRelationship(subject: subject, checks: [check], marks: RelationshipCheck.Marks(own: own, target: "t"))
        }
        let checks = RelationshipChecks(), first = checks.ask(), last = checks.ask()
        checks.take([found(subject, now: "b")], askedAs: last)
        #expect(checks.change(of: subject) == .table)
        let other = RelationshipSubject(table: FoundThings.table("bills"), columns: ["customer"], target: subject.target)
        checks.take([found(subject, now: "a"), found(other, now: "a")], askedAs: first)
        #expect(checks.change(of: subject) == .table && checks.all[other]?.withoutParent == 1)
        checks.take([found(subject, now: "a")], askedAs: checks.ask())
        #expect(checks.change(of: subject) == nil)
    }

    @Test(arguments: [("orders", RelationshipCheck.Change.table), ("customers", RelationshipCheck.Change.target)])
    func aTableThatChangedIsSaid(table: String, change: RelationshipCheck.Change) async throws {
        try await withShop { workspace, shop in
            let check = try await self.check(shop.place, in: workspace), rows = workspace.relationshipRows
            try await exec("ALTER TABLE \(table) ADD COLUMN note TEXT", in: workspace)
            await list(workspace)
            #expect(rows.known.change(of: shop.subject) == change && isSame(rows.checks[shop.subject], as: check))
            // It can be checked again, and then it is of now.
            _ = try await self.check(shop.place, in: workspace)
            await listAgain(workspace)
            #expect(rows.known.change(of: shop.subject) == nil)
        }
    }

    /// The new key has the name of the old one, and its finding the same place.
    @Test func aKeyMadeAgainShowsNothingOfItsOldTarget() async throws {
        let orders = FoundThings.table("orders"), place = RelationshipPlace.key(.constraint("orders_customer", columns: ["customer"], of: orders))
        func rows(to target: String) throws -> RelationshipRows {
            try #require(place.rows(in: FoundThings.shopWithKeys([(name: "orders_customer", target: target)])))
        }
        let stand = ReadingStand(), model = RelationshipRowsModel(
            canRead: { true }, newReading: { reading, _ in stand.model(of: reading.table, reading.measures) }
        )
        @MainActor func check(_ rows: RelationshipRows, _ count: Int64, withoutParent: Int64, _ end: ReadingResult.End) async throws {
            model.openCheck(place, rows)
            let reading = try #require(model.open?.reading)
            reading.load()
            await reading.settle()
            reading.start()
            stand.give(ReadingStand.check(reading.reading, rows: count, withoutParent: withoutParent, end))
            await reading.settle()
            model.close()
        }
        let before = try rows(to: "customers"), after = try rows(to: "clients")
        let old = try #require(place.subject(of: before)), new = try #require(place.subject(of: after))
        try await check(before, 50, withoutParent: 3, .finished)
        #expect(model.checks[old]?.withoutParent == 3 && model.checks[new] == nil)
        #expect(place.subject(of: nil) == nil)
        // Of every row the old one was, which takes no place from this part.
        try await check(after, 40, withoutParent: 1, .early(.stopped))
        #expect(model.checks[new]?.withoutParent == 1 && model.checks[old]?.withoutParent == 3)
        // The rows to open are looked for where they were counted.
        let statement = try #require(after.rowsWithoutParent(in: PostgresDialect()))
        #expect(statement.contains("clients") && !statement.contains("customers") && model.checks[new]?.key.target.name == "clients")
    }

    /// The same connection with another file has tables of the same names.
    @Test func anotherDatabaseShowsNoneOfThem() async throws {
        try await withShop { workspace, shop in
            _ = try await self.check(shop.place, in: workspace)
            let archive = try await shop.fixture.profile("archive")
            workspace.disconnect()
            try await shop.fixture.connect(archive)
            try await makeTables(in: workspace)
            #expect(workspace.relationshipRows.checks.isEmpty)
            workspace.disconnect()

            var moved = shop.profile
            moved.filePath = archive.filePath
            workspace.save(profile: moved, secrets: ConnectionSecrets())
            try await shop.fixture.connect(try #require(workspace.profiles.first { $0.id == moved.id }))
            await list(workspace)
            #expect(workspace.findingsModel.report != nil && workspace.relationshipRows.checks.isEmpty)
        }
    }

    @Test func theLineSaysWhenAndWhatChanged() {
        let now = Date(timeIntervalSince1970: 1_797_000_000), key = ForeignKeyConstraint(
            source: TableRef(database: nil, name: "orders"), target: TableRef(database: nil, name: "customers"), ordinal: 0,
            pairs: [.init(column: "customer_id", referencedColumn: "id")], isEnforced: nil, isValidated: nil
        )
        func text(_ readAt: Date?, _ change: RelationshipCheck.Change?) -> String {
            let evidence = Evidence(count: .exact, source: .query, readAt: readAt)
            return RelationshipText.read(RelationshipCheck(key: key, rows: 4, withoutParent: 1, evidence: evidence), change, now: now)
        }
        let read = L("Read at \(ReadTime.text(now, now: now))")
        #expect(text(now, nil) == read)
        #expect(text(now, .table) == read + " · " + L("The columns of the table have changed since"))
        #expect(text(now, .target) == read + " · " + L("The columns of the table it refers to have changed since"))
        #expect(text(nil, nil) == L("It is not known when") && text(now.addingTimeInterval(60), nil) == L("It is not known when"))
    }
}
