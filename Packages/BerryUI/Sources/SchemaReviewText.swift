import BerryCore
import BerryDriverKit
import Foundation

/// The words of `SchemaReviewDetails`. `bundle` holds the translations; tests
/// pass a single language's.
enum SchemaReviewText {
    // MARK: Beside a statement

    /// Filled for what the manual of the engine says, hollow when the server
    /// is newer than that manual, and dashed where a part of it is not known.
    /// - Parameter others: the tables that others wait for besides `table`.
    static func note(
        of cost: StatementCost, on table: String, and others: [WaitingTable] = [], isOlderRule: Bool = false, bundle: Bundle = berryModuleBundle
    ) -> SchemaNote {
        var sentences = [blocked(cost.blocked, on: table, bundle)]
        if cost.blocked != nil {
            sentences += others.map { other -> String in
                let name = other.table.name
                // An earlier statement can hold `table` with a stricter lock.
                guard other.blocked == cost.blocked else { return blocked(other.blocked, on: name, bundle) }
                return String(localized: "The same goes for \"\(name)\", which the key refers to.", bundle: bundle)
            }
        }
        sentences.append(work(cost.work, bundle))
        var mark = EvidenceMark.measured
        if isOlderRule { mark = .estimated }
        if cost.blocked == nil || cost.work == nil { mark = .notChecked }
        return SchemaNote(mark: mark, text: sentences.joined(separator: " "))
    }

    private static func blocked(_ blocked: StatementCost.Blocked?, on table: String, _ bundle: Bundle) -> String {
        switch blocked {
        case .nothing: String(localized: "Others can read and change \"\(table)\" while this runs.", bundle: bundle)
        case .writes: String(localized: "Blocks writes: others can read \"\(table)\" while this runs, but not change it.", bundle: bundle)
        case .everything: String(localized: "Blocks reads and writes: nobody else can use \"\(table)\" while this runs.", bundle: bundle)
        case nil: String(localized: "Whether others have to wait for \"\(table)\" is not known for this server.", bundle: bundle)
        }
    }

    private static func work(_ work: StatementCost.Work?, _ bundle: Bundle) -> String {
        switch work {
        case .definition: String(localized: "Only the definition changes, so the number of rows doesn't matter.", bundle: bundle)
        case .readsRows: String(localized: "The server reads every row, so it takes longer the larger the table is.", bundle: bundle)
        case .writesRows: String(localized: "The server writes every row again, so it takes longer the larger the table is.", bundle: bundle)
        case nil: String(localized: "Whether the server goes through every row is not known.", bundle: bundle)
        }
    }

    static func note(of requirement: RowRequirement, result: RowCheckResult?, bundle: Bundle = berryModuleBundle) -> SchemaNote {
        let table = requirement.table.name
        let rule: String = switch requirement.rule {
        case .noRows(let column):
            String(localized: "Can fail on existing rows: column \"\(column)\" takes no NULL and has no default, so \"\(table)\" must be empty.", bundle: bundle)
        case .noNull(let column):
            String(localized: "Can fail on existing rows: \"\(column)\" in \"\(table)\" must not hold NULL.", bundle: bundle)
        case .unique(let columns):
            String(localized: "Can fail on existing rows: no two rows of \"\(table)\" may have the same \(columns.joined(separator: ", ")).", bundle: bundle)
        case .reference(let columns, let parent):
            String(localized: "Can fail on existing rows: each \(columns.joined(separator: ", ")) in \"\(table)\" must be in \"\(parent)\".", bundle: bundle)
        case .check(let condition):
            String(localized: "Can fail on existing rows: no row of \"\(table)\" may break the check \(condition).", bundle: bundle)
        case .sameKey(let column, isRowNumber: true):
            String(localized: "Can fail on existing rows: each \"\(column)\" in \"\(table)\" must be a whole number, or text that reads the same as one. 8 is one, 007 and 1.5 are not.", bundle: bundle)
        case .sameKey(let column, isRowNumber: false):
            String(localized: "Can fail on existing rows: no \"\(column)\" in \"\(table)\" may become another value with the new type, as 007 becomes 7.", bundle: bundle)
        }
        guard let result else { return SchemaNote(mark: .notChecked, text: rule) }
        let query = result == .noneFound ? nil : requirement.queries?.list
        return SchemaNote(mark: mark(of: result), text: rule + " " + text(of: result, bundle), query: query)
    }

