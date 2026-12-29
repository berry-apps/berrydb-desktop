import AppKit
import BerryCore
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

/// What a module that adds a screen works with. `BerryUI` is imported without
/// `@testable`, so this compiles only while all of it is public.
@MainActor
@Suite("Workspace screens from public parts", .serialized)
struct WorkspaceScreenModuleTests {
    @MainActor
    private final class Seen {
        var hasStore = false
        var profileID: UUID?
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
}
