import BerryCore
import SwiftUI

/// The ALTER designer as a tab: prefilled from the live table, the preview
/// shows the diff, apply runs the single SQL path.
struct AlterTableTabView: View {
    let viewModel: WorkspaceViewModel
    let original: TableDesign
    let groupID: String

    var body: some View {
        TableDesignerSheet(
            preview: { edited in
                viewModel.alterStatements(original: original, edited: edited)
            },
            onApply: { edited in
                await viewModel.applyAlteration(original: original, edited: edited)
            },
            onClose: {
                viewModel.closeTab(id: WorkspaceTab.alterTable(original).id, inGroup: groupID)
            },
            editingExisting: original,
            alterWarnings: { edited in
                viewModel.alterWarnings(original: original, edited: edited)
            },
            migrationPreview: { edited in
                await viewModel.migrationPreview(editing: edited)
            },
            tableNames: viewModel.relationalTableNames,
            columnsProvider: { await viewModel.columns(ofTableNamed: $0) },
            driver: viewModel.session?.config.driver ?? .sqlite,
            availableSchemas: viewModel.availableSchemas
        )
        // The designer keeps its edited columns in `@State`, and a pane shows
        // every tab in the same place. Without an identity of its own the
        // next tab compared the columns of the tab before with its own table,
        // planned to drop every column of that table and offered to apply it.
        .id(WorkspaceTab.alterTable(original).id)
    }
}