    private static func mark(of result: RowCheckResult) -> EvidenceMark {
        switch result {
        case .found, .noneFound: .measured
        case .notChecked: .notChecked
        }
    }

    private static func text(of result: RowCheckResult, _ bundle: Bundle) -> String {
        switch result {
        case .found: String(localized: "There are rows in the way.", bundle: bundle)
        case .noneFound: String(localized: "No row is in the way.", bundle: bundle)
        case .notChecked(.openTransaction):
            String(localized: "Not checked: a transaction is open, and the connection for checks cannot see rows that are not committed. Commit it or roll it back first.", bundle: bundle)
        case .notChecked(.noReadOnlyConnection):
            String(localized: "Not checked, because this database has no read-only connection here.", bundle: bundle)
        case .notChecked(.tooManyRows):
            String(localized: "Not checked, because the table has too many rows to compare.", bundle: bundle)
        case .notChecked(.tookTooLong):
            String(localized: "Not checked, because the server took too long.", bundle: bundle)
        case .notChecked(.notYetThere):
            String(localized: "Not checked, because it depends on another change here.", bundle: bundle)
        case .notChecked(.failed(let message)):
            String(localized: "Not checked: \(message)", bundle: bundle)
        }
    }

    /// What no statement gives back once this one is committed. The objects
    /// that go with a column are named above the statements.
    static func losses(in statement: PlannedStatement, bundle: Bundle = berryModuleBundle) -> [SchemaNote] {
        var texts: [String] = []
        for case .dropTable(let table, _) in statement.changes {
            texts.append(String(localized: "Once it is committed, only a backup brings back the rows of \"\(table.name)\".", bundle: bundle))
        }
        for case .dropColumn(_, let column) in statement.changes {
            texts.append(String(localized: "Once it is committed, only a backup brings back the values of \"\(column.name)\".", bundle: bundle))
        }
        let uses = statement.risks.compactMap { risk -> RemovedColumnUses? in
            if case .columnUsed(let found) = risk { found } else { nil }
        }
        let gone = uses.flatMap { $0.dependents ?? [] }.filter { $0.outcome == .removed && $0.isCertain }
        // An index on two removed columns is one index.
        let count = Set(gone.map { "\($0.kind.rawValue) \($0.name)" }).count
        if count > 0 {
            texts.append(String(localized: "Indexes, checks and other objects that go with it and have to be made again by hand: \(count).", bundle: bundle))
        }
        return texts.map { SchemaNote(mark: .measured, text: $0) }
    }

    /// What is done around a statement that belongs to the copy of a SQLite
    /// table.
    static func copying(in statement: PlannedStatement, bundle: Bundle = berryModuleBundle) -> [SchemaNote] {
        guard copiesTable([statement]) else { return [] }
        let sql = statement.sql
        var text: String?
        if sql.hasPrefix("PRAGMA foreign_key_check") {
            text = String(localized: "If a row would lose the row it refers to, everything is undone.", bundle: bundle)
        } else if sql.hasPrefix("PRAGMA ") {
            text = String(localized: "Only for this change. The setting is put back afterwards, also when the change fails.", bundle: bundle)
        } else if isCopy(statement) {
            text = String(localized: "If the copy doesn't have the same number of rows, everything is undone.", bundle: bundle)
        }
        return text.map { [SchemaNote(mark: .measured, text: $0)] } ?? []
    }

    // MARK: While others use the tables

    static func label(of change: OnlineSchemaChange, bundle: Bundle = berryModuleBundle) -> String {
        switch change {
        case .postgres: String(localized: "Avoid blocking other sessions", bundle: bundle)
        case .mysql: String(localized: "Refuse if it would block writes", bundle: bundle)
        case .sqlServer: String(localized: "Use online operations", bundle: bundle)
        }
    }

