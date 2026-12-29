import AppKit
import BerryCore
import BerryDriverKit
import SwiftUI

/// Names a tab in a window of its own together with its workspace, since
/// several windows can each have detached tabs.
public struct DetachedTabTarget: Codable, Hashable, Sendable {
    let workspaceID: UUID
    let tabID: String
}

extension WorkspaceViewModel {
    static func workspace(for target: DetachedTabTarget) -> WorkspaceViewModel? {
        openWorkspaces.allObjects.first { $0.workspaceID == target.workspaceID }
    }

    /// Names a tab that is in a window of its own for that window.
    func detachedTarget(_ tabID: String) -> DetachedTabTarget {
        DetachedTabTarget(workspaceID: workspaceID, tabID: tabID)
    }

    func showDetachedTabs(with openWindow: OpenWindowAction) {
        showDetachedTab = { [weak self] tabID in
            guard let self else { return }
            openWindow(id: "detached-tab", value: self.detachedTarget(tabID))
        }
    }
}

/// One tab moved into its own independent window (D1). The content
/// is backed by the SAME document/session as the main window — it's the tab
/// relocated, not a copy. Closing the window closes the tab, after the same
/// question about unsaved work.
public struct DetachedTabWindow: View {
    /// The smallest content of the window. Every tab has to fit it.
    static let minimumSize = CGSize(width: 640, height: 420)

    public let target: DetachedTabTarget?
    /// Holds on to the workspace, whose main window can close first.
    @State private var owner: WorkspaceViewModel?
    /// The form that a question in this window led to.
    @State private var connectionSheetTarget: ConnectionSheetTarget?
    @Environment(\.openWindow) private var openWindow

    public init(target: DetachedTabTarget?) {
        self.target = target
    }

    private var tabID: String { target?.tabID ?? "" }

    public var body: some View {
        if let target, let viewModel = owner ?? WorkspaceViewModel.workspace(for: target),
           let tab = viewModel.tab(for: target.tabID) {
            content(tab, viewModel: viewModel)
                .tunnelBanner(viewModel.tunnelWatch) { viewModel.reconnectTunnel(from: target.tabID) }
                .modifier(ConnectionForms(viewModel: viewModel, place: target.tabID, target: $connectionSheetTarget))
                .modifier(SSHConnectionAlerts(viewModel: viewModel, place: target.tabID))
                .modifier(ActionErrorAlert(viewModel: viewModel, place: target.tabID))
                .modifier(SchemaScopeSheet(viewModel: viewModel, place: target.tabID))
                .modifier(AnnotationSheets(viewModel: viewModel, place: target.tabID))
                .environment(viewModel)
                .connectionWaitBanner(viewModel.session)
                .saveWaitBanner(viewModel)
                .safeAreaInset(edge: .top, spacing: 0) { ReadOnlyReconnectNotice(viewModel: viewModel, place: target.tabID) }
                .safeAreaInset(edge: .top, spacing: 0) { ChangedProtectionNotice(viewModel: viewModel, place: target.tabID) }
                .safeAreaInset(edge: .top, spacing: 0) { ConnectionStrip(name: viewModel.connectionTitle) }
                .environment(\.connectionEnvironment, viewModel.openProtection?.label)
                .environment(\.isReadOnlyConnection, viewModel.isReadOnlySession)
                .navigationTitle(tab.title)
                .navigationSubtitle(viewModel.protectionSubtitle)
                .frame(minWidth: Self.minimumSize.width, minHeight: Self.minimumSize.height)
                .background(WindowCloseObserver(
                    mayClose: { window, close in
                        viewModel.confirmingUnsavedWork(in: [tab], before: .closingTabs, window: window, then: close)
                    },
                    onOpen: { viewModel.detachedWindows.add($0, of: target.tabID) }
                ))
                // The one of the main window may be gone with it.
                .onAppear {
                    owner = viewModel
                    if viewModel.isClosed { viewModel.showDetachedTabs(with: openWindow) }
                }
                .onDisappear {
                    viewModel.closeDetachedTab(target.tabID)
                }
        } else {
            ContentUnavailableView(
                L("This tab was closed"),
                systemImage: "rectangle.on.rectangle.slash"
            )
            .frame(minWidth: 420, minHeight: 260)
        }
    }

