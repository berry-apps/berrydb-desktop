import BerryDriverKit
import BerryStore
import Foundation

private let graphModuleBundle: Bundle = resourceBundle(named: "BerryDB_BerryGraph.bundle") ?? .module

/// The words about findings, for the screen, the assistant and agents alike.
///
/// A sentence says no more than its evidence does. An index without a counted
/// use is not called unused, and no sentence says when a number will run out.
///
/// The table of a finding stands without its schema. Another table is named
/// with its schema where that is another one.
public enum FindingWords {
    public enum Language: Sendable {
        case ofTheApp
        /// For the assistant and agents, whatever the language of the Mac.
        case english
    }

    /// - Parameter timeZone: of the days in it.
    public static func title(_ finding: Finding, in language: Language = .ofTheApp, timeZone: TimeZone = .current) -> String {
        title(finding, spoken: Speech(language, timeZone: timeZone))
    }

    /// - Parameter timeZone: of the days in it.
    public static func explanation(_ finding: Finding, in language: Language = .ofTheApp, timeZone: TimeZone = .current) -> String {
        explanation(finding, spoken: Speech(language, timeZone: timeZone))
    }

    /// - Parameter shown: what `RelationshipWords` say beside it about the
    ///   relationship of the finding, of several the first. It is not said twice.
    /// - Returns: an empty text when nothing is left to say.
    package static func explanation(_ finding: Finding, in language: Language = .ofTheApp, beside shown: RelationshipCheck?) -> String {
        explanation(finding, spoken: Speech(language), beside: shown)
    }

    /// What only somebody who knows the work can answer.
    public static func question(_ check: Finding.Check, in language: Language = .ofTheApp) -> String {
        question(check, spoken: Speech(language))
    }

    /// One line for all that a check found.
    public static func heading(_ check: Finding.Check, count: Int, in language: Language = .ofTheApp) -> String {
        heading(check, count: count, spoken: Speech(language))
    }

    /// What a check looks for, for a list of checks that found nothing or did
    /// not run.
    public static func name(_ check: Finding.Check, in language: Language = .ofTheApp) -> String {
        name(check, spoken: Speech(language))
    }

    /// Why there is no number or no answer. `isPartial` is true for a count that
    /// ended early and still gave a number.
    ///
    /// What the server said is left out of `english`, since it can hold the path
    /// of a file.
    public static func reason(_ reason: Evidence.Reason, isPartial: Bool = false, in language: Language = .ofTheApp) -> String {
        Self.reason(reason, isPartial: isPartial, spoken: Speech(language))
    }

    /// Why the number of uses of an index says nothing.
    /// - Parameter reason: nil when it was not stored.
    public static func indexUseNotCounted(_ reason: Evidence.Reason?, in language: Language = .ofTheApp) -> String {
        indexUseNotCounted(reason, spoken: Speech(language))
    }

    /// What a check did not look at, and why.
    public static func notChecked(_ gap: FindingGap, in language: Language = .ofTheApp) -> String {
        notChecked(gap, spoken: Speech(language))
    }

    /// Why the server gave no statistics, in whole sentences. Empty without a
    /// reason.
    public static func why(_ failure: FindingsReport.StatisticsFailure, in language: Language = .ofTheApp) -> String {
        failure.reasons.map { whyNotRead($0, spoken: Speech(language)) }.joined(separator: " ")
    }

    /// How many checks looked, and what they did not get to see at all, so
    /// that no gap names it.
    ///
    /// - Parameter saysWhole: whether the number is said where every check
    ///   looked.
    public static func coverage(
        _ coverage: FindingsReport.Coverage, saysWhole: Bool = true, in language: Language = .ofTheApp
    ) -> [String] {
        let text = Speech(language), ran = coverage.ran.count
        let isWhole = ran + coverage.notAskedFor.count == Finding.Check.Known.allCases.count
        var lines = isWhole && !saysWhole ? [] : [text("\(ran) of \(coverage.possible) checks ran.")]
        if let schemas = coverage.schemas, !schemas.isEmpty { lines.append(text("Covers only these schemas: \(shown(schemas)).")) }
        if coverage.seesEverything == false {
            lines.append(text("This account may not see every table and view. What it does not see was not checked."))
        }
        if !coverage.pending.isEmpty {
            lines.append(text("Still being checked: \(coverage.pending.map { name($0, in: language) }.joined(separator: ", "))"))
        }
        return lines
    }