    static func explanation(of change: OnlineSchemaChange, bundle: Bundle = berryModuleBundle) -> String {
        let form: String = switch change {
        case .postgres:
            String(localized: "Uses the gentler form of a statement where PostgreSQL has one. The others still block, as noted beside them.", bundle: bundle)
        case .mysql:
            String(localized: "The server does the work while others write, or stops with an error.", bundle: bundle)
        case .sqlServer:
            String(localized: "Changes indexes, keys and column types online or stops with an error; not every edition can do it. The other statements still block, and every lock is kept until the last statement has run.", bundle: bundle)
        }
        let limit = String(localized: "Gives up after waiting \(OnlineSchemaChange.lockWait) seconds for a lock.", bundle: bundle)
        guard change == .postgres else { return form + " " + limit }
        return [form, limit, String(localized: "Only building and removing an index waits longer, because nobody waits for that.", bundle: bundle)]
            .joined(separator: " ")
    }

    /// For statements that cannot share a transaction.
    static func severalSteps(bundle: Bundle = berryModuleBundle) -> String {
        String(localized: "This form runs in several steps and is no longer all or nothing. If a step fails or you stop it, the ones before it stay applied, and an incomplete index can be left behind.", bundle: bundle)
    }

    static func online(
        _ statement: PlannedStatement, cost: StatementCost?, engine: KeptPlan.Engine?, bundle: Bundle = berryModuleBundle
    ) -> [SchemaNote] {
        guard let step = statement.online else { return [] }
        let processes = String(localized: "Processes", bundle: bundle)
        let text = switch step {
        case .lockLimit:
            String(localized: "Only for this change. The limit is put back afterwards, also when the change fails.", bundle: bundle)
        case .noLockLimit:
            String(localized: "The next statement may wait as long as it has to, because nobody waits for it.", bundle: bundle)
        case .concurrentIndex:
            String(localized: "Nobody waits for this statement. It waits itself, without a limit, for every transaction that was open before it. If it takes long, one of those is holding it up; \"\(processes)\" shows them. If you stop it, the index is left incomplete and has to be removed.", bundle: bundle)
        case .unvalidated:
            String(localized: "Holds for new and changed rows at once. The rows that are there are checked in the next statement.", bundle: bundle)
        case .validation:
            String(localized: "Rows that break it are looked for before the first statement, for up to \(OnlineSchemaChange.lookTime) seconds. If there is one, nothing is changed. If the look takes longer or such a row is written meanwhile, the constraint can stay and hold only for new and changed rows.", bundle: bundle)
        case .onlineOrRefused: onlineOrRefused(statement, cost, engine, bundle)
        }
        return [SchemaNote(mark: .measured, text: text)]
    }

    /// MySQL and MariaDB refuse LOCK=NONE where others have to wait. SQL
    /// Server runs an online statement also when others wait already, for the
    /// lock of a statement before it in the same transaction (message 1970 in
    /// https://learn.microsoft.com/en-us/sql/relational-databases/errors-events/database-engine-events-and-errors-1000-to-1999).
    /// On a system-versioned table it ignores ONLINE for a column
    /// (https://learn.microsoft.com/en-us/sql/t-sql/statements/alter-table-transact-sql).
    private static func onlineOrRefused(
        _ statement: PlannedStatement, _ cost: StatementCost?, _ engine: KeptPlan.Engine?, _ bundle: Bundle
    ) -> String {
        let isBlocking = (cost?.blocked ?? .nothing) >= .writes
        if engine == .sqlserver {
            if isBlocking {
                return String(localized: "Others wait until the end, because an earlier statement keeps its lock.", bundle: bundle)
            }
            let isColumn = if case .alterColumn? = statement.changes.first { true } else { false }
            let refusal = isColumn
                ? String(localized: "The server refuses this statement if it can't do it while others write. On a system-versioned table it runs all the same, and others have to wait.", bundle: bundle)
                : String(localized: "The server refuses this statement if it can't do it while others write.", bundle: bundle)
            guard let cost, cost.blocked == nil else { return refusal }
            return refusal + " " + String(localized: "If an earlier statement keeps its lock, others wait until the end all the same.", bundle: bundle)
        } else if isBlocking {
            return String(localized: "The server refuses this statement, because others would have to wait. Switch the option off to run it.", bundle: bundle)
        }
        return String(localized: "The server refuses this statement if it can't do it while others write.", bundle: bundle)
    }

