import BerryDriverKit

extension TransactionScope {
    /// Runs `statements`, which drop or empty objects or drop a user, inside
    /// the transaction that is open or, for several of them, inside one of
    /// their own, so that a failure undoes them all. On MySQL and MariaDB
    /// each would commit the open transaction, so they are refused in one
    /// and are otherwise saved one by one; a failure after the first is
    /// then a `PartialApplyError`.
    ///
    /// A single statement gets no transaction of its own: it gains nothing
    /// from one, and SQL Server drops some objects in none. In a database
    /// that holds such objects several statements get none either.
    public static func runDrops(
        _ statements: [String], on session: Session, authorization: WriteAuthorization
    ) async throws {
        // SQLite empties a table with DELETE, which changes no schema.
        let changesSchema = statements.contains(where: session.dialect.transactions.mayCommitImplicitly)
        try await session.alone(for: .drop) {
            var joinsOnly = statements.count == 1
            if !joinsOnly { joinsOnly = await holdsObjectsDroppedOnlyAlone(session) }
            try await run(
                statements, on: session, changesSchema: changesSchema, joinsOnly: joinsOnly, authorization: authorization
            )
        }
    }

    /// Throws the refusal that `runDrops` would end in on MySQL and MariaDB
    /// while a transaction is open, for a caller that asks for approval
    /// first: a confirmation that cannot lead to anything is not shown. The
    /// answer can change while the dialog is open, so `runDrops` checks again.
    ///
    /// Asks the server only when nothing else runs. Otherwise the dialog
    /// would wait for that, and what the app knows itself has to do.
    public static func checkDrops(_ statements: [String], on session: Session) async throws {
        guard session.supportsTransactions,
              statements.contains(where: session.dialect.transactions.mayCommitImplicitly) else { return }
        guard session.gate.isFree else {
            let origin = SessionStateTracker.shared.openTransactionOrigin(for: session.id)
            if origin == .manual { throw OpenTransactionRefusal.schemaChange }
            return
        }
        var options = Options(changesSchema: true, work: .drop)
        options.joinsOnly = true
        _ = try await run(on: session, options: options) { _ in (true, .commit) }
    }

    /// Not asked inside an open transaction, which the statements join
    /// whatever the answer. A server whose catalog lacks the columns refuses
    /// the question and has no such objects, which reads as no.
    private static func holdsObjectsDroppedOnlyAlone(_ session: Session) async -> Bool {
        guard let query = session.dialect.transactions.objectsDroppedOnlyAloneQuery,
              await session.serverTransactionState() != .open
        else { return false }
        var answer: BerryValue?
        do {
            for try await event in QueryService.execute(query, on: session, autoLimit: nil, recordHistory: false) {
                if case .rows(let rows) = event { answer = rows.first?.first }
            }
        } catch {
            return false
        }
        return answer == .int(1)
    }
}
