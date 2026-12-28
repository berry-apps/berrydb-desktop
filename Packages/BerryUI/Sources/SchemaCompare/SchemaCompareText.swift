import BerryDriverKit
import BerryGraph
import BerryStore
import BerryTunnel
import Foundation

/// The words of a schema comparison. What only one side has is said with the
/// name of the side, never with "added" or "removed": neither side is older.
enum SchemaCompareText {
    typealias Outcome = SchemaComparison.Outcome

    static func engine(_ engine: SchemaSnapshot.Engine) -> String {
        switch engine {
        case .postgres: "PostgreSQL"
        case .mysql: "MySQL"
        case .mariadb: "MariaDB"
        case .sqlserver: "SQL Server"
        case .sqlite: "SQLite"
        }
    }

    // MARK: Sides

    /// The name of a connection, and where `others` has the same name the
    /// first of host, port, database, tunnel and account that tells them
    /// apart.
    static func label(of profile: ConnectionProfile, among others: [ConnectionProfile]) -> String {
        let namesakes = others.filter { other in
            other.id != profile.id && other.name.localizedCaseInsensitiveCompare(profile.name) == .orderedSame
        }
        guard !namesakes.isEmpty else { return profile.name }
        let own = places(of: profile)
        let theirs = namesakes.map { places(of: $0) }
        let telling = own.indices.first { index in !theirs.contains { $0[index] == own[index] } }
        return "\(profile.name) (\(own[telling ?? own.count - 1]))"
    }

    /// Where a connection leads, each time with one thing more.
    private static func places(of profile: ConnectionProfile) -> [String] {
        if let path = profile.filePath, !path.isEmpty {
            return [URL(fileURLWithPath: path).lastPathComponent, path, path, path, path]
        }
        let host = profile.shownHost ?? ""
        let server = profile.port.map { "\(host):\($0)" } ?? host
        let database = "\(server)/\(profile.database ?? "")"
        let tunnel = profile.sshEnabled ? "\(database), SSH \(ServerAddressRule.withoutPassword(profile.sshHost ?? ""))" : database
        return [host, server, database, tunnel, "\(profile.username ?? "")@\(tunnel)"]
    }

    /// The database that is read, or nil when the connection names none. On
    /// MySQL and MariaDB that is the chosen schema.
    static func databaseName(of profile: ConnectionProfile, schema: String?) -> String? {
        let name: String? = switch profile.driver {
        case .sqlite, .libsql: profile.filePath.map { URL(fileURLWithPath: $0).lastPathComponent } ?? profile.shownHost
        case .mysql: schema ?? profile.database
        default: profile.database
        }
        return name.flatMap { $0.isEmpty ? nil : $0 }
    }

    /// Connection, database and schema.
    ///
    /// - Parameters:
    ///   - kept: the database a named point is of, which the connection need
    ///     not lead to any more.
    ///   - current: the database the server chose, for a connection that names
    ///     none.
    static func fullName(
        _ label: String, of profile: ConnectionProfile, schema: String?, kept: String? = nil, current: String? = nil
    ) -> String {
        let isMySQL = profile.driver == .mysql
        let chosen = isMySQL ? schema : nil
        let database = chosen ?? kept ?? databaseName(of: profile, schema: schema) ?? current ?? (isMySQL ? L("all databases") : L("default database"))
        let own = isMySQL ? nil : schema
        return [label, database, own].compactMap { $0 }.joined(separator: " · ")
    }

    static func database(of profile: ConnectionProfile, schema: String?) -> String {
        if let name = databaseName(of: profile, schema: schema) { return L("Database: \(name)") }
        return profile.driver == .mysql ? L("This connection names no database, so all of them are read.")
            : L("This connection names no database, so the default one of its account is read.")
    }

