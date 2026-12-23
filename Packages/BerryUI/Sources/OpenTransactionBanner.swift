import BerryCore
import BerryDriverKit
import SwiftUI

/// Says above a screen that applies changes that the connection holds an open
/// transaction, which those changes join, and offers to end it. Without it a
/// grid would show an edit as saved while a rollback can still undo it.
private struct OpenTransactionBanner: ViewModifier {
    let transaction: TransactionController?
    let session: Session?
    /// The screen changes the schema, which MySQL cannot do without
    /// committing the transaction.
    let changesSchema: Bool
    /// Why the last Commit or Rollback pressed here was refused. It stays in
    /// view because a refused COMMIT can also end the transaction.
    @State private var failure: String?

    func body(content: Content) -> some View {
        VStack(spacing: 0) {
            let shown = openTransactionFailure(failure, lastError: transaction?.lastError)
            if let transaction, let session, transaction.isActive || shown != nil {
                banner(transaction, session: session, failure: shown)
                Divider()
            }
            content
        }
    }

    private func banner(_ transaction: TransactionController, session: Session, failure: String?) -> some View {
        HStack(spacing: 8) {
            Image(systemName: failure == nil ? "circle.fill" : "exclamationmark.triangle.fill")
                .foregroundStyle(failure == nil ? .orange : .red)
                .accessibilityHidden(true)
            Text(verbatim: failure ?? openTransactionNote(session.dialect.transactions, changesSchema: changesSchema))
                .fixedSize(horizontal: false, vertical: true)
            Spacer()
            if transaction.isActive {
                Button(L("Commit")) { end(transaction) { await transaction.commit(session: session) } }
                    .help(Text(verbatim: transactionControlHelp(session.dialect.transactions.commit, for: transaction)))
                    .disabled(transaction.isInUse)
                Button(L("Rollback")) { end(transaction) { await transaction.rollback(session: session) } }
                    .help(Text(verbatim: transactionControlHelp(session.dialect.transactions.rollback, for: transaction)))
                    .disabled(transaction.isInUse)
            } else {
                Button(L("Close")) { self.failure = nil }
            }
        }
        .font(.caption)
        .controlSize(.small)
        .padding(.horizontal, 12)
        .padding(.vertical, 6)
    }

    private func end(_ transaction: TransactionController, _ statement: @escaping @MainActor () async -> Bool) {
        Task { failure = await statement() ? nil : transaction.lastError }
    }
}

/// What the banner shows of `failure`, the reason a Commit or Rollback pressed
/// in it was refused. The controller drops its own once another transaction
/// opens or ends, and the banner has to follow: the text would read as being
/// about that one.
func openTransactionFailure(_ failure: String?, lastError: String?) -> String? {
    failure == lastError ? failure : nil
}

/// The statement that Commit or Rollback sends, or why they are off now.
@MainActor
func transactionControlHelp(_ statement: String?, for transaction: TransactionController) -> String {
    transaction.isInUse
        ? L("Changes are still being applied in this transaction. Commit or roll back once that is done.")
        : statement ?? ""
}

/// What the banner says about changes applied while a transaction is open.
func openTransactionNote(
    _ transactions: TransactionDialect, changesSchema: Bool, bundle: Bundle = berryModuleBundle
) -> String {
    if changesSchema, transactions.ddl == .implicitCommit {
        return String(
            localized: "A transaction is open, and this database commits it at each schema change. Commit or roll back before you apply.",
            bundle: bundle
        )
    }
    return String(
        localized: "A transaction is open. Changes applied here become permanent only when you commit.", bundle: bundle
    )
}

extension View {
    func openTransactionBanner(
        _ transaction: TransactionController?, session: Session?, changesSchema: Bool = false
    ) -> some View {
        modifier(OpenTransactionBanner(transaction: transaction, session: session, changesSchema: changesSchema))
    }
}
