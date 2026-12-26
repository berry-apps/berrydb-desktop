import BerryDriverKit
import Foundation
import os

/// The changes between tables and their edited designs, new tables among
/// them, as the statements the designer shows and runs. `DesignEditDiff`
/// finds the changes and the driver's `SchemaChangeEmitter` writes them.
public struct TableAlteration: Sendable {
    public let original: SchemaDesign
    public let edited: SchemaDesign
    public let driver: DriverID
    /// Whether the statements are written so that others can go on using the
    /// tables, where `OnlineSchemaChange` has a form for it.
    public var isOnline = false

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

    /// The database that all tables are in. A design that only removes tables
    /// has none but the original ones to say it.
    public var database: String? { (edited.tables.first ?? original.tables.first)?.catalog }

    public var plan: SchemaChangePlan {
        DesignEditDiff.plan(original: original, edited: edited, driver: driver)
    }

    /// The statements of the plan's changes. Blocked edits are not among
    /// them, so a caller shows those next to the statements.
    public func plannedStatements(dialect: any SQLDialect) throws -> [PlannedStatement] {
        let statements = try driver.schemaChangeEmitter?.statements(for: plan, dialect: dialect) ?? []
        guard isOnline, let online = OnlineSchemaChange(driver) else { return statements }
        let names = (original.tables + edited.tables).flatMap { table -> [String] in
            table.foreignKeys.compactMap(\.constraintName) + (table.checks ?? []).compactMap(\.name) + table.indexes.map(\.name)
        }
        return online.rewritten(statements, names: Set(names), dialect: dialect)
    }

    public func statements(dialect: any SQLDialect) throws -> [String] {
        try plannedStatements(dialect: dialect).map(\.sql)
    }