    /// Why there is no result, naming the side where one side is the reason.
    static func failure(_ error: any Error, _ source: String, _ target: String) -> String {
        if case let SchemaComparison.Failure.differentEngines(one, other) = error {
            return L("“\(source)” is \(engine(one)) and “\(target)” is \(engine(other)). Only databases of the same engine can be compared, because types and definitions are written differently in each.")
        }
        guard let failure = error as? SchemaSidesReader.SideFailure else { return error.localizedDescription }
        let name = failure.side == .source ? source : target
        let reason = failure.error.localizedDescription
        if case .connectionLost? = failure.error as? DriverError {
            return L("The connection to “\(name)” was lost, so the comparison was stopped. \(reason)")
        }
        let text = L("The schema of “\(name)” could not be read. \(reason)")
        // A comparison asks for no password or code, and uses the SSH
        // connection that a window has open.
        guard failure.error is SSHSecretNeeded || failure.error is SSHQuestionError else { return text }
        return text + "\n" + L("Open this connection in a window and keep it open, then compare again.")
    }

    static func title(_ outcome: Outcome, _ source: String, _ target: String) -> String {
        switch outcome {
        case .onlyInSource: L("Only in \(source)")
        case .onlyInTarget: L("Only in \(target)")
        case .different: L("Different")
        case .notCompared: L("Not compared completely")
        case .equal: L("The same")
        }
    }

    static func symbol(_ outcome: Outcome) -> String {
        switch outcome {
        case .onlyInSource: "arrow.left.circle"
        case .onlyInTarget: "arrow.right.circle"
        case .different: "pencil.circle"
        case .notCompared: "questionmark.circle"
        case .equal: "equal.circle"
        }
    }

    static func title(_ filter: SchemaCompareModel.Filter) -> String {
        switch filter {
        case .differences: L("Differences")
        case .onlyInSource: L("Only in the source")
        case .onlyInTarget: L("Only in the target")
        case .different: L("Different")
        case .notCompared: L("Not compared completely")
        case .equal: L("The same")
        case .all: L("Everything")
        }
    }

    static func title(_ kinds: SchemaCompareModel.Kinds) -> String {
        switch kinds {
        case .all: L("Tables and views")
        case .tables: L("Tables")
        case .views: L("Views")
        }
    }

    static func title(_ difference: SchemaComparison.Ignorable) -> String {
        switch difference {
        case .columnOrder: L("Order of columns")
        case .comments: L("Comments")
        case .collation: L("Collation")
        case .names: L("Names of constraints and indexes")
        case .nameCase: L("Upper and lower case of names")
        }
    }

    // MARK: Result

    /// What the comparison found, in one line. It says "no differences"
    /// without more only when nothing is in doubt; `doubts` has the reasons.
    ///
    /// - Parameter countsDifferences: false beside a baseline, whose own line
    ///   gives how many differ. That leaves out the accepted ones.
    static func summary(of comparison: SchemaComparison, countsDifferences: Bool = true) -> String {
        let count = comparison.entries.count
        let differences = comparison.differences
        if count == 0 { return L("Neither side has a table or view that its account can see.") }
        if comparison.isClean { return L("No differences. Tables and views compared: \(count).") }
        if differences > 0, !countsDifferences { return L("Tables and views compared: \(count).") }
        guard differences == 0 else { return L("Tables and views that differ: \(differences) of \(count).") }
        guard comparison.isWholeRecord else { return L("No differences in what could be compared.") }
        // Everything that was listed is the same, and more can be there.
        if comparison.doubts.allSatisfy({ if case .rights = $0 { true } else { false } }) {
            return L("No differences in what these accounts can see. Tables and views compared: \(count).")
        }
        return L("No differences in what could be compared.")
    }

    static func symbol(of comparison: SchemaComparison) -> String {
        if comparison.isClean { return "checkmark.circle" }
        return comparison.doubts.isEmpty && comparison.differences > 0 ? "pencil.circle" : "exclamationmark.triangle"
    }

