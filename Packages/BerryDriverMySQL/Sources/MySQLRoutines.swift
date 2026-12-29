import BerryDriverKit
import Foundation

/// The list comes from `information_schema`, every text from SHOW CREATE. The
/// bodies in `ROUTINE_DEFINITION` and `ACTION_STATEMENT` are not as they were
/// written: MySQL 8.4.13 gives `'it''s'` as `'it's'` and `'a\\'` as `'a\'`,
/// MariaDB 10.6 and 11.8.10 the second one too, and all of them leave the
/// character set in front of a string out. Nobody can tell from such a text
/// where a string ends, so only its length is read.
///
/// Neither these nor SHOW CREATE run a routine.
extension MySQLIntrospector: RoutineReading {
    public func routines(in scope: SchemaScope) async throws -> RoutineListing {
        let version = try await connection.queryAll("SELECT VERSION()").first?.text(0) ?? ""
        let server = MySQLVersion(version)
        let read = try await databasesRead(in: scope)
        let routines = try await connection.queryAll(
            Self.routinesSQL(where: try await filter(read, "ROUTINE_SCHEMA"))
        ).requiring(columns: 10)
        let parameters = try await connection.queryAll(
            Self.parametersSQL(where: try await filter(read, "SPECIFIC_SCHEMA"))
        ).requiring(columns: 7)
        let triggers = try await triggerRows(in: read, on: server).requiring(columns: 10)

        var gaps = try await listGaps(in: read, of: scope, version: version)
        if try Self.leavesOneOut(routines) { gaps.append(.notSupported) }
        if let read {
            let others = Self.unread(try await databases().filter { !$0.isSystem }.map(\.name), read: read)
            if !others.isEmpty { gaps.append(.outsideScope(others)) }
        }
        let entries = try Self.routineEntries(from: routines, parameters: parameters, on: server) + Self.triggerEntries(from: triggers)
        return RoutineListing(entries: entries, gaps: gaps, serverIDs: [:])
    }

    /// The databases of `scope`, asked for once. Nil for all but those of the
    /// server.
    private func databasesRead(in scope: SchemaScope) async throws -> [String]? {
        if case .schemas(let names) = scope { return names }
        if let defaultDatabase { return [defaultDatabase] }
        switch try await connection.queryAll("SELECT DATABASE()").first?.first {
        case .text(let current)?: return [current]
        case .null?: return nil
        default: throw DriverError.incompleteCatalogAnswer
        }
    }

    /// - Parameter names: from `databasesRead(in:)`.
    private func filter(_ names: [String]?, _ column: String) async throws -> String {
        if let names, names.count != 1 { return try await scopeFilter(.schemas(names), schemaColumn: column) }
        return try Self.defaultScopeFilter(answer: [[names?.first.map { BerryValue.text($0) } ?? .null]], schemaColumn: column)
    }

    /// One SHOW CREATE for each routine: the server has no form for several.
    /// How many texts are in memory at once is up to the caller, who has their
    /// lengths from the list.
    ///
    /// The names in the head of a text are quoted by the `sql_mode` of the
    /// session, so a text that is compared later comes from a connection that
    /// was opened for definitions (`readDefinitionsWhole()`).
    ///
    /// On MySQL it can wait for as long as the `lock_wait_timeout` of the
    /// connection, a year when nobody set it
    /// (https://dev.mysql.com/doc/refman/8.4/en/server-system-variables.html#sysvar_lock_wait_timeout),
    /// see `read(_:gaps:now:shown:)`.
    public func routineTexts(of routines: [RoutineID], in listing: RoutineListing) async throws -> [RoutineID: RoutineText] {
        let gaps = Dictionary(
            listing.entries.compactMap { entry in entry.gap.map { (entry.id, $0) } }, uniquingKeysWith: { first, _ in first }
        )
        var texts = try await Self.read(routines, gaps: gaps, now: { .now }) { try await shownText(of: $0) }
        let unnamed = texts.filter { $0.value.gap == .missingRight(nil) }.keys
        if !unnamed.isEmpty {
            let server = MySQLVersion(try await connection.queryAll("SELECT VERSION()").first?.text(0))
            for id in unnamed { texts[id] = RoutineText(form: .statement, gap: .missingRight(Self.rightToTexts(on: server))) }
        }
        return texts
    }

