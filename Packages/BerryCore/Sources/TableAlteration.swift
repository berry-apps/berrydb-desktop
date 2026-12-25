import BerryDriverKit
import Foundation

/// The changes between a table and its edited design, as the statements the
/// designer shows and runs. `DesignEditDiff` finds the changes and the
/// driver's `SchemaChangeEmitter` writes them.
public struct TableAlteration {
    public let original: TableDesign
    public let edited: TableDesign
    public let driver: DriverID

    public init(original: TableDesign, edited: TableDesign, driver: DriverID) {
        self.original = original
        self.edited = edited
        self.driver = driver
    }

    public var plan: SchemaChangePlan {
        DesignEditDiff.plan(original: original, edited: edited, driver: driver)
    }

    /// The statements of the plan's changes. Blocked edits are not among
    /// them, so a caller shows those next to the statements.
    public func plannedStatements(dialect: any SQLDialect) throws -> [PlannedStatement] {
        try driver.schemaChangeEmitter?.statements(for: plan, dialect: dialect) ?? []
    }

    public func statements(dialect: any SQLDialect) throws -> [String] {
        try plannedStatements(dialect: dialect).map(\.sql)
    }

    /// The statements that add again the keys which the first `applied`
    /// statements dropped for a later one to add in another form, by the
    /// names tables and columns have by then.
    private func restoring(_ planned: [PlannedStatement], applied: Int, dialect: any SQLDialect) throws -> [String] {
        func name(_ change: SchemaChange) -> String? {
            if case .addForeignKey(_, let key) = change { key.constraintName } else { nil }
        }
        let done = planned.prefix(applied).flatMap(\.changes)
        let missing = Set(planned.dropFirst(applied).flatMap(\.changes).compactMap(name))
        let lost = done.enumerated().compactMap { place, change -> SchemaChange? in
            guard case .dropForeignKey(_, let key) = change, let name = key.constraintName, missing.contains(name) else { return nil }
            return done.dropFirst(place + 1).reduce(change.inverse) { $0.renamed(by: $1) }
        }
        return try driver.schemaChangeEmitter?.statements(for: SchemaChangePlan(changes: lost), dialect: dialect).map(\.sql) ?? []
    }

    /// Runs the alteration through the single SQL path, in one transaction
    /// where the engine undoes schema changes with it. Elsewhere a failure
    /// after the first statement is a `PartialApplyError` naming what stays
    /// applied; on MySQL a table's changes are one statement, so there is
    /// none. Returns the number of statements executed.
    ///
    /// Throws `BlockedEditsError` and sends nothing when the plan has a
    /// blocked edit. Throws `TableChangedError` when the table is no longer
    /// the one `original` describes: the statements were worked out from
    /// `original`, and a column added or renamed since could be the one they
    /// drop. The table is read after the approval, which can stay on screen
    /// for minutes.
    @discardableResult
    public func apply(on session: Session, authorization: WriteAuthorization? = nil) async throws -> Int {
        let blocked = plan.blocked
        guard blocked.isEmpty else { throw BlockedEditsError(edits: blocked) }
        let session = session.requiring(database: original.catalog)
        let planned = try plannedStatements(dialect: session.dialect)
        let sqls = planned.map(\.sql)
        guard !sqls.isEmpty else { return 0 }
        let approval = try await QueryService.authorization(for: sqls, on: session, given: authorization)
        do {
            return try await TransactionScope.run(sqls, on: session, changesSchema: true, authorization: approval, check: { [original] in
                let ref = original.ref
                let current = try await TableDesign.load(ref, from: session.introspector)
                guard current.hasSameDefinition(as: original) else { throw TableChangedError(table: ref) }
            })
        } catch var partial as PartialApplyError {
            partial.restoring = (try? restoring(planned, applied: partial.applied.count, dialect: session.dialect)) ?? []
            throw partial
        }
    }
}
