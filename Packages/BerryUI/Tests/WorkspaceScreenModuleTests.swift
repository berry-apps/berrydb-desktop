import AppKit
import BerryCore
import BerryCredentials
import BerryDiagram
import BerryDriverKit
import BerryDriverSQLite
import BerryGraph
import BerryLicense
import BerryStore
import BerryUI
import Foundation
import SwiftUI
import Testing

/// The body of an `@inlinable` function takes nothing that is less than
/// public, so this compiles only while each part that it uses is public.
@MainActor
@inlinable
public func countedTables(of workspace: WorkspaceViewModel) throws -> [TableRef: [Measurements.Kept]]? {
    try workspace.measurements(in: nil)?.all()
}

@MainActor
@inlinable
public func explained(_ evidence: Evidence, rows: Int64, took: Duration) -> (mark: EvidenceButton, words: [String]) {
    let count = ReadingText.rows(rows)
    return (EvidenceButton(evidence: evidence, text: count), [count, ReadingText.duration(took), EvidenceText.summary(of: evidence)])
}

/// What a module that adds a screen works with. `BerryUI` is imported without
/// `@testable`, so this compiles only while all of it is public.
@MainActor
@Suite("Workspace screens from public parts", .serialized)
struct WorkspaceScreenModuleTests {
    @MainActor
    private final class Seen {
        var hasStore = false
        var profileID: UUID?
        var failure: (any Error)?
    }

    /// Made of the parts that the screens of the workspace have.
    private struct Tables: View {
        let workspace: WorkspaceViewModel
        let close: () -> Void
        @State private var search = ""
        @FocusState private var isSearching: Bool

        private var status: StoredSchemaStatus { workspace.schemaStatus }

        var body: some View {
            VStack {
                TabNotice("Two tables could not be read.", symbol: "eye.slash") {
                    Button("Read Again") { Task { await workspace.refreshSchemaAndWait() } }
                }
                FilterField(prompt: "Find a table", text: $search, focus: $isSearching)
                if status.situation == .current {
                    Label(status.line, systemImage: status.symbol)
                } else {
                    ContentUnavailableView(status.title, systemImage: status.symbol, description: Text(status.explanation))
                        .scrollsWhereLow()
                }
                StoredSchemaFrame(panel: workspace.schemaPanel, isEmpty: workspace.objects.isEmpty) {
                    Button("Read") { Task { await workspace.refreshSchemaAndWait() } }
                }
                Button("Close", action: close)
            }
            .task(id: [status.revision ?? 0, workspace.rulesRevision]) {}
        }
    }

    @Test func aScreenSaysWhatIsNotSaved() async throws {
        let id = UUID().uuidString, workspace = try WorkspaceViewModel(storePath: ":memory:")
        WorkspaceScreens.register(WorkspaceScreen(
            id: id, title: "Notes", systemImage: "note", menu: .database, isEnabled: { _ in false }, onOpen: { _ in }, facts: { _ in [] },
            content: { _, _, _ in AnyView(EmptyView()) },
            unsaved: { _ in WorkspaceScreen.UnsavedText(labels: ["Note"], save: { true }, discard: {}) }
        ))
        workspace.openScreen(id)
        #expect(workspace.hasUnsavedChanges(try #require(workspace.activeTab)))
    }

    /// A text has the same words on every screen.
    @Test func aScreenTellsOfNamesInTheWordsOfAPage() {
        let entry = SchemaAnnotation(
            place: SchemaAnnotation.Place(object: SchemaObjectKey(database: nil, name: "orders", kind: "table"), column: "status"),
            field: .description, value: "How far it is", state: .confirmed, source: .person, author: "An", changedAt: Date(timeIntervalSince1970: 0)
        )
        #expect(AnnotationScreenText.byline(entry).contains("An"))
        var dismissed = entry
        dismissed.state = .dismissed
        #expect(AnnotationScreenText.byline(dismissed).contains("An") && AnnotationScreenText.byline(dismissed) != AnnotationScreenText.byline(entry))
        _ = ConfirmationMark(entry, of: "orders.status", note: nil)
        let changed = AnnotationScreenText.changed([.type], from: [AnnotationFacts(type: "text")], to: AnnotationFacts(type: "integer"))
        #expect(changed.contains("text") && changed.contains("integer"))
        #expect(AnnotationScreenText.failure(SchemaAnnotations.Refusal.tooLong(limit: 200)).contains("200"))
    }