    /// The line above the checks that did not look, or not at every table.
    public static func unchecked(_ coverage: FindingsReport.Coverage, in language: Language = .ofTheApp) -> String {
        let text = Speech(language), partly = coverage.unchecked.count { coverage.ran.contains($0.check) }
        let none = coverage.unchecked.count - partly
        return [none > 0 ? text("Not checked: \(none).") : nil, partly > 0 ? text("Checked in part: \(partly).") : nil]
            .compactMap(\.self).joined(separator: " ")
    }

    /// The line above `FindingsReport.notForEngine`.
    public static func notForEngine(_ count: Int, in language: Language = .ofTheApp) -> String {
        let text = Speech(language)
        return count == 1
            ? text("1 other check does not apply to this kind of database.")
            : text("\(count) other checks do not apply to this kind of database.")
    }

    /// Where the sentences are looked up, and how numbers and dates are
    /// written in them.
    struct Speech {
        let bundle: Bundle
        let locale: Locale
        /// Whether they go to the assistant and agents.
        let isForAgents: Bool
        let timeZone: TimeZone

        init(_ language: Language, timeZone: TimeZone = .current) {
            switch language {
            case .ofTheApp: self.init(bundle: graphModuleBundle, locale: .current, isForAgents: false, timeZone: timeZone)
            case .english: self.init(folder: "en", locale: Locale(identifier: "en_GB"), isForAgents: true, timeZone: timeZone)
            }
        }

        /// The locale of `String(localized:)` only formats numbers, so a
        /// language is chosen by its folder.
        init(folder: String, locale: Locale, isForAgents: Bool = false, timeZone: TimeZone = .current) {
            let path = graphModuleBundle.path(forResource: folder, ofType: "lproj")
            self.init(
                bundle: path.flatMap(Bundle.init(path:)) ?? graphModuleBundle, locale: locale, isForAgents: isForAgents, timeZone: timeZone
            )
        }

        private init(bundle: Bundle, locale: Locale, isForAgents: Bool, timeZone: TimeZone) {
            self.bundle = bundle
            self.locale = locale
            self.isForAgents = isForAgents
            self.timeZone = timeZone
        }

        func callAsFunction(_ key: String.LocalizationValue) -> String { String(localized: key, bundle: bundle, locale: locale) }

        func number(_ number: Int64) -> String { number.formatted(.number.locale(locale)) }
        func number(_ number: Decimal) -> String { number.formatted(.number.locale(locale)) }

        func percent(_ percent: Int) -> String {
            (Double(percent) / 100).formatted(.percent.precision(.fractionLength(0)).locale(locale))
        }

        func day(_ date: Date) -> String {
            date.formatted(Date.FormatStyle(
                date: .abbreviated, time: .omitted, locale: locale, calendar: Calendar(identifier: .gregorian), timeZone: timeZone
            ))
        }

        func day(_ seconds: Int64) -> String { day(Date(timeIntervalSince1970: TimeInterval(seconds))) }
    }

    // MARK: Names

    /// A name of the database, without characters that turn the text around it.
    static func shown(_ name: String?) -> String { AnnotationText.shown(name ?? "") }

    private static func shown(_ names: [String]) -> String { firstNames(names.map { shown($0) }) }

    /// Another table in a sentence about `finding`.
    private static func shown(_ table: TableRef, beside finding: Finding) -> String { shown(table, from: finding.table.database) }

    /// A table in a sentence about one of `schema`.
    static func shown(_ table: TableRef, from schema: String?) -> String {
        guard let other = table.database, other != schema else { return shown(table.name) }
        return shown(other) + "." + shown(table.name)
    }

