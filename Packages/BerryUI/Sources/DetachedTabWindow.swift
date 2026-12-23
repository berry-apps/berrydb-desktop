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
/// relocated, not a copy. Closing the window closes the tab.
public struct DetachedTabWindow: View {
    public let tabID: String

    public init(tabID: String) {
        self.tabID = tabID
    }

    public var body: some View {
        if let viewModel = DetachedWorkspace.shared.viewModel,
           let tab = viewModel.tab(for: tabID) {
            content(tab, viewModel: viewModel)
                .connectionWaitBanner(viewModel.session)
                .navigationTitle(tab.title)
                .frame(minWidth: 640, minHeight: 420)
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
                isProduction: viewModel.isProductionSession,
                objects: viewModel.objects,
                catalog: viewModel.catalog,
                transaction: viewModel.transaction,
                planRouter: viewModel.planRouter,
                onPersist: { viewModel.persistEditor(document) },
                listedDatabase: viewModel.listedDatabase,
                onDatabaseMayHaveChanged: { viewModel.refreshAfterDatabaseChange() },
                availableProfiles: viewModel.profiles,
                onAttachProfile: { profile in Task { await viewModel.connect(profile: profile) } },
                onSaveQueryReplay: { sql, durationMS, origin, rowLimit in
                    await viewModel.saveQueryReplay(
                        sql: sql, durationMS: durationMS, origin: origin, rowLimit: rowLimit
                    )
                }
            )
        case .table(let state):
            TableTabView(
                state: state,
                session: viewModel.session,
                isProduction: viewModel.isProductionSession,
                onOpenReference: { fk, value in viewModel.jumpToReference(fk, value: value, from: state.object) },
                onOpenDiagram: { viewModel.openDiagram(of: state.object) },
                reviewsWithShortcut: true
            )
            .openTransactionBanner(viewModel.transaction, session: viewModel.session)
        case .alterTable(let original):
            TableDesignerSheet(
                review: { edited, onApplied in
                    viewModel.reviewAlteration(original: original, edited: edited, onApplied: onApplied)
                },
                hasStatements: { edited in
                    !viewModel.plannedAlteration(original: original, edited: edited).isEmpty
                },
                onClose: {
                    viewModel.closeDetachedTab(WorkspaceTab.alterTable(original).id)
                },
                editingExisting: original,
                alterReview: { edited in
                    viewModel.alterReview(original: original, edited: edited)
                },
                migrationPreview: { edited in
                    await viewModel.migrationPreview(editing: edited)
                },
                referenceableTables: viewModel.referenceableTables,
                columnsProvider: { await viewModel.columns(ofReferenced: $0) },
                driver: viewModel.session?.config.driver ?? .sqlite
            )
            .openTransactionBanner(viewModel.transaction, session: viewModel.session, changesSchema: true)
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
                isProduction: viewModel.isProductionSession,
                onWrite: { changes in await viewModel.applyDataSourceWrite(changes) }
            )
        case .mongoShell(let state):
            MongoShellTabView(
                state: state,
                session: viewModel.dataSourceSession,
                isProduction: viewModel.isProductionSession,
                collections: viewModel.collections.map(\.name),
                onApplyWrites: { changes in await viewModel.applyDataSourceWrites(changes) }
            )
        case .qdrantQuery(let state):
            QdrantQueryTabView(
                state: state,
                session: viewModel.dataSourceSession,
                isProduction: viewModel.isProductionSession,
                collections: viewModel.collections.map(\.name),
                onApplyWrites: { changes in await viewModel.applyDataSourceWrites(changes) }
            )
        case .elasticsearchQuery(let state):
            ElasticsearchQueryTabView(
                state: state,
                session: viewModel.dataSourceSession,
                isProduction: viewModel.isProductionSession,
                collections: viewModel.collections.map(\.name),
                onApplyWrites: { changes in await viewModel.applyDataSourceWrites(changes) }
            )
        case .diagram(let state):
            DiagramTabView(
                state: state,
                isProduction: viewModel.isProductionSession,
                isConnectionLost: viewModel.isConnectionLost,
                onOpen: { viewModel.openData(of: $0, from: state) }
            )
        case .mermaidDiagram(let state):
            MermaidTabView(source: state.source)
        }
    }
}