    /// Why there can be more differences, a line for each reason.
    static func doubts(of comparison: SchemaComparison, _ source: String, _ target: String) -> [String] {
        comparison.doubts.flatMap { doubt -> [String] in
            switch doubt {
            case let .notRead(open):
                return [L("Not complete: \(open) could not be compared in full, so there can be more differences.")]
            case let .shared(names):
                let listed = names.prefix(5).map { $0.side == .source ? "\($0.name) (\(source))" : "\($0.name) (\(target))" }
                let text = listed.joined(separator: ", ") + (names.count > listed.count ? ", …" : "")
                return [L("Used by both sides, but in the schema of one: \(text). Check that the other side is meant to use it.")]
            case let .rights(sides):
                return sides.map { side in
                    let name = side == .source ? source : target
                    if comparison.origin(side) != .server { return unknownRights(name) }
                    return L("It cannot be told whether the account of “\(name)” sees everything. The server leaves out what an account has no rights to, so there can be more differences.")
                }
            case let .collations(one, other):
                guard let one, let other else {
                    let isUnrecorded = (one == nil && comparison.sourceOrigin != .server) || (other == nil && comparison.targetOrigin != .server)
                    if isUnrecorded { return [unknownCollation] }
                    return [L("The default collation of a database could not be read. Columns without a collation of their own follow it, so they can sort and compare text differently.")]
                }
                return [L("The databases have different default collations: \(one) (\(source)) and \(other) (\(target)). Columns without a collation of their own sort and compare text differently.")]
            case let .unchecked(side, span):
                return [unchecked(side == .source ? source : target, span)]
            }
        }
    }

    /// What a comparison never looks at, so that its result is not taken for
    /// more than it is.
    static func limits(of engine: SchemaSnapshot.Engine) -> [String] {
        var limits = [
            L("Not compared: functions, procedures, triggers, permissions, sequences, custom types, partitions, foreign tables, storage options other than the engine of a MySQL or MariaDB table, comments of tables and views, whether a view is materialized, and whether a foreign key can be deferred."),
            L("Passwords in definitions are hidden before the comparison, so two different passwords look the same."),
        ]
        switch engine {
        case .postgres:
            limits.append(L("On PostgreSQL also not compared: the policies of row security, MATCH FULL of foreign keys, the start and step of identity columns, inheritance, NOT NULL that was not validated, rules, the encoding of the database, and whether every partition has its part of an index."))
        case .mysql, .mariadb:
            limits.append(L("On \(Self.engine(engine)) also not compared: the definer and the algorithm of a view, columns left out of system versioning, the SRID of a spatial column, the parser of a full-text index, the default collation of a table, and comments of indexes."))
            limits.append(L("Some \(Self.engine(engine)) servers take Orders and orders for two tables. Here two such tables are compared with each other, and the case is listed unless it is ignored."))
        case .sqlserver:
            limits.append(L("On SQL Server also not compared: masked, encrypted and sparse columns, the XML schema collection of a column, FILESTREAM, how XML, spatial and JSON indexes are built, full-text indexes, the period of a temporal table and a history table that the server named, memory-optimized, ledger and graph tables, rules bound with sp_bindrule, NOT FOR REPLICATION, the names of default constraints, and synonyms."))
        case .sqlite:
            limits.append(L("On SQLite also not compared: ON CONFLICT of NOT NULL."))
            limits.append(L("A word in double quotes in a view is taken for a name, also where SQLite reads it as a text."))
        }
        switch engine {
        case .sqlserver:
            limits.append(L("Names of constraints and indexes that the server chose are not compared."))
        case .mysql, .mariadb:
            limits.append(L("Names of constraints and indexes that the server chose are not compared. Names that look numbered by the server are taken for such."))
        case .postgres, .sqlite: break
        }
        if engine.hidesObjectsWithoutRights {
            limits.append(L("\(Self.engine(engine)) does not list a table the account has no rights to. Such a table is missing here, or looks as if only the other side had it."))
        }
        return limits
    }

    static func versions(_ source: SchemaSnapshot, _ target: SchemaSnapshot) -> String? {
        guard source.version != target.version, !source.version.isEmpty, !target.version.isEmpty else { return nil }
        return L("The servers have different versions (\(source.version) and \(target.version)). A definition that each writes in its own way is listed as different.")
    }