    private func screen(id: String, _ seen: Seen) -> WorkspaceScreen {
        WorkspaceScreen(
            id: id, title: "Tables", systemImage: "tablecells", menu: .intelligence,
            isEnabled: { $0.schemaProfileID != nil },
            onOpen: { workspace in
                seen.hasStore = workspace.store != nil
                seen.profileID = workspace.schemaProfileID
            },
            facts: { ["The tables of the connection.", "Tables: \($0.objects.count)"] },
            content: { workspace, license, close in
                AnyView(VStack {
                    Text(verbatim: "\(workspace.objects.count), \(license.status.isEntitled)")
                    Tables(workspace: workspace, close: close)
                })
            }
        )
    }

    @Test func aScreenReachesTheStoreAndTheTablesOfTheConnection() async throws {
        DriverRegistry.register(SQLiteDriver.self)
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("module-\(UUID().uuidString).sqlite")
        try Data().write(to: file)
        defer { try? FileManager.default.removeItem(at: file) }
        let id = UUID().uuidString, seen = Seen(), added = screen(id: id, seen)
        #expect(WorkspaceScreens.register(added))
        #expect(WorkspaceScreens.all.contains { $0.id == id })

        let workspace = try WorkspaceViewModel(storePath: ":memory:")
        #expect(!added.isEnabled(workspace))
        let profile = ConnectionProfile(driverID: "sqlite", name: "Shop", filePath: file.path)
        await workspace.connect(profile: profile)
        defer { workspace.disconnect() }
        let session = try #require(workspace.session)
        for try await _ in session.connection.execute("CREATE TABLE orders (id INTEGER PRIMARY KEY)") {}
        try await workspace.refreshObjects()
        #expect(added.isEnabled(workspace))
        await workspace.refreshSchemaAndWait()
        #expect(workspace.schemaStatus.revision != nil && workspace.rulesRevision > 0)

        workspace.openScreen(id)
        #expect(workspace.activeTabID == "tool:\(id)")
        #expect(seen.hasStore && seen.profileID == profile.id)
        #expect(added.facts(workspace) == ["The tables of the connection.", "Tables: \(workspace.objects.count)"])

        workspace.reveal(SchemaObjectKey(database: nil, name: "orders", kind: "table"))
        #expect(workspace.objects.first { $0.id == workspace.selectedObjectID }?.name == "orders")
        #expect(workspace.activeTabID != "tool:\(id)")
        workspace.reveal(SchemaObjectKey(database: nil, name: "gone", kind: "table"))
        #expect(workspace.quickActionError != nil)
    }

