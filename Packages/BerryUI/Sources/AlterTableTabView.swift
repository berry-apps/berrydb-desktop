import BerryCore
import SwiftUI

/// The ALTER designer as a tab: prefilled from the live table, and the review
/// sheet shows the diff's statements and runs them.
struct AlterTableTabView: View {
    let viewModel: WorkspaceViewModel
    let draft: TableDesignDraft
    /// Closes the tab where it is shown, in a pane or in a window of its own.
    let onClose: () -> Void

    private var tab: WorkspaceTab { .alterTable(draft) }

    var body: some View {
        TableDesignerSheet(
            draft: draft,
            review: { edited, onApplied in
                viewModel.reviewAlteration(original: draft.original, edited: edited, onApplied: onApplied)
            },
            hasStatements: { edited in
                !viewModel.plannedAlteration(original: draft.original, edited: edited).isEmpty
            },
            onClose: onClose,
            onCancel: { viewModel.confirmingUnsavedWork(in: [tab], before: .closingTabs, then: { onClose() }) },
            alterReview: { edited in
                viewModel.alterReview(original: draft.original, edited: edited)
            },
            migrationPreview: { edited in
                await viewModel.migrationPreview(editing: edited)
            },
            referenceableTables: viewModel.referenceableTables,
            columnsProvider: { await viewModel.columns(ofReferenced: $0) },
            driver: viewModel.session?.config.driver ?? .sqlite,
            availableSchemas: viewModel.availableSchemas
        )
        // A pane shows every tab in the same place, so without an identity of
        // its own the designer of the next tab would keep the open review and
        // the findings of the tab before.
        .id(tab.id)
        .openTransactionBanner(viewModel.transaction, session: viewModel.session, changesSchema: true)
    }
}
