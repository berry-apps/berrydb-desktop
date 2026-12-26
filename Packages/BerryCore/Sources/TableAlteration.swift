import BerryDriverKit
import Foundation

/// The changes between tables and their edited designs, new tables among
/// them, as the statements the designer shows and runs. `DesignEditDiff`
/// finds the changes and the driver's `SchemaChangeEmitter` writes them.
public struct TableAlteration: Sendable {
    public let original: SchemaDesign
    public let edited: SchemaDesign
    public let driver: DriverID

    public init(original: TableDesign, edited: TableDesign, driver: DriverID) {
        var edited = edited
        edited.id = original.id
        self.init(original: SchemaDesign(tables: [original]), edited: SchemaDesign(tables: [edited]), driver: driver)
    }

    public init(original: SchemaDesign, edited: SchemaDesign, driver: DriverID) {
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
        let done = planned.prefix(applied).map(\.changes)
        let missing = Set(planned.dropFirst(applied).flatMap(\.changes).compactMap(name))
        var lost: [SchemaChange] = []
        for (place, changes) in done.enumerated() {
            for change in changes {
                guard case .dropForeignKey(_, let key) = change, let name = key.constraintName, missing.contains(name) else { continue }
                var added = change.inverse
                for later in done.dropFirst(place + 1) { added = added.renamed(by: later) }
                lost.append(added)
            }
        }
        return try driver.schemaChangeEmitter?.statements(for: SchemaChangePlan(changes: lost), dialect: dialect).map(\.sql) ?? []
    }

    /// Runs the alteration through the single SQL path, in one transaction
    /// where the engine undoes schema changes with it. Elsewhere a failure
    /// after the first statement is a `PartialApplyError` naming what stays
    /// applied. Returns the number of statements executed.
    ///
    /// Throws `BlockedEditsError` and sends nothing when the plan has a
    /// blocked edit. Throws `TableChangedError` for the first table that is no
    /// longer the one `original` describes: the statements were worked out
    /// from `original`, and a column added or renamed since could be the one
    /// they drop. The tables are read after the approval, which can stay on
    /// screen for minutes.
    ///
    /// A plan that makes a table again throws a `TableRebuildError` for what
    /// SQLite itself does not refuse. `onStep` gets the position of each of
    /// its statements before it runs.
    @discardableResult
    public func apply(
        on session: Session, authorization: WriteAuthorization? = nil, onStep: (@Sendable (Int) async -> Void)? = nil
    ) async throws -> Int {
        let blocked = plan.blocked
        guard blocked.isEmpty else { throw BlockedEditsError(edits: blocked) }
        let session = session.requiring(database: edited.tables.first?.catalog)
        let planned = try plannedStatements(dialect: session.dialect)
        let sqls = planned.map(\.sql)
        guard !sqls.isEmpty else { return 0 }
        let approval = try await QueryService.authorization(for: sqls, on: session, given: authorization)
        let copied = Set(planned.flatMap(\.changes).compactMap { change -> TableRef? in
            if case .rebuildTable(let table, _) = change { table } else { nil }
        })
        let isSQLite = driver == .sqlite
        let canBreakOthers = driver == .libsql && planned.flatMap(\.changes).contains(where: SQLiteSchemaChangeEmitter.canBreakOthers)
        let check: @Sendable () async throws -> Void = { [original] in
            for table in original.tables {
                let current = try await TableDesign.load(table.ref, from: session.introspector)
                guard current.hasSameDefinition(as: table) else { throw TableChangedError(table: table.ref) }
                // A copy is made from the texts of the table, its indexes and
                // its triggers, so all of them have to be the same.
                guard !copied.contains(table.plainRef) || current.rebuildSource == table.rebuildSource else {
                    throw TableChangedError(table: table.ref)
                }
            }
            if canBreakOthers { try await expectOthersAreChecked(on: session) }
            if isSQLite { try await Self.refuseNulls(for: planned, on: session) }
        }
        if !copied.isEmpty {
            return try await SQLiteRebuildRun(session: session, planned: planned, approval: approval, check: check, onStep: onStep).run()
        }
        let turnsOffLegacyAlter = planned.contains { $0.sql == SQLiteSchemaChangeEmitter.checksOthers }
        let wasLegacyAlter = turnsOffLegacyAlter ? await legacyAlter(on: session) == true : false
        do {
            let count = try await TransactionScope.run(sqls, on: session, changesSchema: true, authorization: approval, check: check)
            if wasLegacyAlter { await restoreLegacyAlter(on: session) }
            return count
        } catch {
            if wasLegacyAlter { await restoreLegacyAlter(on: session) }
            guard var partial = error as? PartialApplyError else { throw error }
            partial.restoring = (try? restoring(planned, applied: partial.applied.count, dialect: session.dialect)) ?? []
            throw partial
        }
    }

    // MARK: SQLite

    /// Whether the setting that `SQLiteSchemaChangeEmitter.checksOthers`
    /// turns off is on. A rollback does not bring it back (observed with
    /// SQLite 3.54.0). Nil when there is no answer.
    private func legacyAlter(on session: Session) async -> Bool? {
        switch try? await rows("PRAGMA legacy_alter_table", on: session).first?.first {
        case .int(let value): value != 0
        default: nil
        }
    }

    private func restoreLegacyAlter(on session: Session) async {
        // In a task of its own: a cancelled run has to put it back too.
        await Task { _ = try? await rows("PRAGMA legacy_alter_table = ON", on: session) }.value
    }

    /// A libSQL server names the view or trigger that a change of a column
    /// would break, unless it was built with the setting on. Only the server
    /// can say which do use the column, so there the change is not sent while
    /// it has any.
    private func expectOthersAreChecked(on session: Session) async throws {
        guard await legacyAlter(on: session) != false else { return }
        let others = try await rows(
            "SELECT type || ' ' || name FROM sqlite_schema WHERE type IN ('view', 'trigger') ORDER BY type DESC, name", on: session
        )
        let objects = others.compactMap { $0.first?.displayString }
        guard objects.isEmpty else { throw UncheckedObjectsError(objects: objects) }
    }

    private func rows(_ sql: String, on session: Session) async throws -> [[BerryValue]] {
        var rows: [[BerryValue]] = []
        for try await event in session.connection.execute(sql) {
            if case .rows(let batch) = event { rows += batch }
        }
        return rows
    }
}