    @ViewBuilder
    private func content(_ tab: WorkspaceTab, viewModel: WorkspaceViewModel) -> some View {
        switch tab {
        case .editor(let document):
            EditorTabView(
                document: document,
                session: viewModel.session,
                objects: viewModel.objects,
                catalog: viewModel.catalog,
                transaction: viewModel.transaction,
                planRouter: viewModel.planRouter,
                confirmReread: { viewModel.confirmingReread(of: .editor(document), then: $0) },
                onPersist: { viewModel.persistEditor(document) },
                listedDatabase: viewModel.listedDatabase,
                onDatabaseMayHaveChanged: { viewModel.refreshAfterDatabaseChange() },
                availableProfiles: viewModel.profiles,
                onAttachProfile: { profile in
                    viewModel.confirmingConnect(from: tabID) { await viewModel.connect(profile: profile, alreadyBegun: true) }
                },
                onSaveQueryReplay: { sql, durationMS, origin, rowLimit, database, note in
                    await viewModel.saveQueryReplay(
                        sql: sql, durationMS: durationMS, origin: origin, rowLimit: rowLimit, database: database, note: note
                    )
                },
                onVisualize: { result in viewModel.open(from: tabID) { viewModel.openChart(of: result, in: document) } },
                planLibrary: viewModel.planLibrary
            )
        case .table(let state):
            TableTabView(
                state: state,
                session: viewModel.session,
                onOpenReference: { fk, value in
                    viewModel.open(from: tabID) { viewModel.jumpToReference(fk, value: value, from: state.object) }
                },
                references: { viewModel.referenceSource(of: $0, in: state.object) },
                confirmReread: { viewModel.confirmingReread(of: .table(state), then: $0) },
                onOpenDiagram: { viewModel.open(from: tabID) { viewModel.openDiagram(of: state.object) } },
                reviewsWithShortcut: true
            )
            .openTransactionBanner(viewModel.transaction, session: viewModel.session)
        case .alterTable(let draft):
            AlterTableTabView(viewModel: viewModel, draft: draft, onClose: { viewModel.closeDetachedTab(tab.id) })
        case .tool:
            // Tools are singleton tabs tied to the main window's chrome.
            ContentUnavailableView(
                L("This tab can't be detached"),
                systemImage: "rectangle.on.rectangle.slash"
            )
        case .screen(let id):
            if let screen = WorkspaceScreens.screen(id), let license = viewModel.license {
                screen.view(in: viewModel, license)
            }
        case .collection(let state):
            CollectionTabView(
                state: state,
                session: viewModel.dataSourceSession,
                onWrite: { changes, prompter in await viewModel.applyCollectionWrites(changes, presenter: prompter) },
                onFindSimilar: { point, vector, name in
                    viewModel.open(from: tabID) { viewModel.findSimilar(to: point, by: vector, in: name) }
                },
                onOpenQuery: { text in
                    viewModel.open(from: tabID) { viewModel.newQueryTab(text: text, title: state.ref.name) }
                }
            )
        case .mongoShell(let state):
            MongoShellTabView(
                state: state,
                session: viewModel.dataSourceSession,
                collections: viewModel.collections.map(\.name),
                onApplyWrites: { changes in await viewModel.applyDataSourceWrites(changes) }
            )
        case .qdrantQuery(let state):
            QdrantQueryTabView(
                state: state,
                session: viewModel.dataSourceSession,
                collections: viewModel.collections.map(\.name),
                onApplyWrites: { changes in await viewModel.applyDataSourceWrites(changes) },
                onFindSimilar: { point, vector, name in
                    viewModel.open(from: tabID) { viewModel.findSimilar(to: point, by: vector, in: name) }
                }
            )
        case .elasticsearchQuery(let state):
            ElasticsearchQueryTabView(
                state: state,
                session: viewModel.dataSourceSession,
                collections: viewModel.collections.map(\.name),
                onApplyWrites: { changes in await viewModel.applyDataSourceWrites(changes) }
            )
        case .dynamoDBQuery(let state):
            DynamoDBQueryTabView(state: state, session: viewModel.session, tables: viewModel.itemTables)
                .id(ObjectIdentifier(state))
        case .diagram(let state):
            WorkspaceDiagramTab(viewModel: viewModel, state: state)
        case .object(let state):
            WorkspaceObjectTab(viewModel: viewModel, state: state)
        case .chart(let state):
            ChartTabView(state: state)
        case .mermaidDiagram(let state):
            MermaidTabView(source: state.source, title: state.title)
        }
    }
}

/// The windows of the tabs that have one of their own.
@MainActor
final class DetachedWindows {
    private struct Entry {
        weak var window: NSWindow?
    }

    private var windows: [String: Entry] = [:]
    /// The tab in whose window another one is to open, by the other's ID.
    private var hosts: [String: String] = [:]

    func open(_ tabID: String, beside host: String) { hosts[tabID] = host }

    /// Called when the window of a tab is there. It joins the window it was
    /// opened from as one of its tabs.
    func add(_ window: NSWindow, of tabID: String) {
        windows = windows.filter { $0.value.window != nil }
        windows[tabID] = Entry(window: window)
        guard let host = hosts.removeValue(forKey: tabID).flatMap({ windows[$0]?.window }), host !== window else { return }
        host.addTabbedWindow(window, ordered: .above)
        window.makeKeyAndOrderFront(nil)
    }

    func window(of tabID: String) -> NSWindow? { windows[tabID]?.window }

    /// The tab whose window has the keyboard, or a sheet or popover of it.
    var keyTabID: String? {
        func hasKeyboard(_ window: NSWindow) -> Bool {
            window.isKeyWindow || (window.sheets + (window.childWindows ?? [])).contains { hasKeyboard($0) }
        }
        return windows.first { _, entry in entry.window.map { hasKeyboard($0) } ?? false }?.key
    }
}

/// Names the connection of a window that has no sidebar, once the connection
/// has a label or is read-only.
struct ConnectionStrip: View {
    let name: String
    @Environment(\.connectionEnvironment) private var label
    @Environment(\.isReadOnlyConnection) private var isReadOnly

    var body: some View {
        if label != nil || isReadOnly {
            HStack(spacing: 6) {
                Text(verbatim: name).font(.caption).lineLimit(1).truncationMode(.middle).help(name)
                WindowEnvironmentBadge()
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 4)
            .background(.bar)
        }
    }
}
