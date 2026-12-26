import BerryCore
import BerryDriverKit
import SwiftUI

/// Bridge that lets detached-tab windows reach the main workspace's view model
/// (D1). One workspace per app for now, so a single weak
/// reference is enough; the window looks its tab up by id.
@MainActor
public final class DetachedWorkspace {
    public static let shared = DetachedWorkspace()
    public weak var viewModel: WorkspaceViewModel?
    private init() {}
}

/// One tab moved into its own independent window (D1). The content
/// is backed by the SAME document/session as the main window — it's the tab
/// relocated, not a copy. Closing the window closes the tab, after the same
/// question about unsaved work.
public struct DetachedTabWindow: View {
    /// The smallest content of the window. Every tab has to fit it.
    static let minimumSize = CGSize(width: 640, height: 420)

    public let tabID: String

    public init(tabID: String) {
        self.tabID = tabID
    }

    public var body: some View {
        if let viewModel = DetachedWorkspace.shared.viewModel,
           let tab = viewModel.tab(for: tabID) {
            content(tab, viewModel: viewModel)
                .environment(viewModel)
                .connectionWaitBanner(viewModel.session)
                .safeAreaInset(edge: .top, spacing: 0) { ReadOnlyReconnectNotice(viewModel: viewModel) }
                .safeAreaInset(edge: .top, spacing: 0) { ConnectionStrip(name: viewModel.connectionTitle) }
                .environment(\.connectionEnvironment, viewModel.openProtection?.label)
                .environment(\.isReadOnlyConnection, viewModel.isReadOnlySession)
                .navigationTitle(tab.title)
                .navigationSubtitle(viewModel.protectionSubtitle)
                .frame(minWidth: Self.minimumSize.width, minHeight: Self.minimumSize.height)
                .background(WindowCloseObserver(mayClose: { window, close in
                    viewModel.confirmingUnsavedWork(in: [tab], before: .closingTabs, window: window, then: close)
                }))
                .onDisappear {
                    viewModel.closeDetachedTab(tabID)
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
                    viewModel.confirmingConnect { await viewModel.connect(profile: profile, alreadyBegun: true) }
                },
                onSaveQueryReplay: { sql, durationMS, origin, rowLimit, note in
                    await viewModel.saveQueryReplay(
                        sql: sql, durationMS: durationMS, origin: origin, rowLimit: rowLimit, note: note
                    )
                },
                onVisualize: { viewModel.openChart(of: $0, in: document) },
                planLibrary: viewModel.planLibrary
            )
        case .table(let state):
            TableTabView(
                state: state,
                session: viewModel.session,
                onOpenReference: { fk, value in viewModel.jumpToReference(fk, value: value, from: state.object) },
                confirmReread: { viewModel.confirmingReread(of: .table(state), then: $0) },
                onOpenDiagram: { viewModel.openDiagram(of: state.object) },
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
        case .collection(let state):
            CollectionTabView(
                state: state,
                session: viewModel.dataSourceSession,
                onWrite: { changes in await viewModel.applyCollectionWrites(changes) }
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
                onApplyWrites: { changes in await viewModel.applyDataSourceWrites(changes) }
            )
        case .elasticsearchQuery(let state):
            ElasticsearchQueryTabView(
                state: state,
                session: viewModel.dataSourceSession,
                collections: viewModel.collections.map(\.name),
                onApplyWrites: { changes in await viewModel.applyDataSourceWrites(changes) }
            )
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