    private static func shown(_ column: String, of table: TableRef, beside finding: Finding) -> String {
        shown(table, beside: finding) + "." + shown(column)
    }

    // MARK: What was found

    static func title(_ finding: Finding, spoken text: Speech) -> String {
        let table = shown(finding.table.name), part = shown(finding.place.column), column = table + "." + part
        switch finding.detail {
        case .keyNearLimit:
            // The number that an answer keeps, so both say the same.
            return text("\(column) has used \(text.percent(finding.usedPercent ?? 0)) of its numbers")
        case .oldTransactionIDs(let age):
            return text("PostgreSQL may still have to clean up rows of \(table) that are \(text.number(age)) transactions old")
        case .constraintOff(let kind):
            return switch kind {
            case nil: text("The foreign key \(part) of \(table) is not enforced")
            case .check?: text("The check \(part) of \(table) is not enforced")
            case .primaryKey?, .unique?, .exclusion?: text("The constraint \(part) of \(table) is not enforced")
            }
        case .constraintUnchecked(let kind):
            return switch kind {
            case nil: text("The server has not checked every row of \(table) against the foreign key \(part)")
            case .check?: text("The server has not checked every row of \(table) against the check \(part)")
            case .primaryKey?, .unique?, .exclusion?: text("The server has not checked every row of \(table) against the constraint \(part)")
            }
        case .indexBroken:
            return text("The server cannot use index \(part) of \(table)")
        case .noPrimaryKey:
            return text("\(table) has no primary key")
        case .rowsWithoutParent(let checks, _):
            let own = checks.first?.key.pairs.map(\.column) ?? []
            let columns = own.count == 1 ? table + "." + shown(own) : table + " (" + shown(own) + ")"
            let targets = firstNames(checks.map { shown($0.key.target, beside: finding) })
            return text("\(columns) has values without a match in \(targets)")
        case .columnAlwaysEmpty:
            return text("No value was found in \(column)")
        case .likelyRelationship(let target, let key):
            return text("\(column) seems to refer to \(shown(key, of: target, beside: finding))")
        case .keyTypeDiffers(_, let key, let keyColumn, _, _):
            return text("\(column) has a different type from \(shown(keyColumn, of: key, beside: finding))")
        case .referenceCycle(let tables):
            return text("\(tables.count) tables refer to each other in a circle")
        case .indexRepeated(let other, let isSame, _):
            return isSame
                ? text("Index \(part) of \(table) has the same columns as \(shown(other))")
                : text("The columns of index \(part) of \(table) are the first columns of \(shown(other))")
        case .indexIdle(let use, _):
            guard let last = use.lastScan else { return text("This server counted 0 uses of index \(part) of \(table)") }
            return text("This server last used index \(part) of \(table) on \(text.day(last))")
        case .foreignKeyUnindexed:
            return text("The foreign key \(part) of \(table) has no index that fits")
        case .upkeepBehind:
            return text("\(table) has many outdated rows or old statistics")
        }
    }

    // MARK: What it means