    /// Waits for each lock once, and gives what is behind it the reason
    /// `locked` without asking. On MySQL 8.4.13 SHOW CREATE TRIGGER waits
    /// while a FLUSH TABLES or an ALTER TABLE of its table waits itself, and
    /// SHOW CREATE PROCEDURE only while a DROP DATABASE does. So a trigger
    /// speaks for its table, and a procedure or a function for its database.
    /// MariaDB 10.6.28 and 11.8.10 wait in none of these cases.
    ///
    /// The time that MySQL allows for a statement is for a SELECT alone
    /// (https://dev.mysql.com/doc/refman/8.4/en/server-system-variables.html#sysvar_max_execution_time).
    /// So a statement can be answered long after `longestAnswer`, and what stands
    /// behind it is then `notReadYet`: whoever asked can end the reading.
    ///
    /// - Parameters:
    ///   - gaps: of those that are not to be asked for.
    ///   - now: the time, which a test moves by hand.
    ///   - shown: the text of one, nil when it is not found.
    static func read(
        _ routines: [RoutineID], gaps: [RoutineID: RoutineGap], now: () -> ContinuousClock.Instant,
        shown: (RoutineID) async throws -> RoutineText?
    ) async throws -> [RoutineID: RoutineText] {
        var texts: [RoutineID: RoutineText] = [:]
        var lockedTables = Set<TableRef>(), lockedDatabases = Set<String?>()
        for (place, id) in routines.enumerated() {
            try Task.checkCancellation()
            let isBehindLock = lockedDatabases.contains(id.database) || id.table.map { lockedTables.contains($0) } == true
            if let gap = gaps[id] ?? (isBehindLock ? .locked : nil) {
                texts[id] = RoutineText(form: .statement, gap: gap)
                continue
            }
            let begun = now()
            if let text = try await shown(id) {
                texts[id] = text
                if text.gap == .locked {
                    if let table = id.table { lockedTables.insert(table) } else { lockedDatabases.insert(id.database) }
                }
            }
            guard now() - begun >= longestAnswer else { continue }
            for id in routines[(place + 1)...] { texts[id] = RoutineText(form: .statement, gap: gaps[id] ?? .notReadYet) }
            break
        }
        return texts
    }

    /// The time that the app allows for a SELECT on a connection for metadata.
    static let longestAnswer: Duration = .seconds(15)

    /// Nil when the server does not find the routine. A cancelled statement
    /// and a lost connection are errors, and no reason of this one routine.
    private func shownText(of id: RoutineID) async throws -> RoutineText? {
        let kind: SchemaObjectKind = switch id.kind {
        case .procedure: .procedure
        case .trigger: .trigger
        case .function, .aggregate: .function
        }
        do {
            guard let shown = try await shownDefinition(of: SchemaObject(kind: kind, name: id.name, database: id.database)) else {
                return RoutineText(form: .statement, gap: Self.withheld(id.kind))
            }
            guard let text = Self.withoutAccount(shown.sql) else { return RoutineText(form: .statement, gap: .failed(code: nil)) }
            return RoutineText(text: text, form: .statement)
        } catch {
            return try Self.gap(after: error, of: id.kind).map { RoutineText(form: .statement, gap: $0) }
        }
    }

    /// Without a name for a routine, whose right depends on the version.
    private static func withheld(_ kind: RoutineID.Kind) -> RoutineGap { .missingRight(kind == .trigger ? "TRIGGER" : nil) }

    /// Why SHOW CREATE failed. Nil when there is no such routine any more.
    /// Throws an error that is not about this routine. A limit in time is one
    /// too: whoever asked counts these and asks for the others again.
    static func gap(after error: any Error, of kind: RoutineID.Kind) throws -> RoutineGap? {
        guard case DriverError.queryFailed(_, let code?, let fields) = error else { throw error }
        if notFound.contains(code) { return nil }
        let gap = RoutineGap.reason(number: code, fields: fields, driver: .mysql)
        switch gap {
        case .missingRight: return withheld(kind)
        case .notReadYet: throw error
        default: return gap
        }
    }

    /// No such database (1049), table (1146), routine (1305) or trigger (1360)
    /// (https://dev.mysql.com/doc/mysql-errors/8.4/en/server-error-reference.html).
    /// 1305 is also the answer to an account without any right on the routine
    /// (observed on MySQL 8.4.13 and MariaDB 10.6 and 11.8.10), which then is
    /// not listed either.
    private static let notFound: Set<Int32> = [1049, 1146, 1305, 1360]

