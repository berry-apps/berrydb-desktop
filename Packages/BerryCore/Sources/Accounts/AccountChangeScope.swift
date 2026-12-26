import BerryDriverKit

extension TransactionScope {
    /// Runs `statements`, which change what an account is or may do, in a
    /// transaction of their own where the engine has one for them and there
    /// are several. MySQL and MariaDB save each by itself; a failure after
    /// the first is then a `PartialApplyError`.
    ///
    /// Throws an `OpenTransactionRefusal` when a transaction is open, on
    /// every engine: what was reported as changed, a password for example,
    /// would be undone with it later.
    static func runAccountChange(
        _ statements: [String], on session: Session, authorization: WriteAuthorization
    ) async throws {
        try await session.alone(for: .schemaChange) {
            try await refuseOpenTransaction(on: session)
            try await run(
                statements, on: session, changesSchema: true, joinsOnly: statements.count == 1, authorization: authorization
            )
        }
    }

    /// The same refusal for a caller that asks for approval first: nobody is
    /// asked about a change that cannot be made. While something else runs,
    /// only what the app knows itself counts, since the question would wait
    /// for that.
    static func checkAccountChange(on session: Session) async throws {
        guard session.gate.isFree else {
            let origin = SessionStateTracker.shared.openTransactionOrigin(for: session.id)
            if origin == .manual { throw OpenTransactionRefusal.accountChange }
            return
        }
        try await refuseOpenTransaction(on: session)
    }

    private static func refuseOpenTransaction(on session: Session) async throws {
        guard session.supportsTransactions else { return }
        var options = Options(changesSchema: true, recordHistory: false, work: .schemaChange)
        options.joinsOnly = true
        let found = try await run(on: session, options: options) { runner -> (Bool, End) in
            (await runner.isAtomic, .commit)
        }
        if found.value { throw OpenTransactionRefusal.accountChange }
    }
}
