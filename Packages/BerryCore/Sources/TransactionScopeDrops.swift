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
    /// from one.
    public static func runDrops(
        _ statements: [String], on session: Session, authorization: WriteAuthorization
    ) async throws {
        // SQLite empties a table with DELETE, which changes no schema.
        let changesSchema = statements.contains(where: session.dialect.transactions.mayCommitImplicitly)
        try await run(
            statements, on: session, changesSchema: changesSchema, joinsOnly: statements.count == 1,
            authorization: authorization
        )
    }
}