    static func explanation(_ finding: Finding, spoken text: Speech, beside said: RelationshipCheck? = nil) -> String {
        let table = shown(finding.table.name)
        let sentences: [String] = switch finding.detail {
        case .keyNearLimit(let type, let last, let limit, _, let isCycling):
            [
                text("The server has counted to \(text.number(last)). The limit is \(text.number(limit)), and the column has the type \(shown(type))."),
                // https://www.postgresql.org/docs/current/sql-createsequence.html,
                // https://dev.mysql.com/doc/refman/8.4/en/example-auto-increment.html
                isCycling
                    ? text("After the limit the counter starts again, so numbers can come twice.")
                    : text("After the limit, adding a row that needs a new number fails."),
                text("Numbers that were given out but not stored count as well."),
            ]
        case .oldTransactionIDs:
            // https://www.postgresql.org/docs/current/routine-vacuuming.html#VACUUM-FOR-WRAPAROUND
            [
                text("PostgreSQL numbers its transactions and has to mark old rows before about 2.1 billion newer transactions have run. VACUUM does this."),
                text("Shortly before that point, the server refuses to change data."),
            ]
        case .constraintOff(let kind):
            [
                text("The rule is declared, but the server does not apply it."),
                kind == nil ? text("Rows of \(table) can refer to rows that do not exist.") : text("Rows of \(table) can break it."),
            ]
        case .constraintUnchecked:
            // Not only old rows: BULK INSERT leaves the rows it adds unchecked
            // unless it is told otherwise
            // (https://learn.microsoft.com/en-us/sql/t-sql/statements/bulk-insert-transact-sql).
            [text("The rule is in force, but some rows may have come in without a check. Those rows can break it.")]
        case .indexBroken(holdsRows: true):
            // https://learn.microsoft.com/en-us/sql/relational-databases/indexes/disable-indexes-and-constraints
            [text("The rows of \(table) are stored in this index, so the table cannot be read or changed until the index is rebuilt.")]
        case .indexBroken(holdsRows: false):
            // https://www.postgresql.org/docs/current/catalog-pg-index.html,
            // https://www.postgresql.org/docs/current/sql-createindex.html#SQL-CREATEINDEX-CONCURRENTLY
            [
                text("No query reads through this index, so some queries can be slower."),
                text("If it was made to keep values unique, that is not guaranteed."),
                text("An index that is still being built looks the same."),
            ]
        case .noPrimaryKey(let uniqueKey, let isEveryColumnNullable): identity(uniqueKey, isEveryColumnNullable, text)
        case .rowsWithoutParent(let checks, _):
            withoutParent(isTold(checks.first, by: said) ? checks.dropFirst() : checks[...], of: checks.count, text)
        case .columnAlwaysEmpty(let rows):
            [text("Rows with a value in this column: 0 of \(text.number(rows)).")] + countedOn(finding.evidence, text)
        case .likelyRelationship(let target, let key):
            [
                text("The name of the column leads to \(shown(key, of: target, beside: finding)), and values of the two types can be compared."),
            ] + (isTold(finding.counted?.check, by: said) ? [] : rows(ofGuess: finding.counted, text))
        case .keyTypeDiffers(let type, let key, let keyColumn, let keyType, let isDeclared):
            [
                text("\(table + "." + shown(finding.place.column)) has the type \(shown(type)), and \(shown(keyColumn, of: key, beside: finding)) has the type \(shown(keyType))."),
                isDeclared
                    ? text("A foreign key connects them, so a value of one side may not fit the other.")
                    : text("They have the same column name, so they may belong together. No values were compared."),
            ]
        case .referenceCycle(let tables):
            [
                text("The tables are: \(firstNames(tables.map { shown($0, beside: finding) }))."),
                text("Adding or removing their rows can need a certain order or a second step."),
            ]
        case .indexRepeated(let other, let isSame, let obstacle):
            [
                isSame
                    ? text("Both have the same columns in the same order.")
                    : text("\(shown(other)) begins with the same columns in the same order, so it can be used for the same lookups."),
                text("The server keeps both up to date."),
            ] + (obstacle.map { [reason($0, text)] } ?? [])
        case .indexIdle(let use, let hasExpression): idle(use, hasExpression, text)
        case .foreignKeyUnindexed(let columns, let target):
            [
                text("No index was found that begins with \(shown(columns)) and covers every row."),
                target.map {
                    text("To keep the key, the server may have to look through all of \(table) when a row of \(shown($0, beside: finding)) is deleted or its key changes.")
                } ?? text("To keep the key, the server may have to look through all of \(table) when a row that it refers to is deleted or its key changes."),
            ]
        case .upkeepBehind(let health): upkeep(health, text)
        }
        return (sentences + aboutDropping(finding, text)).joined(separator: " ")
    }

    /// - Parameter count: of all relationships of the finding. What declares them
    ///   is said only where none is left out.
    private static func withoutParent(_ checks: ArraySlice<RelationshipCheck>, of count: Int, _ text: Speech) -> [String] {
        let counted = checks.flatMap { RelationshipWords.matches($0, text) + countedOn($0.evidence, text) }
        return counted + (checks.count == count ? checks.first.map { [RelationshipWords.declaration($0.declaration, text)] } ?? [] : [])
    }