    /// The statement without its DEFINER clause, which names an account and
    /// its host. Both servers write the clause themselves, right behind CREATE
    /// (`append_definer` in
    /// https://github.com/mysql/mysql-server/blob/8.4/sql/sql_show.cc and
    /// https://github.com/MariaDB/server/blob/11.8/sql/sql_show.cc). Nil when
    /// the statement begins in another way, since the account can then stand
    /// anywhere.
    static func withoutAccount(_ sql: String) -> String? {
        // A user has up to 128 characters and a host 255, each of which can be
        // doubled in quotes. The rest can be megabytes and is not looked at.
        let length = 1_000
        let head = String(sql.prefix(length))
        let tokens = CatalogToken.all(in: head)
        func isKind(_ index: Int) -> Bool {
            tokens.indices.contains(index)
                && ["PROCEDURE", "FUNCTION", "AGGREGATE", "TRIGGER"].contains { tokens[index].isWord($0) }
        }
        func isName(_ index: Int) -> Bool {
            tokens.indices.contains(index) && (tokens[index].kind == .word || tokens[index].kind == .quotedName)
        }
        guard tokens.first?.isWord("CREATE") == true else { return nil }
        let clause = tokens.count > 2 && tokens[1].isWord("OR") && tokens[2].isWord("REPLACE") ? 3 : 1
        if isKind(clause) { return sql }
        guard tokens.count > clause + 3, tokens[clause].isWord("DEFINER"), tokens[clause + 1].text == "=", isName(clause + 2) else {
            return nil
        }
        // A role has no host (https://mariadb.com/kb/en/create-procedure/).
        let hasHost = tokens[clause + 3].text == "@"
        guard !hasHost || isName(clause + 4) else { return nil }
        let next = clause + (hasHost ? 5 : 3)
        guard isKind(next) else { return nil }
        return String(head[..<tokens[clause].source.startIndex]) + String(head[tokens[next].source.startIndex...])
            + String(sql.dropFirst(length))
    }
}

// MARK: - The list

extension MySQLIntrospector {
    /// `LENGTH` of a body that the account may not read is NULL, as the body
    /// is. The time of the server is read beside the time of the change, see
    /// `mark(changed:length:now:)`.
    static func routinesSQL(where condition: String) -> String {
        """
        SELECT ROUTINE_SCHEMA, ROUTINE_NAME, ROUTINE_TYPE, EXTERNAL_LANGUAGE, SECURITY_TYPE, DEFINER, SQL_MODE,
               UNIX_TIMESTAMP(LAST_ALTERED), LENGTH(ROUTINE_DEFINITION), UNIX_TIMESTAMP()
        FROM information_schema.ROUTINES
        WHERE \(condition)
        """
    }

    static func parametersSQL(where condition: String) -> String {
        """
        SELECT SPECIFIC_SCHEMA, SPECIFIC_NAME, ROUTINE_TYPE, ORDINAL_POSITION, PARAMETER_MODE, PARAMETER_NAME, DTD_IDENTIFIER
        FROM information_schema.PARAMETERS
        WHERE \(condition)
        """
    }

    static func triggersSQL(where condition: String) -> String {
        """
        SELECT EVENT_OBJECT_SCHEMA, EVENT_OBJECT_TABLE, TRIGGER_NAME, CAST(EVENT_MANIPULATION AS CHAR), CAST(ACTION_TIMING AS CHAR),
               DEFINER, SQL_MODE, UNIX_TIMESTAMP(CREATED), LENGTH(ACTION_STATEMENT), UNIX_TIMESTAMP()
        FROM information_schema.TRIGGERS
        WHERE \(condition)
        """
    }

    /// MariaDB, and MySQL before 8.0, keep triggers in a file for each table,
    /// and open those of every table that the condition does not rule out by
    /// its schema and name (`get_all_tables` in
    /// https://github.com/MariaDB/server/blob/11.8/sql/sql_show.cc). So they
    /// are asked for by the names of a part of the tables at a time, and the
    /// reading can end between two parts. MySQL from 8.0 on answers from its
    /// data dictionary.
    private func triggerRows(in names: [String]?, on server: MySQLVersion) async throws -> [[BerryValue]] {
        guard server.isMariaDB || server.major < 8 else {
            return try await connection.queryAll(
                Self.triggersSQL(where: try await filter(names, "EVENT_OBJECT_SCHEMA"))
            )
        }
        // These two columns alone are answered from the names of the files.
        let tables = try await connection.queryAll(
            """
            SELECT TABLE_SCHEMA, TABLE_NAME FROM information_schema.TABLES
            WHERE \(try await filter(names, "TABLE_SCHEMA"))
            """
        ).compactMap { row in
            row.text(0).flatMap { schema in row.text(1).map { TableRef(database: schema, name: $0) } }
        }
        var rows: [[BerryValue]] = []
        for part in Self.parts(of: tables) {
            try Task.checkCancellation()
            rows += try await connection.queryAll(
                Self.triggersSQL(where: Self.condition(part, "EVENT_OBJECT_SCHEMA", "EVENT_OBJECT_TABLE"))
            )
        }
        return rows
    }