    /// Points at the option after a failure that can come from it. Nil for
    /// any other.
    /// - Parameter position: of the statement that ran last.
    static func hint(
        after error: any Error, at position: Int?, of statements: [PlannedStatement], driver: DriverID, bundle: Bundle = berryModuleBundle
    ) -> String? {
        guard let position, statements.indices.contains(position), let change = OnlineSchemaChange(driver),
              change.canBeRefusal(error, of: statements[position]) else { return nil }
        let option = label(of: change, bundle: bundle)
        return String(localized: "If the server can't run this statement that way, switch \"\(option)\" off in the review. It then runs in its usual form.", bundle: bundle)
    }

    static func copiesTable(_ statements: [PlannedStatement]) -> Bool {
        statements.contains { $0.changes.contains { if case .rebuildTable = $0 { true } else { false } } }
    }

    private static func isCopy(_ statement: PlannedStatement) -> Bool {
        copiesTable([statement]) && statement.sql.hasPrefix("INSERT OR ABORT")
    }

    /// Whether a run has a step that others write past: it can take as long
    /// as somebody else's transaction, or reads every row to check a
    /// constraint.
    static func runsBesideWrites(_ statements: [PlannedStatement]) -> Bool {
        statements.contains { $0.online?.standsAlone == true }
    }

    private static func isWaiting(_ statement: PlannedStatement) -> Bool {
        if case .concurrentIndex? = statement.online { true } else { false }
    }

    /// What Stop does to a run.
    static func stopping(_ statements: [PlannedStatement], bundle: Bundle = berryModuleBundle) -> String {
        copiesTable(statements)
            ? String(localized: "Undoes what has run and leaves the table as it was.", bundle: bundle)
            : String(localized: "Stops the statement that runs. The ones before it stay applied, and an incomplete index or a constraint that was not checked against all rows can be left behind.", bundle: bundle)
    }

    /// Beside the error once a run has left something behind, and also when
    /// the connection was lost and nobody could look whether it has.
    static func cannotRunAgain(bundle: Bundle = berryModuleBundle) -> String {
        String(localized: "Some of these statements are in the database, or may be, so they can't run again. Close the designer and open the table again to make the remaining changes.", bundle: bundle)
    }

    /// The number of a statement among those that change something, which is
    /// how a failure counts them too. Nil for a limit on waiting.
    static func number(of position: Int, in statements: [PlannedStatement]) -> Int? {
        guard statements.indices.contains(position), !isLimit(statements[position]) else { return nil }
        return count(statements.prefix(position + 1))
    }

    static func count(_ statements: some Sequence<PlannedStatement>) -> Int { statements.filter { !isLimit($0) }.count }

    private static func isLimit(_ statement: PlannedStatement) -> Bool { statement.online?.isSetting == true }

    /// How far a run is that can be stopped.
    static func step(_ position: Int, of statements: [PlannedStatement], bundle: Bundle = berryModuleBundle) -> String {
        let current = number(of: position, in: statements) ?? position + 1
        let text = String(localized: "Step \(current) of \(count(statements))", bundle: bundle)
        guard statements.indices.contains(position) else { return text }
        if isCopy(statements[position]) { return text + " · " + String(localized: "Copying the rows…", bundle: bundle) }
        guard isWaiting(statements[position]) else { return text }
        return text + " · " + String(localized: "Waits for older transactions, if there are any", bundle: bundle)
    }

    /// The names that stop working with the statement.
    static func oldNames(in statement: PlannedStatement, bundle: Bundle = berryModuleBundle) -> [SchemaNote] {
        guard !statement.sql.hasPrefix("PRAGMA ") else { return [] }
        return statement.changes.compactMap { change -> String? in
            switch change {
            case .renameTable(let table, let name):
                String(localized: "Breaks code that uses the old name: table \"\(table.name)\" becomes \"\(name)\".", bundle: bundle)
            case .renameColumn(let table, let from, let to):
                renamed(from, to: to, in: table, bundle)
            case .alterColumn(let table, let old, let new) where old.name != new.name:
                renamed(old.name, to: new.name, in: table, bundle)
            case .dropColumn(let table, let column):
                String(localized: "Breaks code that uses column \"\(column.name)\" of \"\(table.name)\".", bundle: bundle)
            default: nil
            }
        }.map { SchemaNote(mark: .measured, text: $0) }
    }

