import BerryCore
import BerryDriverKit
import BerryDriverTestKit
import BerryStore
import Foundation
import SwiftUI
import Testing

@testable import BerryUI

/// The list of databases and the windows it opens, for a person to look at.
@MainActor
@Suite("Database window pictures", .enabled(if: ViewSnapshot.folder != nil), .serialized)
struct DatabaseWindowPictures {
    private struct Refusal: LocalizedError {
        var errorDescription: String? { "ERROR: permission denied for table pg_database (42501)" }
    }

    private static let databases = [
        DatabaseInfo(name: "analytics"), DatabaseInfo(name: "a_database_with_a_name_that_is_longer_than_the_list_is_wide"),
        DatabaseInfo(name: "shop"), DatabaseInfo(name: "shop_archive"), DatabaseInfo(name: "template0", isSystem: true),
        DatabaseInfo(name: "template1", isSystem: true),
    ]

    private func write(
        _ name: String, height: CGFloat = 320, databases: [DatabaseInfo]? = Self.databases,
        change: (DatabaseListModel) -> Void = { _ in }
    ) async throws {
        let model = DatabaseListModel(current: "shop") {
            guard let databases else { throw Refusal() }
            return databases
        }
        await model.load()
        change(model)
        let list = DatabaseListView(model: model, note: L("Another database opens in a window of its own."), open: { _, _ in })
        try await ViewSnapshot.write(
            "database-list-\(name)", size: CGSize(width: DatabaseListView.width, height: height), settle: .milliseconds(300), list
        )
    }

    @Test("The list")
    func list() async throws {
        try await write("databases")
        try await write("system") { $0.showsSystem = true }
        try await write("search") { model in
            model.search = "shop"
            model.select(-1)
        }
        try await write("refused", databases: nil) { $0.search = "analytics" }
        try await write("unlisted") { model in
            model.search = "elsewhere"
            _ = model.submit()
        }
        let many = (1...60).map { DatabaseInfo(name: "tenant_\($0)") }
        try await write("many", height: 420, databases: many)
    }

    @Test("The sidebar, a window that waits and a database that is gone")
    func windows() async throws {
        let file = TemporaryStoreFile(), server = StubDatabaseServer()
        defer { file.remove() }
        let profile = server.profile
        try BerryStore(path: file.path).save(profile)
        let window = try server.window(on: file.path)
        let target = DatabaseWorkspaceTarget(profileID: profile.id, database: "archive")
        await window.connectDatabaseWorkspace(target)
        defer { window.disconnect() }

        for width in [180.0, 280.0] {
            let sidebar = VStack(spacing: 0) {
                DatabaseSwitcher(viewModel: window, open: { _, _ in })
                Spacer()
            }
            try await ViewSnapshot.write("database-sidebar-\(Int(width))", size: CGSize(width: width, height: 60), sidebar)
        }
        try await picture(of: window, "database-window")
        window.lostDatabase = "archive"
        try await picture(of: window, "database-window-lost")
        window.disconnect()

        let waiting = try server.window(on: file.path)
        waiting.windowTarget = target
        let missing = try server.window(on: file.path)
        await missing.connectDatabaseWorkspace(DatabaseWorkspaceTarget(profileID: profile.id, database: "missing"))
        let deleted = try server.window(on: file.path)
        deleted.windowTarget = DatabaseWorkspaceTarget(profileID: UUID(), database: "archive")
        for (name, viewModel) in [("waits", waiting), ("missing", missing), ("deleted", deleted)] {
            let shown = try #require(viewModel.disconnectedTarget)
            try await ViewSnapshot.write(
                "database-window-\(name)", size: CGSize(width: 520, height: 320),
                DatabaseWindowStart(viewModel: viewModel, target: shown, onConnect: {})
            )
        }
    }

    private func picture(of viewModel: WorkspaceViewModel, _ name: String) async throws {
        let (workspace, window) = try WorkspacePanes.openSmallestWindow(viewModel)
        defer {
            window.contentViewController = nil
            window.orderOut(nil)
        }
        try await ViewSnapshot.write(name, size: WorkspaceView.minimumSize, settle: .milliseconds(400), workspace)
    }

    @Test("The filter of the history")
    func history() async throws {
        let entries = ([("SELECT count(*) FROM orders", "shop_archive"), ("SELECT 1", nil)] as [(String, String?)]).map { sql, database in
            QueryHistoryEntry(
                profileID: nil, sql: sql, startedAt: Date(timeIntervalSince1970: 1_797_000_000), durationMS: 12, status: "success",
                rowCount: 1, databaseName: database
            )
        }
        try await ViewSnapshot.write("database-history-entries", size: CGSize(width: 620, height: 300), HistoryView(
            entries: entries, hasMore: false, onSearch: { _ in }, onLoadMore: {}, onInsert: { _ in }, onClear: {},
            database: "shop_archive", showsAll: .constant(false), onClose: {}
        ))
        for (name, showsAll) in [("own", false), ("all", true)] {
            try await ViewSnapshot.write("database-history-\(name)", size: CGSize(width: 620, height: 300), HistoryView(
                entries: [], hasMore: false, onSearch: { _ in }, onLoadMore: {}, onInsert: { _ in }, onClear: {},
                database: "shop_archive", showsAll: .constant(showsAll), onClose: {}
            ))
        }
    }

    @Test("What the assistant's panel says about its database, also after a USE")
    func assistantNotes() async throws {
        let file = TemporaryStoreFile(), server = StubDatabaseServer()
        defer { file.remove() }
        let profile = server.profile
        try BerryStore(path: file.path).save(profile)
        let window = try server.window(on: file.path)
        await window.connectDatabaseWorkspace(DatabaseWorkspaceTarget(profileID: profile.id, database: "archive"))
        defer { window.disconnect() }
        for name in ["other", "moved"] {
            if name == "moved" {
                let connection = try #require(window.session?.connection as? SwitchingConnection)
                await connection.use("maintenance")
                try await window.refreshObjects()
            }
            let text = try #require(window.assistantNote)
            for width in [280.0, 420.0] {
                let note = VStack(spacing: 0) {
                    AssistantDatabaseNote(text: text)
                    Spacer()
                }
                try await ViewSnapshot.write("database-assistant-\(name)-\(Int(width))", size: CGSize(width: width, height: 140), note)
            }
        }
    }
}