    private static func rows(ofGuess counted: Finding.Counted?, _ text: Speech) -> [String] {
        guard let counted else { return [text("No foreign key is declared, and no rows were read.")] }
        return [text("No foreign key is declared.")] + RelationshipWords.matches(counted.check, text)
            + countedOn(counted.check.evidence, before: counted.change, text)
    }

    /// Whether `shown` leaves nothing to say about `check`, or about rows that
    /// were not counted. An earlier count can be of the table before a change,
    /// so the finding stands on another one and says which.
    private static func isTold(_ check: RelationshipCheck?, by shown: RelationshipCheck?) -> Bool {
        guard let shown, shown.withoutParent != nil else { return false }
        func time(_ check: RelationshipCheck) -> Date { check.evidence.readAt(by: Date()) ?? .distantPast }
        return check.map { time(shown) >= time($0) } ?? true
    }

    /// When the rows were read, since they can be others by now. Empty where
    /// that is not known.
    private static func countedOn(_ evidence: Evidence, before change: RelationshipCheck.Change? = nil, _ text: Speech) -> [String] {
        guard let day = evidence.readAt(by: Date()).map({ text.day($0) }) else { return [] }
        return switch change {
        case nil: [text("Counted on \(day).")]
        case .table?: [text("Counted on \(day), before the columns of the table changed.")]
        case .target?: [text("Counted on \(day), before the columns of the table it refers to changed.")]
        }
    }

    /// What `DROP INDEX` does besides, wherever the statement is offered.
    private static func aboutDropping(_ finding: Finding, _ text: Speech) -> [String] {
        guard finding.suggestedSQL != nil else { return [] }
        switch finding.suggestedFor {
        case .postgres:
            return [
                // https://www.postgresql.org/docs/current/hot-standby.html
                text("An index that is dropped here is gone on a standby as well."),
                // https://www.postgresql.org/docs/current/sql-dropindex.html
                text("DROP INDEX locks the whole table until it is done. DROP INDEX CONCURRENTLY does not, but cannot run in a transaction."),
            ]
        // https://dev.mysql.com/doc/refman/8.4/en/binary-log.html,
        // https://mariadb.com/docs/server/server-management/server-monitoring-logs/binary-log/binary-log-overview,
        // https://learn.microsoft.com/en-us/sql/database-engine/availability-groups/windows/overview-of-always-on-availability-groups-sql-server
        case .mysql, .mariadb, .sqlserver:
            return [text("An index that is dropped here is gone on the replicas of this server as well.")]
        case .sqlite, nil: return []
        }
    }

    /// Why there is no statement to drop an index.
    private static func reason(_ obstacle: Finding.DropObstacle, _ text: Speech) -> String {
        switch obstacle {
        // An index that ON ONLY made is not finished before each partition has
        // one attached to it
        // (https://www.postgresql.org/docs/current/ddl-partitioning.html), and
        // on SQL Server each index can have a partition scheme of its own
        // (https://learn.microsoft.com/en-us/sql/relational-databases/partitions/partitioned-tables-and-indexes).
        case .partitioned:
            text("The table is partitioned, and it was not read whether both indexes cover its partitions in the same way. So there is no statement to drop one.")
        // https://learn.microsoft.com/en-us/sql/relational-databases/in-memory-oltp/altering-memory-optimized-tables
        case .memoryOptimized:
            text("The table is memory-optimized. SQL Server drops its indexes only with ALTER TABLE, so there is no DROP INDEX statement.")
        case .notRead:
            text("It was not read how the table is stored, so there is no statement to drop one.")
        }
    }