    private static func renamed(_ from: String, to: String, in table: TableRef, _ bundle: Bundle) -> String {
        String(localized: "Breaks code that uses the old name: column \"\(from)\" of \"\(table.name)\" becomes \"\(to)\".", bundle: bundle)
    }

    // MARK: About the tables

    /// What the server said about each table, and whether the statements can
    /// be undone. No server and no manual tells how long a change will take,
    /// so that is said too.
    static func facts(
        _ facts: SchemaFacts, of tables: [TableRef], on server: SchemaServer, ddl: TransactionDialect.DDLBehavior,
        copiesTable: Bool = false, bundle: Bundle = berryModuleBundle
    ) -> [SchemaNote] {
        let engine = server.engine
        var notes: [SchemaNote] = []
        for table in tables {
            let read = facts.tables[table] ?? SchemaFacts.Table()
            notes.append(size(read, of: table.name, bundle))
            // SQLite cannot say who holds a file.
            if engine != .sqlite { notes.append(use(read.use, of: table.name, bundle)) }
        }
        if engine != .sqlite {
            if let replicas = facts.replicas {
                if replicas > 0 {
                    notes.append(SchemaNote(
                        mark: .measured, text: String(localized: "Replicas of this server: \(replicas). They make the same change after it.", bundle: bundle)
                    ))
                }
            } else {
                notes.append(SchemaNote(mark: .notChecked, text: String(localized: "Whether this server has replicas was not read.", bundle: bundle)))
            }
        }
        if engine == .sqlite {
            notes.append(SchemaNote(mark: .measured, text: copiesTable
                ? String(localized: "The table is copied, and the copy takes its place.", bundle: bundle)
                : String(localized: "The table is changed where it is and not copied.", bundle: bundle)))
        }
        if let text = undone(ddl, bundle) { notes.append(SchemaNote(mark: .measured, text: text)) }
        notes.append(SchemaNote(
            mark: .notChecked, text: String(localized: "How long the statements will take is not known before they run.", bundle: bundle)
        ))
        if server.isNewerThanRules, let version = server.newestKnown {
            notes.append(SchemaNote(
                mark: .estimated,
                text: String(localized: "This server is newer than the manual that the notes on waiting come from (version \(version)).", bundle: bundle)
            ))
        }
        return notes
    }

    private static func size(_ table: SchemaFacts.Table, of name: String, _ bundle: Bundle) -> SchemaNote {
        var parts: [String] = []
        if let rows = table.rows {
            let count = rows.formatted()
            parts.append(table.isCounted
                ? String(localized: "Rows: \(count)", bundle: bundle) : String(localized: "Rows: about \(count)", bundle: bundle))
        }
        if let bytes = table.bytes {
            let size = ByteCountFormatter.string(fromByteCount: bytes, countStyle: .binary)
            parts.append(String(localized: "Size: \(size)", bundle: bundle))
        }
        guard !parts.isEmpty else {
            return SchemaNote(mark: .notChecked, text: String(localized: "The size of \"\(name)\" was not read.", bundle: bundle))
        }
        return SchemaNote(mark: table.isCounted ? .measured : .estimated, text: ([name] + parts).joined(separator: " · "))
    }

    private static func use(_ use: SchemaFacts.Use?, of name: String, _ bundle: Bundle) -> SchemaNote {
        guard let use else {
            return SchemaNote(
                mark: .notChecked, text: String(localized: "Whether open transactions hold \"\(name)\" was not read.", bundle: bundle)
            )
        }
        guard use.sessions > 0 else {
            return SchemaNote(
                mark: .measured, text: String(localized: "No other session holds \"\(name)\" in a transaction right now.", bundle: bundle)
            )
        }
        var text = String(localized: "Other sessions that hold \"\(name)\" in a transaction right now: \(use.sessions).", bundle: bundle)
        if let oldest = use.oldest {
            text += " " + String(localized: "The oldest has been open for \(ProcessListText.age(oldest)).", bundle: bundle)
        }
        text += " " + String(localized: "The change waits for them, and later statements wait behind it.", bundle: bundle)
        return SchemaNote(mark: .measured, text: text)
    }