    /// The statements that add again the keys, checks and indexes which the
    /// first `applied` statements dropped for a later one to add in another
    /// form, by the names tables and columns have by then.
    private func restoring(_ planned: [PlannedStatement], applied: Int, dialect: any SQLDialect) throws -> [String] {
        func label(_ change: SchemaChange) -> String? {
            // Two tables can have an index or a check of the same name.
            let table = change.table.name
            return switch change {
            case .addForeignKey(_, let key): key.constraintName.map { "key \($0)" }
            case .createIndex(_, let index): "index \(table) \(index.name)"
            case .addKey(_, let key): key.name.map { "index \(table) \($0)" }
            case .addCheck(_, let check): check.name.map { "check \(table) \($0)" }
            default: nil
            }
        }
        let done = planned.prefix(applied).map(\.changes)
        let missing = Set(planned.dropFirst(applied).flatMap(\.changes).compactMap(label))
        var lost: [SchemaChange] = []
        for (place, changes) in done.enumerated() {
            for change in changes {
                switch change {
                case .dropForeignKey, .dropIndex, .dropKey, .dropCheck: break
                default: continue
                }
                var added = change.inverse
                for later in done.dropFirst(place + 1) { added = added.renamed(by: later) }
                if let name = label(added), missing.contains(name) { lost.append(added) }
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
    /// its statements before it runs, and those of the gentler form.
    ///
    /// `namesFailure` as in `TransactionScope.run`. The copy of a table is one
    /// transaction and throws a failure before its COMMIT as it came.
    @discardableResult
    public func apply(
        on session: Session, authorization: WriteAuthorization? = nil, namesFailure: Bool = false,
        onStep: (@Sendable (Int) async -> Void)? = nil
    ) async throws -> Int {
        let blocked = plan.blocked
        guard blocked.isEmpty else { throw BlockedEditsError(edits: blocked) }
        let session = session.requiring(database: database)
        let planned = try plannedStatements(dialect: session.dialect)
        let sqls = planned.map(\.sql)
        guard !sqls.isEmpty else { return 0 }
        if planned.first?.online?.isSetting == true, let online = OnlineSchemaChange(driver) {
            return try await applyOnline(
                planned, online, on: session, authorization: authorization, namesFailure: namesFailure, onStep: onStep
            )
        }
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
            if isSQLite { try await refuseRowsInTheWay(of: planned, on: session) }
        }
        if !copied.isEmpty {
            let run = SQLiteRebuildRun(
                session: session, planned: planned, approval: approval, check: check, onStep: onStep, namesFailure: namesFailure
            )
            return try await run.run()
        }
        let turnsOffLegacyAlter = planned.contains { $0.sql == SQLiteSchemaChangeEmitter.checksOthers }
        let runAll: @Sendable () async throws -> Int = {
            try await TransactionScope.run(
                sqls, on: session, changesSchema: true, authorization: approval, namesFailure: namesFailure, check: check
            )
        }
        do {
            return try await turnsOffLegacyAlter ? keepingLegacyAlter(on: session, runAll) : runAll()
        } catch {
            guard var partial = error as? PartialApplyError else { throw error }
            partial.restoring = (try? restoring(planned, applied: partial.applied.count, dialect: session.dialect)) ?? []
            throw partial
        }
    }

    // MARK: While others use the tables

    /// The limits on waiting are none of the statements that count: they
    /// change nothing that could stay applied.
    private func applyOnline(
        _ planned: [PlannedStatement], _ online: OnlineSchemaChange, on session: Session, authorization: WriteAuthorization?,
        namesFailure: Bool, onStep: (@Sendable (Int) async -> Void)?
    ) async throws -> Int {
        let approval = try await QueryService.authorization(for: planned.map(\.sql), on: session, given: authorization)
        let places = planned.indices.filter { planned[$0].online?.isSetting != true }
        let steps = places.map { planned[$0] }
        let standsAlone = steps.contains { $0.online?.standsAlone == true }
        // Nothing else may use the connection while its limit differs.
        return try await session.alone(for: .schemaChange) { () async throws -> Int in
            let before = OSAllocatedUnfairLock<String?>(initialState: nil)
            let begun = OSAllocatedUnfairLock<Int?>(initialState: nil)
            let check: @Sendable () async throws -> Void = { [original] in
                for table in original.tables {
                    let current = try await TableDesign.load(table.ref, from: session.introspector)
                    guard current.hasSameDefinition(as: table) else { throw TableChangedError(table: table.ref) }
                }
                if online == .postgres, standsAlone { try await refuseBrokenRules(of: steps, on: session) }
                // Not known, it could not be put back.
                guard let value = try await rows(online.waitQuery, on: session).first?.first?.displayString else {
                    try Task.checkCancellation()
                    throw DriverError.notConnected
                }
                before.withLock { $0 = value }
            }
            let beforeEach: @Sendable (Int) async throws -> Void = { step in
                let place = places[step]
                // While the limit is set, the step before has ended and this
                // one was not sent, so a failure leaves nothing to explain.
                begun.withLock { $0 = nil }
                if place > 0, planned[place - 1].online?.isSetting == true {
                    _ = try await rows(planned[place - 1].sql, on: session)
                    try Task.checkCancellation()
                }
                begun.withLock { $0 = step }
                await onStep?(place)
            }
            func restoreWait() async {
                // A limit of the transaction alone is over with it, unless
                // the user opened it and goes on.
                let isLocal = online == .postgres && !standsAlone
                if isLocal, await session.serverTransactionState() != .open { return }
                guard let value = before.withLock({ $0 }) else { return }
                let sql = online.restoringWait(value, isLocal: isLocal, dialect: session.dialect)
                // In a task of its own: a cancelled run has to put it back too.
                await Task { _ = try? await rows(sql, on: session) }.value
            }
            do {
                let count = try await TransactionScope.run(
                    steps.map(\.sql), on: session, changesSchema: true, standsAlone: standsAlone, authorization: approval,
                    namesFailure: namesFailure, check: check, beforeEach: beforeEach
                )
                await restoreWait()
                return count
            } catch {
                await restoreWait()
                guard let failed = begun.withLock({ $0 }) else { throw error }
                throw await explained(error, at: failed, of: steps, on: session)
            }
        }
    }

    /// Looks for a row that breaks a new check or foreign key, which would
    /// stay behind unchecked. A look that takes too long or fails keeps
    /// nothing from being made: the server checks the rows itself afterwards.
    private func refuseBrokenRules(of steps: [PlannedStatement], on session: Session) async throws {
        for requirement in OnlineSchemaChange.rules(of: steps, dialect: session.dialect) {
            guard let query = requirement.queries?.first else { continue }
            // The condition can call a function that writes.
            _ = try await rows("BEGIN READ ONLY", on: session)
            var found = false
            do {
                _ = try await rows("SET LOCAL statement_timeout = '\(OnlineSchemaChange.lookTime)s'", on: session)
                found = try await !rows(query, on: session).isEmpty
            } catch {}
            await Task { _ = try? await rows("ROLLBACK", on: session) }.value
            try Task.checkCancellation()
            if found { throw RowsInTheWayError(requirement: requirement) }
        }
    }

    /// `cause` with what the step at `position` left behind. A stop or a lost
    /// connection does not tell whether the statement had done its work, so
    /// the server is asked for what it has now.
    private func explained(_ cause: any Error, at position: Int, of steps: [PlannedStatement], on session: Session) async -> any Error {
        let step = steps[position]
        let dialect = session.dialect
        let failure = cause.ofStatement
        func left(_ remains: UnfinishedChangeError.Remains, removal: String?) -> any Error {
            UnfinishedChangeError(remains: remains, removal: removal, cause: cause)
        }
        /// For a step that did what it was to do.
        func completed() -> any Error {
            guard failure.isCancellation else { return cause }
            return left(.completedStep(done: position + 1, total: steps.count), removal: nil)
        }
        switch step.online {
        case .concurrentIndex(let index):
            // One that never left the app made nothing, so an index of that
            // name is not from this run.
            if case .notSent? = failure as? DriverError { return cause }
            // Another session has made or is making one of that name
            // (duplicate_table, https://www.postgresql.org/docs/current/errcodes-appendix.html).
            if case DriverError.queryFailed(_, _, let fields?) = failure, fields.code == "42P07" { return cause }
            let name = dialect.qualifiedName(of: index)
            let removal = "DROP INDEX CONCURRENTLY \(name)"
            // Of this table: another one in the schema can have an index of
            // the name, and it says nothing about a build that was stopped
            // before the server refused it.
            let table = step.changes.first.map { dialect.qualifiedName(of: $0.table) } ?? ""
            let sql = "SELECT i.indisvalid FROM pg_catalog.pg_index i JOIN pg_catalog.pg_class c ON c.oid = i.indexrelid "
                + "WHERE i.indrelid = to_regclass(\(dialect.stringLiteral(table))) AND c.relname = \(dialect.stringLiteral(index.name))"
            guard let found = await Task(operation: { try? await rows(sql, on: session) }).value else {
                return left(.possibleIndex(index.name), removal: removal)
            }
            if found.first?.first == .bool(false) { return left(.invalidIndex(index.name), removal: removal) }
            // A statement that ended before the build began leaves nothing.
            let isBuild = if case .createIndex? = step.changes.first { true } else { false }
            return found.isEmpty == isBuild ? cause : completed()
        case .unvalidated, .validation:
            guard let change = step.changes.first, let name = Self.constraintName(of: change) else { return cause }
            let isNew = step.online == .unvalidated
            // The server refused it, so it was not added.
            if isNew, !session.mayHaveApplied(failure) { return cause }
            let table = dialect.qualifiedName(of: change.table)
            let removal = "ALTER TABLE \(table) DROP CONSTRAINT \(dialect.quoteIdentifier(name))"
            let sql = "SELECT convalidated FROM pg_catalog.pg_constraint WHERE conrelid = to_regclass(\(dialect.stringLiteral(table))) "
                + "AND conname = \(dialect.stringLiteral(name))"
            guard let found = await Task(operation: { try? await rows(sql, on: session) }).value else {
                return left(.possibleConstraint(name), removal: removal)
            }
            if found.first?.first == .bool(false) { return left(.uncheckedConstraint(name), removal: removal) }
            return isNew || found.isEmpty ? cause : completed()
        case .lockLimit, .noLockLimit, .onlineOrRefused, nil:
            return cause
        }
    }

    private static func constraintName(of change: SchemaChange) -> String? {
        switch change {
        case .addForeignKey(_, let key): key.constraintName
        case .addCheck(_, let check): check.name
        default: nil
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

    /// Reads the setting, runs `body` and puts the setting back in one turn on
    /// the connection. Another alteration that read it in between would take
    /// OFF for what it has to leave behind.
    private func keepingLegacyAlter(on session: Session, _ body: @Sendable () async throws -> Int) async throws -> Int {
        try await session.alone(for: .schemaChange) {
            let wasOn = await legacyAlter(on: session) == true
            do {
                let count = try await body()
                if wasOn { await restoreLegacyAlter(on: session) }
                return count
            } catch {
                if wasOn { await restoreLegacyAlter(on: session) }
                throw error
            }
        }
    }

    private func restoreLegacyAlter(on session: Session) async {
        // In a task of its own: a cancelled run has to put it back too.
        await Task { _ = try? await rows("PRAGMA legacy_alter_table = ON", on: session) }.value
    }

    /// SQLite names the column of the copy in its own error, or none at all
    /// for a column changed in place, and says nothing where it numbers or
    /// converts a key. So the rows are asked first.
    private func refuseRowsInTheWay(of planned: [PlannedStatement], on session: Session) async throws {
        let server = SchemaServer(driver: .sqlite, version: nil)
        for requirement in server.requirements(of: planned, dialect: session.dialect).flatMap({ $0 }) {
            guard let query = requirement.queries?.first else { continue }
            switch requirement.rule {
            case .noNull(let column):
                guard try await !rows(query, on: session).isEmpty else { continue }
                throw TableRebuildError.nullValues(column: column, table: requirement.table.name)
            case .sameKey:
                guard try await !rows(query, on: session).isEmpty else { continue }
                throw RowsInTheWayError(requirement: requirement)
            // SQLite refuses these itself, or the run compares them.
            case .noRows, .unique, .reference, .check: continue
            }
        }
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
        for try await event in try session.connectionOfTurn().execute(sql) {
            if case .rows(let batch) = event { rows += batch }
        }
        return rows
    }
}
