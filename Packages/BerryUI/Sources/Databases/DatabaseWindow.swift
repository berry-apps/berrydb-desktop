import BerryDriverKit
import SwiftUI

/// Ties a window to the database it is for. `target` is the value that macOS
/// restores the window with, so it follows what the window connects to.
struct DatabaseWindow: ViewModifier {
    @Binding var target: DatabaseWorkspaceTarget?
    let viewModel: WorkspaceViewModel
    let onConnect: () -> Void

    func body(content: Content) -> some View {
        content
            .onChange(of: target, initial: true) { _, target in
                guard let target, viewModel.activeProfileID == nil, !viewModel.isConnecting else { return }
                viewModel.windowTarget = target
            }
            .onChange(of: viewModel.windowTarget) { _, now in
                if target != now { target = now }
            }
            // Another window can have this one connect.
            .onChange(of: viewModel.databaseWorkspaceTarget) { _, now in
                if now != nil { onConnect() }
            }
            .task {
                guard let target, target.consumeInitialConnectionAuthorization() else { return }
                await viewModel.connectDatabaseWorkspace(target)
                onConnect()
            }
    }
}

/// In the place of the tabs while a window for one database is not connected:
/// after macOS restored it, after a disconnect, or when the server refused.
struct DatabaseWindowStart: View {
    let viewModel: WorkspaceViewModel
    let target: DatabaseWorkspaceTarget
    let onConnect: () -> Void
    @State private var showsList = false

    private var connection: String? { viewModel.profiles.first { $0.id == target.profileID }?.name }

    var body: some View {
        ContentUnavailableView {
            Label(target.database, systemImage: viewModel.errorMessage == nil ? "cylinder" : "exclamationmark.triangle")
        } description: {
            if let error = viewModel.errorMessage {
                Text(verbatim: error).textSelection(.enabled)
            } else {
                Text(verbatim: Self.note(connection: connection))
            }
        } actions: {
            Button(L("Connect")) { connect(to: target) }
                .buttonStyle(.borderedProminent)
                .disabled(connection == nil)
            Button(L("Choose Another Database…")) { showsList = true }
                .disabled(connection == nil)
                .popover(isPresented: $showsList, arrowEdge: .bottom) {
                    DatabaseListPopover(viewModel: viewModel, current: nil, note: L("The database opens in this window.")) { name, databases in
                        showsList = false
                        if let other = viewModel.target(for: name, among: databases) { connect(to: other) }
                    }
                }
        }
    }

    /// macOS restores the window also after its connection was deleted.
    static func note(connection: String?) -> String {
        guard let connection else { return L("The saved connection for this database is unavailable.") }
        return L("This window is for a database of the connection “\(connection)”. BerryDB connects when you choose Connect.")
    }

    private func connect(to target: DatabaseWorkspaceTarget) {
        guard !WorkspaceViewModel.focus(on: target, insteadOf: viewModel) else { return }
        Task {
            await viewModel.connectDatabaseWorkspace(target)
            onConnect()
        }
    }
}

/// Shown once the server no longer has the database of the window.
struct LostDatabaseNotice: View {
    let viewModel: WorkspaceViewModel
    let onChoose: () -> Void

    var body: some View {
        if let name = viewModel.lostDatabase {
            WindowNotice(text: Self.text(name, keepsEmpty: viewModel.dataSourceSession == nil)) {
                Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange).accessibilityHidden(true)
            } action: {
                Button(L("Choose Another Database…"), action: onChoose)
            }
        }
    }

    /// A database that the account may not use any more is not listed either.
    /// MongoDB makes a database with the first data that is stored in it
    /// (https://www.mongodb.com/docs/manual/core/databases-and-collections/),
    /// and does not list one without a collection.
    static func text(_ name: String, keepsEmpty: Bool) -> String {
        keepsEmpty
            ? L("The server no longer lists the database “\(name)”. What was typed here is kept and opens again in a window for a database of this name.")
            : L("The server no longer lists the database “\(name)”. MongoDB keeps a database only while it has a collection.")
    }
}

/// What the assistant works with in another database (`assistantNote`).
struct AssistantDatabaseNote: View {
    let text: String

    var body: some View {
        WindowNotice(text: text) {
            Image(systemName: "info.circle").foregroundStyle(.secondary).accessibilityHidden(true)
        } action: {
            EmptyView()
        }
    }
}