    private static func undone(_ ddl: TransactionDialect.DDLBehavior, _ bundle: Bundle) -> String? {
        switch ddl {
        case .transactional: String(localized: "If a statement fails, all of them are undone.", bundle: bundle)
        case .implicitCommit: String(localized: "Each statement is permanent as soon as it has run. None can be rolled back.", bundle: bundle)
        case .notApplicable: nil
        }
    }

    // MARK: What this touches

    /// How many queries and names are listed before the rest is counted.
    static let listedQueries = 5
    static let listedNames = 20

    /// For the head of the sheet, since the list is below the statements.
    static func summary(of reach: SchemaReach, bundle: Bundle = berryModuleBundle) -> String {
        var parts: [String] = []
        if reach.isSchemaRead {
            parts.append(String(localized: "Views: \(reach.views.count)", bundle: bundle))
            parts.append(String(localized: "Tables: \(reach.tables.count)", bundle: bundle))
        }
        if let routines = reach.routines {
            let found = routines.found, notKnown = routines.notKnown
            if notKnown > 0 {
                parts.append(String(localized: "Functions, procedures and triggers: \(found), not known: \(notKnown)", bundle: bundle))
            } else if found > 0 || (routines.uncheckedTables.isEmpty && routines.listGaps.isEmpty) {
                parts.append(String(localized: "Functions, procedures and triggers: \(found)", bundle: bundle))
            }
        }
        if let queries = reach.queries { parts.append(String(localized: "Your queries: \(queries.count)", bundle: bundle)) }
        if parts.isEmpty { parts.append(String(localized: "Not checked", bundle: bundle)) }
        return String(localized: "What this touches", bundle: bundle) + ": " + parts.joined(separator: " · ")
    }

    /// The views and tables. The functions, procedures and triggers follow,
    /// since one that fails matters more than an old query.
    static func notes(of reach: SchemaReach, bundle: Bundle = berryModuleBundle) -> [SchemaNote] {
        var notes: [SchemaNote] = []
        func add(_ mark: EvidenceMark, _ text: String) { notes.append(SchemaNote(mark: mark, text: text)) }
        if reach.isSchemaRead {
            if reach.views.isEmpty {
                add(.estimated, String(localized: "No view names it.", bundle: bundle))
            } else {
                add(.estimated, String(localized: "Views that name it: \(names(reach.views, bundle))", bundle: bundle))
            }
            if reach.unreadViews > 0 {
                add(.notChecked, String(localized: "Views whose query was not read: \(reach.unreadViews)", bundle: bundle))
            }
            if reach.tables.isEmpty {
                add(.measured, String(localized: "No other table has a foreign key to it.", bundle: bundle))
            } else {
                add(.measured, String(localized: "Tables with a foreign key to it: \(names(reach.tables, bundle))", bundle: bundle))
            }
        } else {
            add(.notChecked, String(localized: "Views and foreign keys were not checked, because the schema has not been read yet.", bundle: bundle))
        }
        return notes
    }

    /// What was found in the logged queries. The view lists them below it.
    static func queries(in reach: SchemaReach, bundle: Bundle = berryModuleBundle) -> SchemaNote {
        switch reach.queries?.count {
        case nil:
            SchemaNote(mark: .notChecked, text: String(
                localized: "Your queries were not checked, because queries of this connection are not logged.", bundle: bundle
            ))
        case 0?:
            SchemaNote(mark: .estimated, text: String(
                localized: "None of your last \(DiagramText.checkedQueries) queries names it.", bundle: bundle
            ))
        case let count?: SchemaNote(mark: .estimated, text: String(localized: "Queries of yours that name it: \(count)", bundle: bundle))
        }
    }