    @Test func aScreenReadsAndWritesNames() async throws {
        DriverRegistry.register(SQLiteDriver.self)
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("module-\(UUID().uuidString).sqlite")
        try Data().write(to: file)
        defer { try? FileManager.default.removeItem(at: file) }
        let workspace = try WorkspaceViewModel(storePath: ":memory:")
        let profile = ConnectionProfile(driverID: "sqlite", name: "Shop", filePath: file.path)
        await workspace.connect(profile: profile)
        #expect(try await workspace.annotations() == nil, "a connection that is not saved")
        #expect(try await workspace.changeAnnotations { try $0.all().count } == nil)
        workspace.disconnect()
        workspace.save(profile: profile, secrets: ConnectionSecrets())
        await workspace.connect(profile: profile)
        defer { workspace.disconnect() }
        let names = try #require(try await workspace.annotations())
        let place = SchemaAnnotation.Place(object: SchemaObjectKey(database: nil, name: "orders", kind: "table"))
        let edit = SchemaAnnotations.Edit(place: place, field: .displayName, value: "Purchases", former: nil)
        let revision = workspace.annotationsRevision
        let conflicts = try await workspace.changeAnnotations { try $0.confirm([edit], by: nil, seen: [:], at: Date()) }
        #expect(conflicts?.isEmpty == true && workspace.annotationsRevision > revision)
        #expect(try names.all().map(\.value) == ["Purchases"])
        // The parts are public for a named database too.
        #expect(try await workspace.annotations(in: nil)?.all().count == 1)
        #expect(try await workspace.changeAnnotations(in: nil) { try $0.all().count } == 1)

        // An earlier step of the change can have been saved.
        let written = workspace.annotationsRevision
        let long = SchemaAnnotations.Edit(place: place, field: .displayName, value: String(repeating: "x", count: 201), former: "Purchases")
        await #expect(throws: SchemaAnnotations.Refusal.self) {
            _ = try await workspace.changeAnnotations { try $0.confirm([long], by: nil, seen: [:], at: Date()) }
        }
        #expect(workspace.annotationsRevision > written)
        // Not called, since it can wait for a person.
        func author() async -> String? { await workspace.annotationAuthor() }
    }

    /// The numbers that were counted before, of every table at once.
    @Test func aScreenShowsWhatWasCounted() async throws {
        DriverRegistry.register(SQLiteDriver.self)
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("module-\(UUID().uuidString).sqlite")
        try Data().write(to: file)
        defer { try? FileManager.default.removeItem(at: file) }
        let workspace = try WorkspaceViewModel(storePath: ":memory:")
        #expect(try countedTables(of: workspace) == nil, "without a connection")
        let profile = ConnectionProfile(driverID: "sqlite", name: "Shop", filePath: file.path)
        workspace.save(profile: profile, secrets: ConnectionSecrets())
        await workspace.connect(profile: profile)
        defer { workspace.disconnect() }
        #expect(try countedTables(of: workspace)?.isEmpty == true)
        let orders = TableRef(name: "orders"), measurements = try #require(workspace.measurements(in: nil))
        let evidence = Evidence(count: .exact, source: .query, readAt: Date(timeIntervalSince1970: 60), rowsRead: 7)
        let rows = ReadingResult.Number(measure: .rows, value: 7, evidence: evidence)
        let result = ReadingResult(numbers: [rows], rowsRead: 7, isOver: true)
        try measurements.keep(result, of: TableReading(table: orders, measures: [.rows]), columns: [])
        #expect(try countedTables(of: workspace)?[orders]?.map(\.number) == [rows])
    }

    /// What it shows of the names counts as shown in an export as well.
    @Test func aModuleSaysWhichNamesItsScreensShow() {
        let former = WorkspaceScreens.annotations
        defer { WorkspaceScreens.annotations = former }
        let field = SchemaAnnotation.Field(rawValue: "of_the_module"), counted = SchemaAnnotation.Field(rawValue: "counted_by_the_module")
        WorkspaceScreens.annotations = SchemaAnnotation.Screens(
            fields: [field], fieldsWithRowValues: [counted], kinds: ["of_the_module": [.description]]
        )
        let entry = SchemaAnnotation(
            place: SchemaAnnotation.Place(object: SchemaObjectKey(database: nil, name: "orders", kind: "table")), field: field, value: "Blue",
            state: .confirmed, source: .person, changedAt: Date(timeIntervalSince1970: 0)
        )
        #expect(entry.isShown(by: WorkspaceScreens.annotations) && !entry.isShown(by: SchemaAnnotation.Screens()))
    }

    @Test func aScreenReviewsComments() async throws {
        DriverRegistry.register(SQLiteDriver.self)
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("module-\(UUID().uuidString).sqlite")
        try Data().write(to: file)
        defer { try? FileManager.default.removeItem(at: file) }
        let workspace = try WorkspaceViewModel(storePath: ":memory:")
        let edits = [CommentEdit(object: TableRef(name: "orders"), kind: .table, new: "One row for each order")]
        await #expect(throws: DriverError.self) { try await workspace.reviewComments(edits) { _ in } }
        await workspace.connect(profile: ConnectionProfile(driverID: "sqlite", name: "Shop", filePath: file.path))
        defer { workspace.disconnect() }
        // The error has the reason in words for a person.
        let error = await #expect(throws: (any Error).self) {
            try await workspace.reviewComments(edits) { saved in Issue.record("saved \(saved.count)") }
        }
        #expect(error?.localizedDescription == "BerryDB cannot write comments on this kind of server.")
    }

    @Test func aScreenRunsWorkThatItCanStop() async throws {
        let workspace = try WorkspaceViewModel(storePath: ":memory:"), seen = Seen()
        let work = workspace.startWork("Report") {
            do { try await Task.sleep(nanoseconds: 3_600_000_000_000) } catch { seen.failure = error }
        }
        work.cancel()
        await work.value
        #expect(seen.failure is CancellationError)
    }

    @Test func aScreenReadsNamesAndTypesAsAComparisonDoes() {
        func takesCasesForOne(_ engine: SchemaSnapshot.Engine) -> Bool {
            SchemaSnapshot(engine: engine, version: "", readAt: Date(timeIntervalSince1970: 0), schemas: [], objects: []).takesCasesForOne
        }
        #expect(takesCasesForOne(.mysql) && !takesCasesForOne(.postgres) && !takesCasesForOne(.sqlserver))
        #expect(SchemaSnapshot.Engine.mysql.folded("ÉTAT") == "état" && SchemaSnapshot.Engine.sqlite.folded("ÉTAT") == "État")
        #expect(RecordedSchemaReader.isWholeType("int") && !RecordedSchemaReader.isWholeType("nvarchar"))
    }

    @Test func aScreenDrawsTheSchemaItCompares() {
        let orders = SchemaSnapshot.Object(
            key: SchemaObjectKey(database: nil, name: "orders", kind: "table"), definition: SchemaDefinition(columns: [], indexes: []),
            rules: TableRules()
        )
        let snapshot = SchemaSnapshot(engine: .sqlite, version: "", readAt: Date(timeIntervalSince1970: 0), schemas: [], objects: [orders])
        #expect(GraphReader.StoredDiagram(of: snapshot).model.tables.map(\.ref.name) == ["orders"])
        #expect(DiagramFonts.app.width(of: "orders", as: .tableName) > DiagramFonts.app.width(of: "orders", as: .schemaName))
    }

    @Test func aModuleWithoutItsResourcesIsToldSo() {
        #expect(resourceBundle(named: "BerryDB_Missing.bundle") == nil)
    }

    @Test func aScreenCopiesAsTheOthersDo() {
        let pasteboard = NSPasteboard.withUniqueName()
        defer { pasteboard.releaseGlobally() }
        pasteboard.declareTypes([.png], owner: nil)
        #expect(pasteboard.setData(Data([1]), forType: .png) && pasteboard.types?.contains(.png) == true)
        pasteboard.copyText("orders")
        #expect(pasteboard.types?.contains(.png) == false && pasteboard.string(forType: .string) == "orders")
    }

    @Test func aScreenSavesAsTheOthersDo() async throws {
        #expect(try await offMainActor { 6 * 7 } == 42)
        #expect(safeFileName("shop/orders", fileExtension: "csv") == "shop_orders.csv")
        // Not called, since it waits for a person.
        func ask() async -> URL? { await NSSavePanel().chosenPlace() }

        let place = FileManager.default.temporaryDirectory.appendingPathComponent("module-\(UUID().uuidString).xml")
        defer { try? FileManager.default.removeItem(at: place) }
        let file = try ReplacementFile(for: place)
        defer { file.discard() }
        try file.handle.write(contentsOf: Data(WorkbookText.attribute("\"R&D\"").utf8))
        try file.commit()
        #expect(try String(contentsOf: place, encoding: .utf8) == "&quot;R&amp;D&quot;")
        #expect(WorkbookText.sheetReference("it's") == "'it''s'" && !WorkbookText.isStored(.infinity))
        #expect(WorkbookText.maxColumns == 16_384 && WorkbookText.maxCellLength == 32_767)
        let namespaces = [WorkbookText.mainNamespace, WorkbookText.packageNamespace, WorkbookText.relationshipNamespace]
        #expect(namespaces.allSatisfy { $0.hasPrefix("http://schemas.openxmlformats.org/") })
    }

    /// A number is explained in one way on each screen.
    @Test func aScreenSaysHowANumberIsKnown() {
        let evidence = Evidence(count: .exact, source: .query, readAt: Date(timeIntervalSince1970: 60), rowsRead: 1)
        let one = explained(evidence, rows: 1, took: .seconds(90))
        _ = one.mark.body
        #expect(one.words[0] == "1 row" && one.words[1].contains("30") && one.words[2] == "Every row was counted.")
        #expect(explained(evidence, rows: 12, took: .seconds(5)).words[0] == "12 rows")
        _ = EvidenceButton(evidence: evidence, text: "1 row", spoken: "The rows of orders")
    }

    /// A reading of a table looks the same on each screen.
    @Test func aScreenReadsATableWithTheSamePanel() throws {
        let workspace = try WorkspaceViewModel(storePath: ":memory:")
        let model = ReadingModel(TableReading(table: TableRef(name: "orders"), measures: [.rows]), in: workspace)
        _ = ReadingPanel(model, onClose: {}) { result in Text(verbatim: "\(result.rowsRead)") }
        // Nothing is read, and without a connection nothing can be.
        #expect(model.cost == nil && model.result == nil && model.way == nil)
        #expect(!model.isRunning && !model.canStart && !model.canGoOn && !model.canPause)
        // A screen can say that none may begin now.
        let mayBegin = model.mayBegin()
        model.mayBegin = { false }
        #expect(mayBegin && !model.canStart)
        for act in [model.start, model.goOn, model.pause, model.stop, model.close] { act() }
        #expect(ListRow(list: "values", place: 1) == ListRow(list: "values", place: 1))
    }
}