    private static func identity(_ uniqueKey: [String]?, _ isEveryColumnNullable: Bool, _ text: Speech) -> [String] {
        var sentences = [text("No primary key is declared, so the database does not say which columns identify a row.")]
        if let uniqueKey, !uniqueKey.isEmpty {
            sentences.append(
                uniqueKey.count == 1
                    ? text("The server keeps the values of \(shown(uniqueKey)) unique, so this column may be what identifies a row.")
                    : text("The server keeps the combination of \(shown(uniqueKey)) unique, so these columns together may be what identifies a row.")
            )
        }
        if isEveryColumnNullable { sentences.append(text("Every column may be left empty (NULL).")) }
        return sentences
    }

    private static func idle(_ use: IndexUse, _ hasExpression: Bool, _ text: Speech) -> [String] {
        var sentences: [String] = []
        if use.lastScan != nil {
            sentences.append(text("The server recorded no later use."))
        } else {
            switch use.period {
            case .counted(let since, let wasReset, let watchedSince):
                sentences.append(
                    wasReset
                        ? text("The counters of the server were reset on \(text.day(since)). The index may be newer.")
                        : text("The counters of the server began on \(text.day(since)). The index may be newer.")
                )
                if let watchedSince { sentences.append(text("Every reading of BerryDB since \(text.day(watchedSince)) showed 0 uses.")) }
            case .watched(let since):
                // MariaDB 11.8.10 leaves out lookups that find nothing.
                sentences.append(text("Every reading of BerryDB since \(text.day(since)) showed 0 uses. The counters can have been cleared in between, and a use that found no row may not be counted."))
                // Neither tells an index from a later one of its name to
                // every account.
                sentences.append(text("An index that was made again under the same name counts as the same one."))
            case .unknown:
                sentences.append(text("The server does not say since when it counts."))
            }
        }
        // https://www.postgresql.org/docs/current/hot-standby.html
        sentences.append(text("A standby or replica counts its own uses, and they are not in this number."))
        guard let from = use.unusedFrom else { return sentences }
        if hasExpression {
            // https://www.postgresql.org/docs/current/catalog-pg-statistic.html
            sentences.append(text("The server also keeps statistics about the expression of this index. They go with it, which can change how queries run, so BerryDB offers no statement to drop it."))
        } else if use.isUnused {
            sentences.append(text("A job that runs once a month, a quarter or a year may need it."))
        } else {
            sentences.append(text("BerryDB offers a statement to drop it from \(text.day(from)) on, if no use is counted until then."))
        }
        return sentences
    }

    /// The numbers are estimates of the server
    /// (https://www.postgresql.org/docs/current/monitoring-stats.html#MONITORING-PG-STAT-ALL-TABLES-VIEW).
    private static func upkeep(_ health: SchemaTableHealth, _ text: Speech) -> [String] {
        var sentences: [String] = []
        if let dead = health.deadRows, dead > 0 {
            sentences.append(text("About \(text.number(dead)) outdated rows take up space until VACUUM frees it."))
        }
        if let last = health.lastVacuum { sentences.append(text("VACUUM last ran on \(text.day(last)).")) }
        if let changed = health.changedSinceAnalyze {
            if let last = health.lastAnalyze {
                sentences.append(text("About \(text.number(changed)) rows have changed since ANALYZE last ran on \(text.day(last)). The server plans queries with the numbers from then."))
            } else {
                // A reset of the counters clears the date as well.
                sentences.append(text("About \(text.number(changed)) rows have changed, and no ANALYZE is recorded since the counters of the server began."))
            }
        }
        return sentences
    }

    // MARK: Checks