    /// Each of one schema: MariaDB looks through the folder of one database
    /// only when the condition has a single `=` for it.
    static func parts(of tables: [TableRef], size: Int = 500) -> [[TableRef]] {
        let schemas = Dictionary(grouping: tables) { $0.database ?? "" }
        return schemas.keys.sorted().flatMap { schema -> [[TableRef]] in
            let tables = schemas[schema] ?? []
            return stride(from: 0, to: tables.count, by: size).map { Array(tables[$0..<min($0 + size, tables.count)]) }
        }
    }

    /// Of a row of `routinesSQL(where:)` or `parametersSQL(where:)`.
    private static func routineID(_ row: [BerryValue]) throws -> RoutineID {
        guard let schema = row.text(0), let name = row.text(1), let type = row.text(2) else {
            throw DriverError.incompleteCatalogAnswer
        }
        return RoutineID(kind: type == "PROCEDURE" ? .procedure : .function, name: name, database: schema)
    }

    /// The types of the two rows of a package, that with the code first.
    private static let packages = ["PACKAGE BODY", "PACKAGE"]

    /// Whether `routineEntries(from:parameters:on:)` has less than the rows
    /// name: a package of which a function has the name, or one of two names
    /// that are written in different scalars and are equal as `String`.
    static func leavesOneOut(_ rows: [[BerryValue]]) throws -> Bool {
        let isPackage = { (row: [BerryValue]) in packages.contains(row.text(2) ?? "") }
        let routines = try rows.filter { !isPackage($0) }.map(routineID)
        let ids = Set(routines)
        return try ids.count < routines.count || rows.filter(isPackage).contains { ids.contains(try routineID($0)) }
    }

    /// The names of `all` that are not among `read`. A server that ignores the
    /// case of a database also lets one be opened in another spelling than it
    /// lists.
    static func unread(_ all: [String], read: [String]) -> [String] {
        let listed = Set(all), respelled = Set(read.filter { !listed.contains($0) }.map { $0.lowercased() })
        return all.filter { !read.contains($0) && !respelled.contains($0.lowercased()) }
    }

    /// Of rows of `routinesSQL(where:)` and `parametersSQL(where:)`.
    ///
    /// MariaDB lists a package twice, as PACKAGE and as PACKAGE BODY, and
    /// gives no parameters for it (observed on 10.6 and 11.8.10). It is one
    /// entry, a function as in `objects(in:)`, by the row of its body, where
    /// the code is. A function of the same name goes before it. The server
    /// has the text of a package, and this reader does not ask for it.
    static func routineEntries(
        from rows: [[BerryValue]], parameters: [[BerryValue]], on server: MySQLVersion
    ) throws -> [RoutineEntry] {
        let parametersByID = try Dictionary(grouping: parameters, by: routineID)
        let ordered = rows.filter { !packages.contains($0.text(2) ?? "") }
            + packages.flatMap { type in rows.filter { $0.text(2) == type } }
        var seen = Set<RoutineID>()
        var entries: [RoutineEntry] = []
        for row in ordered {
            let id = try routineID(row)
            guard seen.insert(id).inserted else { continue }
            let isPackage = packages.contains(row.text(2) ?? "")
            // NULL on MariaDB, which knows no other.
            let language = row.text(3) ?? "SQL"
            let length = row.integer(8)
            let gap: RoutineGap? = if isPackage {
                .notSupported
            } else {
                length == nil ? .missingRight(rightToTexts(on: server)) : nil
            }
            let runsAs: RoutineFacts.RunsAs? = switch row.text(4) {
            case "INVOKER": .caller
            case "DEFINER": row.text(5).map { .account($0) }
            default: nil
            }
            let changed = row[7].displayString
            let mark = Self.mark(changed: changed, length: length, now: row[9].displayString)
            entries.append(RoutineEntry(
                id: id,
                facts: RoutineFacts(
                    language: language,
                    signature: isPackage ? nil : signature(parametersByID[id] ?? [], isFunction: id.kind == .function),
                    runsAs: runsAs, settings: settings(mode: row.text(6)), events: []
                ),
                mark: mark, changedAt: moment(changed), textBytes: length.flatMap { Int(exactly: $0) }, isRebuilt: mark == nil, gap: gap
            ))
        }
        return entries
    }