    // MARK: One object

    static func gap(_ gap: SchemaComparison.Gap, of object: SchemaSnapshot.Object?, in side: String) -> String {
        if gap.part == nil, gap.fact == nil {
            switch object?.unread {
            case let .refused(reason): return L("\(side): not read, because the account may not see it. \(reason)")
            case let .failed(reason): return L("\(side): not read. \(reason)")
            case .noAnswer, nil: return L("\(side): listed, but the server did not describe it. It may have been dropped meanwhile.")
            }
        }
        let fact = gap.fact.map { $0 == "rules" ? L("Constraints, indexes and foreign keys") : SchemaChangeText.ruleName($0) } ?? ""
        let what = [gap.part, fact].compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: ": ")
        return L("\(side): the server did not give “\(what)”.")
    }

    static func rename(_ rename: SchemaComparison.Rename) -> String {
        guard let column = rename.column else { return L("The table “\(rename.table)” may be called “\(rename.target)” in the target.") }
        return L("The column “\(column)” may be called “\(rename.target)” in the target.")
    }

    static func confirmed(_ rename: SchemaComparison.Rename) -> String {
        L("“\(rename.column ?? rename.table)” is compared with “\(rename.target)”.")
    }

    static func caption(of row: SchemaChangeRow, _ source: String, _ target: String) -> String {
        let subject = part(of: row.subject)
        switch row.kind {
        case .removed: return L("\(subject), only in \(source)")
        case .added: return L("\(subject), only in \(target)")
        case .changed: return L("\(subject), different")
        }
    }

    private static func part(of subject: SchemaChangeRow.Subject) -> String {
        switch subject {
        case .column: L("Column")
        case .index: L("Index")
        case .foreignKey: L("Foreign key")
        case .viewQuery: L("Query of the view")
        case .options: L("The table or view itself")
        case .columnOrder: L("Order of columns")
        case .earlierDefinitionGone, .unspecified: L("Definition")
        case let .constraint(part, _):
            switch part {
            case .primaryKey: L("Primary key")
            case .unique: L("Unique constraint")
            case .check: L("Check constraint")
            default: L("Constraint")
            }
        }
    }

    /// The whole row as one sentence for VoiceOver.
    static func spoken(_ row: SchemaChangeRow, _ source: String, _ target: String) -> String {
        var parts = [[caption(of: row, source, target), SchemaChangeText.name(of: row)].compactMap { $0 }.joined(separator: ": ")]
        guard row.subject != .viewQuery else { return parts[0] }
        parts += row.attributes.map { attribute in
            let name = SchemaChangeText.name(of: attribute.name)
            let one = SchemaChangeText.before(attribute)
            let other = SchemaChangeText.after(attribute)
            switch row.kind {
            case .removed: return "\(name): \(one)"
            case .added: return "\(name): \(other)"
            case .changed: return "\(name): \(source) \(one), \(target) \(other)"
            }
        }
        return parts.joined(separator: ". ")
    }

    // MARK: Definition

    /// Everything that is compared of a table or view, a line for each part.
    /// It is no statement to run.
    static func definition(of object: SchemaSnapshot.Object, showsNames: Bool) -> String {
        var lines: [String] = []
        if let query = object.rules?.viewText { lines += [query, ""] }
        let columns = object.definition?.columns ?? []
        let more = Dictionary((object.rules?.columns ?? []).map { ($0.name, $0) }, uniquingKeysWith: { first, _ in first })
        lines += columns.map { line(of: $0, more[$0.name]) }
        let listed = Set(columns.map(\.name))
        for column in object.rules?.columns ?? [] where !listed.contains(column.name) {
            guard let type = column.declared else { continue }
            lines.append(facts(of: column, behind: "\(column.name) \(type)"))
        }
        lines += (object.definition?.indexes ?? []).map { index in
            "\(index.unique ? "UNIQUE INDEX" : "INDEX") \(index.name) (\(index.columns.joined(separator: ", ")))"
        }
        if let options = object.rules?.options { lines += ["", "OPTIONS \(options.joined(separator: ", "))"] }
        guard let rules = object.rules else { return lines.joined(separator: "\n") }
        func called(_ name: String?) -> String {
            guard showsNames, let name, !name.isEmpty else { return "" }
            return " \(name)"
        }
        var parts: [String] = rules.constraints.map { constraint in
            let word = keyword(constraint.kind)
            var text = constraint.definition ?? "(\((constraint.columns ?? []).joined(separator: ", ")))"
            // PostgreSQL writes the whole constraint out.
            if !text.hasPrefix(word) { text = "\(word) \(text)" }
            // PostgreSQL ends it with the state, and with NOT VALID only where
            // the constraint is enforced (`pg_get_constraintdef_worker` in
            // https://github.com/postgres/postgres/blob/REL_18_STABLE/src/backend/utils/adt/ruleutils.c).
            let saysState = [" NOT ENFORCED", " NOT VALID"].contains(where: text.hasSuffix)
            return "CONSTRAINT" + called(constraint.name) + " \(text)" + (saysState ? "" : state(constraint.isEnforced, constraint.isValidated))
        }
        parts += rules.foreignKeys.map { key in
            let table = [key.referencedSchema, key.referencedTable ?? "?"].compactMap { $0 }.joined(separator: ".")
            var text = "FOREIGN KEY" + called(key.name) + " (\(key.columns.joined(separator: ", "))) -> \(table)"
            text += " (\(key.referencedColumns.joined(separator: ", ")))"
            if let action = key.onDelete { text += " ON DELETE \(action)" }
            if let action = key.onUpdate { text += " ON UPDATE \(action)" }
            return text + state(key.isEnforced, key.isValidated)
        }
        parts += rules.indexes.map { index in
            let keys = index.parts.map { [$0.text, $0.options].compactMap { $0 }.joined(separator: " ") }
            var text = (index.isUnique ? "UNIQUE INDEX" : "INDEX") + called(index.name) + " (\(keys.joined(separator: ", ")))"
            if let method = index.method { text += " USING \(method)" }
            if let included = index.included, !included.isEmpty { text += " INCLUDE (\(included.joined(separator: ", ")))" }
            if let filter = index.filter { text += " WHERE \(filter)" }
            if let properties = index.properties { text += " \(properties.joined(separator: ", "))" }
            // Disabled, invisible, ignored or never finished.
            if index.isValid == false { text += " NOT USED" }
            return text
        }
        // The servers list them in the order they were made.
        if !parts.isEmpty { lines += [""] + parts.sorted() }
        return lines.joined(separator: "\n")
    }

    private static func line(of column: SchemaDefinition.Column, _ more: TableRules.Column?) -> String {
        var text = "\(column.name) \(column.type)"
        if !column.nullable { text += " NOT NULL" }
        if let value = column.defaultValue { text += " DEFAULT \(value)" }
        return more.map { facts(of: $0, behind: text) } ?? text
    }

    private static func facts(of more: TableRules.Column, behind start: String) -> String {
        var text = start
        if let collation = more.collation { text += " COLLATE \(collation)" }
        if let expression = more.expression { text += " GENERATED AS (\(expression))\(more.generation.map { " \($0.rawValue)" } ?? "")" }
        if let identity = more.identity { text += " \(identity)" }
        if let update = more.onUpdate { text += " ON UPDATE \(update)" }
        if more.isInvisible == true { text += " INVISIBLE" }
        if let comment = more.comment { text += " COMMENT \(comment)" }
        return text
    }

    private static func keyword(_ kind: TableRules.Constraint.Kind) -> String {
        switch kind {
        case .primaryKey: "PRIMARY KEY"
        case .unique: "UNIQUE"
        case .check: "CHECK"
        case .exclusion: "EXCLUDE"
        }
    }

    private static func state(_ isEnforced: Bool?, _ isValidated: Bool?) -> String {
        (isEnforced == false ? " NOT ENFORCED" : "") + (isValidated == false ? " NOT VALID" : "")
    }
}
