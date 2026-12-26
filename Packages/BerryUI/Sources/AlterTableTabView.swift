import BerryCore
import SwiftUI

/// The designer of a table as a tab: of an existing one, prefilled from the
/// live table, or of a new one. The review sheet shows the statements and
/// runs them, with those of the other open designers when asked to.
struct AlterTableTabView: View {
    let viewModel: WorkspaceViewModel
    let draft: TableDesignDraft
    /// The tab the designer is in, when it is not one of its own.
    var tool: WorkspaceTab?
    /// Closes the tab where it is shown, in a pane or in a window of its own.
    let onClose: () -> Void

    private var tab: WorkspaceTab { tool ?? .alterTable(draft) }

    var body: some View {
        VStack(spacing: 0) {
            if let edits = viewModel.removal(of: draft) {
                HStack(spacing: 8) {
                    Label(
                        L("This table is planned for removal on the diagram. Changes that are applied here leave that as it is."),
                        systemImage: "exclamationmark.triangle.fill"
                    )
                    .foregroundStyle(.orange)
                    .fixedSize(horizontal: false, vertical: true)
                    Spacer()
                    Button(L("Keep the Table")) { viewModel.keepTable(of: draft, in: edits) }
                }
                .font(.caption)
                .controlSize(.small)
                .padding(.horizontal, 12)
                .padding(.vertical, 6)
                Divider()
            }
            designer
        }
    }

    @ViewBuilder
    private var designer: some View {
        let others = viewModel.designs(beside: draft)
        TableDesignerSheet(
            draft: draft,
            review: { edited, onApplied in
                if draft.isReviewedTogether, !others.isEmpty {
                    viewModel.review([draft] + others, onApplied: onApplied)
                } else if draft.createsTable {
                    viewModel.reviewNewTable(edited, onApplied: onApplied)
                } else {
                    viewModel.reviewAlteration(original: draft.original, edited: edited, onApplied: onApplied)
                }
            },
            hasStatements: { edited in
                draft.createsTable || !viewModel.plannedAlteration(original: draft.original, edited: edited).isEmpty
            },
            onClose: onClose,
            onCancel: { viewModel.confirmingUnsavedWork(in: [tab], before: .closingTabs, then: { onClose() }) },
            alterReview: { _ in
                var review = viewModel.review(of: draft)
                if draft.isReviewedTogether, review.blocked.isEmpty, !others.isEmpty {
                    review.blocked = viewModel.blockedTogether([draft] + others)
                }
                return review
            },
            migrationPreview: { edited in
                draft.createsTable ? [] : await viewModel.migrationPreview(editing: edited, renamedFrom: draft.original.name)
            },
            referenceableTables: viewModel.referenceableTables + viewModel.plannedTables,
            columnsProvider: { await viewModel.columns(ofReferenced: $0) },
            driver: viewModel.session?.config.driver ?? .sqlite,
            availableSchemas: viewModel.availableSchemas,
            others: others.map(\.design.name),
            onAnother: { viewModel.openAnotherNewTable() }
        )
        // A pane shows every tab in the same place, so without an identity of
        // its own the designer of the next tab would keep the open review and
        // the findings of the tab before. Not that of the tab, which changes
        // with the name of the table while the review shows what ran.
        .id(draft.id)
        .openTransactionBanner(viewModel.transaction, session: viewModel.session, changesSchema: true)
    }
}