    /// Of rows of `triggersSQL(where:)`: one for each event of a trigger. A
    /// trigger always runs with the rights of its definer
    /// (https://dev.mysql.com/doc/refman/8.4/en/stored-objects-security.html).
    ///
    /// MariaDB lists the triggers of a table to an account that may write
    /// rows, and without the TRIGGER privilege it gives neither the body nor
    /// the definer (`get_schema_triggers_record` in
    /// https://github.com/MariaDB/server/blob/11.8/sql/sql_show.cc).
    static func triggerEntries(from rows: [[BerryValue]]) throws -> [RoutineEntry] {
        var entries: [RoutineEntry] = []
        var places: [RoutineID: Int] = [:]
        for row in rows {
            guard let schema = row.text(0), let table = row.text(1), let name = row.text(2) else {
                throw DriverError.incompleteCatalogAnswer
            }
            let id = RoutineID(kind: .trigger, name: name, database: schema, table: TableRef(database: schema, name: table))
            let events = [row.text(3).flatMap(TableTrigger.Event.init(rawValue:))].compactMap { $0 }
            if let place = places[id] {
                entries[place].facts.events += events
                continue
            }
            places[id] = entries.count
            let length = row.integer(8)
            let changed = row[7].displayString
            let mark = Self.mark(changed: changed, length: length, now: row[9].displayString)
            entries.append(RoutineEntry(
                id: id,
                facts: RoutineFacts(
                    language: "SQL", runsAs: row.text(5).map { .account($0) }, settings: settings(mode: row.text(6)),
                    timing: row.text(4), events: events
                ),
                mark: mark, changedAt: moment(changed), textBytes: length.flatMap { Int(exactly: $0) }, isRebuilt: mark == nil,
                gap: length == nil ? .missingRight("TRIGGER") : nil
            ))
        }
        return entries
    }

    /// Nil for a change in the second of the reading or later. `LAST_ALTERED`
    /// has whole seconds, so a routine that is dropped and made again within
    /// one has the same time as before (observed on MySQL 8.4.13 and MariaDB
    /// 10.6 and 11.8.10), and the next reading would take it for unchanged.
    ///
    /// The length tells some changes that the time does not, and it comes and
    /// goes with the right to read the text.
    ///
    /// On a replica the time is that of the change on its source, so that a
    /// second change within the same second there can come after a reading
    /// here. With the same length nothing tells it.
    static func mark(changed: String?, length: Int64?, now: String?) -> String? {
        guard let changed, let moment = Double(changed), let now = now.flatMap({ Double($0) }), moment < now.rounded(.down) else { return nil }
        return "\(changed)/\(length.map { String($0) } ?? "-")"
    }

    /// Nil for the zero date, which `UNIX_TIMESTAMP` gives as 0.
    private static func moment(_ changed: String?) -> Date? {
        changed.flatMap { Double($0) }.flatMap { $0 > 0 ? Date(timeIntervalSince1970: $0) : nil }
    }

    /// The server keeps the mode in which the routine was made and runs it in
    /// that one. It also decides what a double quote and a backslash in the
    /// text mean (https://dev.mysql.com/doc/refman/8.4/en/sql-mode.html).
    private static func settings(mode: String?) -> [String] { mode.map { ["sql_mode=\($0)"] } ?? [] }

    /// `rows` are those of one routine. The result of a function has the
    /// position 0
    /// (https://dev.mysql.com/doc/refman/8.4/en/information-schema-parameters-table.html).
    /// Nil when it is not known. The mode IN of a parameter of a function is
    /// left out, since MySQL has no other there and does not take the word.
    static func signature(_ rows: [[BerryValue]], isFunction: Bool) -> String? {
        var parameters: [String] = []
        var result: String?
        for row in rows.sorted(by: { ($0.integer(3) ?? 0) < ($1.integer(3) ?? 0) }) {
            guard let type = row.text(6) else { return nil }
            if isFunction, row.integer(3) == 0 {
                result = type
                continue
            }
            let mode = isFunction && row.text(4) == "IN" ? nil : row.text(4)
            let name = row.text(5).map { name in
                name.allSatisfy { $0.isLetter || $0.isNumber || $0 == "_" || $0 == "$" } ? name : MySQLDialect().quoteIdentifier(name)
            }
            parameters.append([mode, name, type].compactMap { $0 }.joined(separator: " "))
        }
        let list = "(\(parameters.joined(separator: ", ")))"
        return isFunction ? result.map { "\(list) RETURNS \($0)" } : list
    }
}