    static func question(_ check: Finding.Check, spoken text: Speech) -> String {
        guard let known = check.known else { return ofALaterVersion(text) }
        return switch known {
        case .keyNearLimit: text("Who can change the type of this key, and what else stores it?")
        case .oldTransactionIDs: text("Does something keep VACUUM from finishing on this table?")
        case .constraintOff: text("Why is it not enforced, and should the data still follow it?")
        case .constraintUnchecked: text("Do all rows keep this rule?")
        case .indexBroken: text("Was a build stopped, or was it disabled on purpose?")
        case .noPrimaryKey: text("Which columns identify one row?")
        case .rowsWithoutParent: text("Were the missing rows deleted on purpose?")
        case .columnAlwaysEmpty: text("Is this column still needed?")
        case .likelyRelationship: text("Does this column refer to that table?")
        case .keyTypeDiffers: text("Can this column hold every value of the key?")
        case .referenceCycle: text("In which order are rows added and removed?")
        case .indexRepeated: text("Does anything name this index, such as a hint?")
        case .indexIdle: text("Does a job that runs rarely need this index, such as a yearly report?")
        case .foreignKeyUnindexed: text("Are rows that this key refers to deleted, or their keys changed?")
        case .upkeepBehind: text("Is autovacuum off or held up here?")
        }
    }

    static func heading(_ check: Finding.Check, count: Int, spoken text: Speech) -> String {
        let isOne = count == 1
        guard let known = check.known else { return ofALaterVersion(text) }
        return switch known {
        case .keyNearLimit:
            isOne ? text("1 key has used at least half of its numbers") : text("\(count) keys have used at least half of their numbers")
        case .oldTransactionIDs:
            isOne
                ? text("1 table may have very old rows that PostgreSQL has not marked")
                : text("\(count) tables may have very old rows that PostgreSQL has not marked")
        case .constraintOff:
            isOne ? text("1 foreign key or check is not enforced") : text("\(count) foreign keys or checks are not enforced")
        case .constraintUnchecked:
            isOne
                ? text("1 foreign key or check was not checked against every row")
                : text("\(count) foreign keys or checks were not checked against every row")
        case .indexBroken:
            isOne ? text("1 index cannot be used by the server") : text("\(count) indexes cannot be used by the server")
        case .noPrimaryKey:
            isOne ? text("1 table has no primary key") : text("\(count) tables have no primary key")
        case .rowsWithoutParent:
            // One finding can be about several relationships of one column.
            isOne ? text("1 column or key has values without a match") : text("\(count) columns or keys have values without a match")
        case .columnAlwaysEmpty:
            isOne ? text("No value was found in 1 column") : text("No value was found in \(count) columns")
        case .likelyRelationship:
            isOne ? text("1 column seems to refer to another table") : text("\(count) columns seem to refer to another table")
        case .keyTypeDiffers:
            isOne
                ? text("1 column has a different type from the key that it refers to or shares a name with")
                : text("\(count) columns have a different type from the key that they refer to or share a name with")
        case .referenceCycle:
            isOne
                ? text("1 group of tables refers to each other in a circle")
                : text("\(count) groups of tables refer to each other in a circle")
        case .indexRepeated:
            isOne ? text("1 index repeats another one") : text("\(count) indexes repeat another one")
        case .indexIdle:
            isOne
                ? text("No use of 1 index was found for at least \(IndexUse.daysToWatch) days")
                : text("No use of \(count) indexes was found for at least \(IndexUse.daysToWatch) days")
        case .foreignKeyUnindexed:
            isOne ? text("1 foreign key has no index that fits") : text("\(count) foreign keys have no index that fits")
        case .upkeepBehind:
            isOne
                ? text("1 table has many outdated rows or old statistics")
                : text("\(count) tables have many outdated rows or old statistics")
        }
    }

    static func name(_ check: Finding.Check, spoken text: Speech) -> String {
        guard let known = check.known else { return ofALaterVersion(text) }
        return switch known {
        case .keyNearLimit: text("Keys that have used at least half of their numbers")
        case .oldTransactionIDs: text("Very old rows that PostgreSQL may not have marked")
        case .constraintOff: text("Foreign keys and checks that are not enforced")
        case .constraintUnchecked: text("Foreign keys and checks that not every row was checked against")
        case .indexBroken: text("Indexes that the server cannot use")
        case .noPrimaryKey: text("Tables without a primary key")
        case .rowsWithoutParent: text("Relationships with rows without a match")
        case .columnAlwaysEmpty: text("Columns without any value")
        case .likelyRelationship: text("Columns that seem to refer to another table")
        case .keyTypeDiffers: text("Columns with a different type from the key that they refer to or share a name with")
        case .referenceCycle: text("Tables that refer to each other in a circle")
        case .indexRepeated: text("Indexes that repeat another one")
        case .indexIdle: text("Indexes without a counted use for a long time")
        case .foreignKeyUnindexed: text("Foreign keys without an index that fits")
        case .upkeepBehind: text("Tables with many outdated rows or old statistics")
        }
    }

