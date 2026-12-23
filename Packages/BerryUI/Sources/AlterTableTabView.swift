import BerryCore
import SwiftUI

/// The ALTER designer as a tab: prefilled from the live table, and the review
/// sheet shows the diff's statements and runs them.
struct AlterTableTabView: View {
    let viewModel: WorkspaceViewModel
    let original: TableDesign
    let groupID: String

    var body: some View {
        TableDesignerSheet(
            review: { edited, onApplied in
                viewModel.reviewAlteration(original: original, edited: edited, onApplied: onApplied)
            },
            hasStatements: { edited in
                !viewModel.plannedAlteration(original: original, edited: edited).isEmpty
            },
            onClose: {
                viewModel.closeTab(id: WorkspaceTab.alterTable(original).id, inGroup: groupID)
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
            driver: viewModel.session?.config.driver ?? .sqlite,
            availableSchemas: viewModel.availableSchemas
        )
        // The designer keeps its edited columns in `@State`, and a pane shows
        // every tab in the same place. Without an identity of its own the
        // next tab compared the columns of the tab before with its own table,
        // planned to drop every column of that table and offered to apply it.
        .id(WorkspaceTab.alterTable(original).id)
        .openTransactionBanner(viewModel.transaction, session: viewModel.session, changesSchema: true)
    }
}