// MARK: - What an account does not see

extension MySQLIntrospector {
    /// By SHOW GRANTS, which has the privileges of the active roles too:
    /// MySQL adds them to those of the account, MariaDB lists those of the
    /// current role and of the roles in it (`Sql_cmd_show_grants::execute_inner`
    /// in https://github.com/mysql/mysql-server/blob/8.4/sql/sql_show.cc,
    /// `mysql_show_grants` in
    /// https://github.com/MariaDB/server/blob/11.8/sql/sql_acl.cc). The views
    /// of privileges in `information_schema` have those of the account alone.
    ///
    /// A server that runs without its grant tables refuses the statement. Then
    /// no right is known, and more is said to be missing than is.
    private func listGaps(in names: [String]?, of scope: SchemaScope, version: String) async throws -> [RoutineGap] {
        let server = MySQLVersion(version)
        var rights = MySQLAccountRights(version: version)
        if !server.isMariaDB {
            // No row where the server has no such setting.
            let revokes = try await connection.queryAll("SHOW GLOBAL VARIABLES LIKE 'partial_revokes'").first?.text(1)
            rights.hasPartialRevokes = revokes?.uppercased() == "ON"
        }
        do {
            for row in try await connection.queryAll("SHOW GRANTS") { rights.readGrant(row.text(0) ?? "") }
        } catch DriverError.queryFailed(_, _?, _) {}
        var gaps = Self.listGaps(of: rights, in: names, on: server)
        if gaps.isEmpty, rights.canBeDenied {
            let seesEverything = try await catalogFacts(scope: scope).seesEverything
            if !seesEverything { gaps.append(.missingRight(nil)) }
        }
        return gaps
    }

    /// Any privilege for routines on a whole database lists every routine of
    /// it, and SELECT does so on the whole server alone
    /// (https://dev.mysql.com/doc/refman/8.4/en/information-schema-routines-table.html,
    /// and `store_schema_proc` in
    /// https://github.com/MariaDB/server/blob/11.8/sql/sql_show.cc). An
    /// account without any right on a routine gets no row for it, and one
    /// without TRIGGER on a table none for its triggers (observed on MySQL
    /// 8.4.13 and MariaDB 10.6 and 11.8.10). Whether a text can be read is
    /// said of each routine.
    ///
    /// - Parameter names: nil for every database.
    static func listGaps(of rights: MySQLAccountRights, in names: [String]?, on server: MySQLVersion) -> [RoutineGap] {
        let ofRoutines: Set<String> = ["EXECUTE", "CREATE ROUTINE", "ALTER ROUTINE", "SHOW CREATE ROUTINE"]
        var gaps: [RoutineGap] = []
        if !rights.hasAny(of: ofRoutines.union(["SELECT", "SHOW_ROUTINE"]), orOf: ofRoutines, in: names) {
            gaps.append(.missingRight(rightToTexts(on: server)))
        }
        if !rights.hasAny(of: ["TRIGGER"], orOf: ["TRIGGER"], in: names) { gaps.append(.missingRight("TRIGGER")) }
        return gaps
    }

    /// What gives an account the text of routines that are not its own.
    /// SHOW_ROUTINE came with MySQL 8.0.20 (it is in `sql/auth` of that release
    /// and not of 8.0.19), SHOW CREATE ROUTINE with MariaDB 11.3
    /// (https://mariadb.com/kb/en/show-create-procedure/). SELECT on
    /// `mysql.proc` does it on every MariaDB, so also on one that puts a
    /// number of MySQL before its own. MySQL has that table up to 5.7.
    static func rightToTexts(on server: MySQLVersion) -> String? {
        if server.isOther { return nil }
        if server.isMariaDB { return (server.major, server.minor) >= (11, 3) ? "SHOW CREATE ROUTINE" : "SELECT ON mysql.proc" }
        if let release = server.release, release >= (8, 0, 20) { return "SHOW_ROUTINE" }
        return server.major >= 8 ? "SELECT" : "SELECT ON mysql.proc"
    }
}