    /// None says that nothing uses the changed names: what was not read, or is
    /// not known, has a line of its own.
    static func notes(of routines: RoutineReach, on driver: DriverID, bundle: Bundle = berryModuleBundle) -> [SchemaNote] {
        var notes: [SchemaNote] = []
        func add(_ mark: EvidenceMark, _ text: String) { notes.append(SchemaNote(mark: mark, text: text)) }
        func matches(_ basis: RoutineReach.Match.Basis) -> [RoutineReach.Match] { routines.matches.filter { $0.basis == basis } }
        let told = matches(.server), read = matches(.text), byView = matches(.view)
        if !routines.removed.isEmpty {
            add(.measured, String(localized: "Triggers that are removed with the table: \(names(routines.removed, bundle))", bundle: bundle))
        }
        if !told.isEmpty {
            add(.measured, String(localized: "Functions, procedures and triggers that use it, as the server says: \(names(told, bundle))", bundle: bundle))
        }
        if !read.isEmpty {
            add(.estimated, String(localized: "Functions, procedures and triggers whose text names it: \(names(read, bundle))", bundle: bundle))
        }
        if !byView.isEmpty {
            add(.estimated, String(localized: "Functions, procedures and triggers that use a view of it: \(names(byView, bundle))", bundle: bundle))
        }
        if !routines.namedAbove.isEmpty {
            add(routines.isNamedAboveCertain ? .measured : .estimated, String(
                localized: "Functions, procedures and triggers in the warnings above: \(routines.namedAbove.count)", bundle: bundle
            ))
        } else if routines.found == 0, routines.searched > 0 {
            add(.estimated, String(
                localized: "Found no function, procedure or trigger that names it, among the \(routines.searched) that were read.", bundle: bundle
            ))
        } else if routines.found == 0, routines.notKnown == 0 {
            add(.measured, RoutinesText.noneListed(driver, bundle: bundle) + ".")
        }
        if routines.withoutColumn > 0 {
            add(.notChecked, String(
                localized: "Functions, procedures and triggers that use the table, perhaps without what is changed: \(routines.withoutColumn)",
                bundle: bundle
            ))
        }
        if !routines.notReadInFull.isEmpty {
            add(.notChecked, String(localized: "Not read in full, so they can use it too: \(routines.notReadInFull.count)", bundle: bundle))
        }
        if let readAt = routines.readAt, let first = notes.first {
            let date = String(localized: "Last read on \(RoutinesText.date(readAt)).", bundle: bundle)
            notes[0] = SchemaNote(mark: first.mark, text: first.text + (first.text.hasSuffix(".") ? " " : " · ") + date)
        }
        if !routines.uncheckedTables.isEmpty {
            add(.notChecked, String(
                localized: "Tables whose functions, procedures and triggers were not checked: \(names(routines.uncheckedTables, bundle))", bundle: bundle
            ))
        }
        for line in RoutineWording.listGaps(routines.listGaps, on: driver) { add(.notChecked, line) }
        return notes
    }

    /// The last line. Nil for routines that are not known for any changed
    /// table.
    static func others(besides routines: RoutineReach?, bundle: Bundle = berryModuleBundle) -> SchemaNote {
        SchemaNote(mark: .notChecked, text: routines == nil
            ? String(localized: "Functions, procedures, triggers and other applications were not checked. They may use it too.", bundle: bundle)
            : String(localized: "Other applications were not checked and may use it too.", bundle: bundle))
    }

    private static func names(_ tables: [TableRef], _ bundle: Bundle) -> String {
        listed(tables, bundle) { table in table.database.map { "\($0).\(table.name)" } ?? table.name }
    }

    /// Two tables can each have a trigger of one name.
    private static func names(_ routines: [RoutineReach.Match], _ bundle: Bundle) -> String {
        listed(routines, bundle) { routine in
            var name = RoutinesText.name(of: routine.id)
            if let table = routine.id.table { name = String(localized: "\(name) on \(RoutinesText.name(of: table))", bundle: bundle) }
            if routine.isDisabled { name += " " + String(localized: "(off)", bundle: bundle) }
            return routine.isReadInFull ? name : String(localized: "\(name) (not read in full)", bundle: bundle)
        }
    }

    /// Names only those that are shown: a table can have thousands of users.
    private static func listed<Item>(_ all: [Item], _ bundle: Bundle, name: (Item) -> String) -> String {
        let named = all.prefix(listedNames).map(name), rest = all.count - named.count
        return named.joined(separator: ", ") + (rest > 0 ? " " + more(rest, bundle) : "")
    }

    static func more(_ count: Int, _ bundle: Bundle = berryModuleBundle) -> String {
        String(localized: "and \(count) others", bundle: bundle)
    }
}
