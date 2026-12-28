import BerryCore
import BerryDriverKit
import BerryDriverSQLite
import BerryLicense
import BerryStore
import BerryUI
import Foundation
import SwiftUI
import Testing

/// What a module that adds a screen works with. `BerryUI` is imported without
/// `@testable`, so this compiles only while all of it is public.
@MainActor
@Suite("Workspace screens of another module", .serialized)
struct WorkspaceScreenModuleTests {
    @MainActor
    private final class Seen {
        var hasStore = false
        var profileID: UUID?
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
                    Button(action: close) { Text(verbatim: "Close") }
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
}