    // MARK: What is not known

    static func reason(_ reason: Evidence.Reason, isPartial: Bool = false, spoken text: Speech) -> String {
        switch reason {
        case .onlyWhenAsked: text("Not counted, because other statements of this connection would have to wait")
        case .readsWholeTable: text("Not counted, because the server would read the whole table")
        case .tookTooLong:
            isPartial ? text("Counted up to here, then stopped because it took too long") : text("Not counted, because it took too long")
        case .stopped: isPartial ? text("Counted up to here, then stopped") : text("The count was stopped")
        case .runsView: text("Not counted, because that would run the view")
        case .viewHoldsNoRows: text("A view holds no rows of its own")
        case .noStatistics: text("Statistics are missing. ANALYZE collects them.")
        case .notGiven: text("The database gives no number")
        case .failed(let words): text.isForAgents ? text("It could not be read") : text("Not read: \(words)")
        case .missingRight(let right): text("This login lacks \(right), so the server does not give this.")
        case .serverDoesNotCount(let setting): text("The server does not count this: \(setting)")
        case .engineHasNone: text("This kind of database does not record this")
        case .stoppedByServer:
            isPartial ? text("Counted up to here, then the server stopped the statement") : text("The server stopped the statement")
        case .connectionLost:
            isPartial ? text("Counted up to here, then the connection was lost") : text("The connection to the server was lost")
        case .cannotCompare: text("The two columns compare text by different rules, so they were not compared")
        case .serverError(let code?):
            isPartial ? text("Counted up to here, then the server reported error \(code)") : text("The server reported error \(code)")
        case .serverError(nil):
            isPartial ? text("Counted up to here, then the server reported an error") : text("The server reported an error")
        case .overLimit(let most):
            text("BerryDB found no right to the whole database for this login, so it asks for tables one by one, at most \(most) in one reading.")
        case .rowsNotChecked: text("Nobody has checked the rows yet")
        case .rowsCheckedInPart: text("Not every row or column was checked")
        case .tableChanged: text("Counted before the columns of a table changed")
        case .unknown: text("The reason is not known to this version of BerryDB")
        }
    }

    static func indexUseNotCounted(_ reason: Evidence.Reason?, spoken text: Speech) -> String {
        guard case .serverDoesNotCount(let setting)? = reason else { return text("This server keeps no count of how often an index is used.") }
        return text("This server keeps no count of how often an index is used: \(setting).")
    }

    static func notChecked(_ gap: FindingGap, spoken text: Speech) -> String {
        let isPart = gap.reason == .rowsCheckedInPart
        let extent = switch gap.tables {
        case nil: text("Not checked.")
        case 1?: isPart ? text("Checked in part for 1 table.") : text("Not checked for 1 table.")
        case let tables?: isPart ? text("Checked in part for \(tables) tables.") : text("Not checked for \(tables) tables.")
        }
        // A check needs more than numbers.
        return extent + " " + (gap.reason == .notGiven ? text("What this check needs was not read.") : whyNotRead(gap.reason, spoken: text))
    }

    /// A sentence, unlike `reason`.
    private static func whyNotRead(_ reason: Evidence.Reason, spoken text: Speech) -> String {
        let why = switch reason {
        // Nothing was counted, and a table in change is left out at once.
        case .tookTooLong: text("The server did not answer in time, or another session had changed a table and not committed yet.")
        default: Self.reason(reason, spoken: text)
        }
        return why + (why.hasSuffix(".") ? "" : ".")
    }

    /// An answer can come from a file of a later version, with its check.
    private static func ofALaterVersion(_ text: Speech) -> String { text("A check that this version of BerryDB does not know") }
}
