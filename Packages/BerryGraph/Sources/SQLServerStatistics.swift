import BerryCore
import BerryDriverKit
import BerryStore
import Foundation

/// Reads the sizes, identity columns and index use of a SQL Server database.
///
/// A statement that is refused costs only the numbers that depend on it, which
/// are then nil, with a gap for the check that needs them. Sizes and identity
/// columns come from catalog views, which show a table to every account that
/// may use it. The start of the server and the use of indexes need a right.
///
/// A schema change of another session locks the rows of its table in the
/// catalog until its transaction ends. The statements read past such rows
/// (https://learn.microsoft.com/en-us/sql/t-sql/queries/hints-transact-sql-table#readpast)
/// and say which tables these are of, by the rows that are there whether locked
/// or not. No number and no name of a table, column or index is taken from
/// those, only the schema of a table and whether it is in memory. Nothing is
/// told of a table in change but that it was not read. Functions of the server
/// wait for it all the same, so each later statement leaves it out.
///
/// That may not find a table or index that is being dropped, since NOLOCK does
/// not see a row that is being deleted either.
///
/// That works for an account that sees all metadata, such as `db_owner`. For
/// others the server looks up the rights on each table and waits, whatever the
/// statement says (observed on SQL Server 2022), so nothing is read until the
/// change is over. The same goes for the sizes and the use of indexes, for
/// every account, while a TRUNCATE of a single partition is open (observed on
/// SQL Server 2019 and 2022).
enum SQLServerStatistics {
    typealias Answer = StatsHarvester.Answer
    private static let checks: [Finding.Check] = [.keyNearLimit, .indexIdle]

    /// - Parameter limit: how long the statement it is given may take. The
    ///   driver has no limit of its own, and ends a statement when its task is
    ///   cancelled.
    static func harvest(
        profileID: UUID, connection: any DriverConnection, scope: SchemaScope, now: Date,
        within limit: @escaping @Sendable (_ sql: String) -> Duration = { _ in MetadataConnections.statementTimeout }
    ) async -> StatsReading {
        var asking = Asking(connection: connection, limit: limit)
        let facts = await asking.answer(to: factsSQL)
        let server = Server(facts.rows.first ?? [:])
        // It alone says which tables there are.
        let tables = await asking.answer(to: tablesSQL(condition(on: scope), server))
        guard !tables.rows.isEmpty else { return StatsReading(gaps: StatsHarvester.gaps(tables.refusal, in: checks)) }

        var answers = Answers(tables: tables.rows)
        answers.keys = await asking.answer(to: identitiesSQL(leavingOut: asking.inChange))
        if let sizing = connection as? any AllTableSizesExpressing {
            answers.sizes = await asking.answer(to: sizing.tableSizesSQL(leavingOut: asking.inChange))
        }
        // Without the settings nobody knows whether a counter means anything,
        // and without the partitions whether an index is the one of before.
        let unknown: Evidence.Reason? = server.isKnown ? nil : .notGiven
        if let missing = facts.refusal ?? unknown ?? answers.sizes.refusal {
            answers.uses = Answer(refusal: missing)
        } else {
            answers.indexes = await asking.answer(to: indexesSQL(leavingOut: asking.inChange))
            answers.start = await asking.answer(to: startSQL(server), right: server.right)
            answers.uses = await asking.answer(to: usesSQL(server, leavingOut: asking.inChange), right: server.right)
        }
        answers.changing = asking.changing
        return reading(server, answers, profileID: profileID, now: now)
    }

    /// Asks one statement after the other and keeps which tables another
    /// session was changing.
    private struct Asking {
        let connection: any DriverConnection
        let limit: @Sendable (_ sql: String) -> Duration
        var changing: Set<Int64> = []
        /// Sorted, so that a statement has one text.
        var inChange: [Int64] { changing.sorted() }
        /// The server can refuse a list of many thousand values
        /// (https://learn.microsoft.com/en-us/sql/t-sql/language-elements/in-transact-sql).
        private static let mostInChange = 1_000

        mutating func answer(to sql: String, right: String? = nil) async -> Answer {
            guard changing.count <= Self.mostInChange else { return Answer(refusal: .tookTooLong) }
            var answer = await ask(sql, right: right)
            // Rows moved while NOLOCK read them. The documentation says to ask
            // again
            // (https://learn.microsoft.com/en-us/sql/t-sql/queries/hints-transact-sql-table#readuncommitted).
            if answer.code == 601 { answer = await ask(sql, right: right) }
            changing.formUnion(answer.rows.filter { $0["in_change"] == "1" }.compactMap { StatsHarvester.integer($0["object_id"]) })
            return answer
        }

        private func ask(_ sql: String, right: String?) async -> Answer {
            let connection = connection
            let answer = try? await boundedResult(within: limit(sql)) {
                await StatsHarvester.answerInOwnScope(to: sql, connection, right: right)
            }
            return answer ?? Answer(refusal: .tookTooLong)
        }
    }

    /// The rows name a table by its `object_id`.
    struct Answers {
        var tables: [[String: String]]
        var keys = Answer(), sizes = Answer(refusal: .notGiven), indexes = Answer(), start = Answer(), uses = Answer()
        /// The tables that another session was changing.
        var changing: Set<Int64> = []
    }

    /// What the statements and the meaning of their answers depend on.
    struct Server {
        /// The major version, `Int64.max` for SQL Database, SQL Managed
        /// Instance and SQL database in Fabric: they say 12 and have what the
        /// newest server has
        /// (https://learn.microsoft.com/en-us/sql/t-sql/functions/serverproperty-transact-sql).
        /// Nil when it is not known.
        let version: Int64?
        /// The right to read the views of the server's state, by
        /// https://learn.microsoft.com/en-us/sql/relational-databases/system-dynamic-management-objects/sys-dm-db-index-usage-stats-transact-sql.
        /// In the smaller tiers of SQL Database the one of the database is not
        /// enough, and the role is in each of them.
        let right: String
        let readAt: Int64?
        let isReadOnly: Bool
        /// The counters of a database go away when it closes, which it then
        /// does with its last connection.
        let isAutoClose: Bool
        /// Whether the server said all of this.
        let isKnown: Bool

        init(_ facts: [String: String]) {
            let edition = StatsHarvester.integer(facts["edition"]) ?? 0, major = StatsHarvester.integer(facts["version"])
            version = [5, 8, 12].contains(edition) ? .max : major
            right = switch edition {
            case 5, 12: "VIEW DATABASE STATE / ##MS_ServerStateReader##"
            case 8: "VIEW SERVER STATE"
            default: (major ?? 0) >= 16 ? "VIEW SERVER PERFORMANCE STATE" : "VIEW SERVER STATE"
            }
            readAt = StatsHarvester.integer(facts["read_at"])
            isReadOnly = facts["updateability"] == "READ_ONLY"
            isAutoClose = facts["auto_close"] == "1"
            isKnown = version != nil && facts["updateability"] != nil && facts["auto_close"] != nil
        }

        func isAtLeast(_ major: Int64) -> Bool { version.map { $0 >= major } ?? false }
    }

    // MARK: - Mapping rows to records

    /// One record for each table in the scope that nobody was changing.
    ///
    /// An index that nothing used since its counters began has no row in the
    /// view and 0 here. One that the view never lists, which are those of a
    /// memory-optimized table, spatial and XML ones, has no counter at all.
    static func reading(_ server: Server, _ answers: Answers, profileID: UUID, now: Date) -> StatsReading {
        func id(_ row: [String: String]) -> Int64? { StatsHarvester.integer(row["object_id"]) }
        func ofTables(_ answer: Answer) -> [Int64: [[String: String]]] { Dictionary(grouping: answer.rows) { id($0) ?? 0 } }
        func total(_ column: String, of rows: [[String: String]]) -> Int64? {
            let numbers = rows.map { StatsHarvester.integer($0[column]) }
            return numbers.isEmpty || numbers.contains(nil) ? nil : numbers.reduce(0) { $0 + ($1 ?? 0) }
        }
        let wanted = answers.tables.filter { $0["in_scope"] == "1" }
        let tables = wanted.filter { row in id(row).map { !answers.changing.contains($0) } ?? false }
        let keys = ofTables(answers.keys), sizes = ofTables(answers.sizes)
        let indexes = ofTables(answers.indexes), uses = ofTables(answers.uses)
        let whyNoUse = answers.uses.refusal ?? answers.indexes.refusal
        let startedAt = server.isAutoClose ? nil : StatsHarvester.integer(answers.start.rows.first?["started_at"])

        var reading = StatsReading()
        reading.areSizesRefused = answers.sizes.refusal != nil
        var tablesWithoutNumbers = 0
        var counters: [Int: [String: SchemaIndexCounters]] = [:]
        for row in tables {
            guard let table = id(row), let schema = row["schemaname"], let name = row["relname"] else { continue }
            let parts = sizes[table] ?? []
            var record = SchemaStatsRecord(
                profileID: profileID, database: schema, name: name,
                rows: total("n_rows", of: parts.filter { $0["index_id"] == "0" || $0["index_id"] == "1" }),
                sizeBytes: total("size_bytes", of: parts), updatedAt: now
            )
            var health = SchemaTableHealth(keys: answers.keys.refusal == nil ? [] : nil)
            if let column = keys[table]?.first {
                health.keys = identityUse(column).map { [$0] }
                if health.keys == nil { tablesWithoutNumbers += 1 }
            }
            if whyNoUse == nil, row["in_memory"] == "0" {
                for index in indexes[table] ?? [] {
                    func isOfIndex(_ row: [String: String]) -> Bool { row["index_id"] == index["index_id"] }
                    let use = uses[table]?.first(where: isOfIndex)
                    func count(_ column: String) -> Int64 { StatsHarvester.integer(use?[column]) ?? 0 }
                    let seeks = count("seeks"), scans = count("scans"), lookups = count("lookups")
                    let last = server.isAutoClose ? nil : StatsHarvester.integer(use?["last_use"])
                    if !server.isAutoClose {
                        record.seqScan = (record.seqScan ?? 0) + scans
                        record.idxScan = (record.idxScan ?? 0) + seeks + lookups
                        // The primary has its own reads, and a heap has no
                        // index whose counters could say so.
                        if let last, !server.isReadOnly { health.lastRead = max(health.lastRead ?? last, last) }
                    }
                    // A heap has a row and no name.
                    guard let indexName = index["indexrelname"] else { continue }
                    counters[reading.rows.count, default: [:]][indexName] = SchemaIndexCounters(
                        idxScan: seeks + scans + lookups, countsSince: startedAt,
                        oid: StatsHarvester.integer(parts.first(where: isOfIndex)?["partition_id"]),
                        isCounted: server.isAutoClose ? false : nil, isOnStandby: server.isReadOnly ? true : nil, lastScan: last,
                        isStartLoose: true
                    )
                }
            }
            record.health = health
            reading.rows.append(record)
        }
        StatsHarvester.store(counters, in: &reading.rows)

        let unread = wanted.count - tables.count
        guard !reading.rows.isEmpty else {
            return StatsReading(gaps: unread > 0 ? StatsHarvester.gaps(.tookTooLong, in: checks) : [])
        }
        reading.leavesOutTables = unread > 0
        // With a time of the clock each index without its start would no longer
        // be watched. Where the server does not count that is meant.
        if startedAt != nil || server.isAutoClose {
            reading.countedAt = server.readAt.map { Date(timeIntervalSince1970: TimeInterval($0)) }
        }
        let notCounting: Evidence.Reason? = server.isAutoClose ? .serverDoesNotCount("AUTO_CLOSE = ON") : nil
        let noStart: Evidence.Reason? = startedAt == nil ? answers.start.refusal ?? .notGiven : nil
        let whole: [(check: Finding.Check, reason: Evidence.Reason?)] = [
            (.keyNearLimit, answers.keys.refusal), (.indexIdle, whyNoUse ?? notCounting ?? noStart),
        ]
        for (check, reason) in whole {
            // It is for all tables.
            if let reason {
                reading.gaps.append(FindingGap(check: check, reason: reason))
                continue
            }
            if unread > 0 { reading.gaps.append(FindingGap(check: check, reason: .tookTooLong, tables: unread)) }
            if check == .keyNearLimit, tablesWithoutNumbers > 0 {
                reading.gaps.append(FindingGap(check: check, reason: .notGiven, tables: tablesWithoutNumbers))
            }
        }
        return reading
    }

    /// The numbers of an identity column, by its row of `identitiesSQL`. One
    /// that counts down ends at the lowest number of its type.
    static func identityUse(_ row: [String: String]) -> SchemaKeyUse? {
        guard let column = row["column_name"], let name = row["column_type"], let first = KeyCounters.number(row["first_value"]),
              let step = KeyCounters.number(row["step"]) else { return nil }
        let digits = row["digits"] ?? ""
        let isDecimal = name == "decimal" || name == "numeric"
        // TINYINT of SQL Server is from 0 to 255
        // (https://learn.microsoft.com/en-us/sql/t-sql/data-types/int-bigint-smallint-and-tinyint-transact-sql).
        let range = isDecimal ? "numeric(\(digits))" : name == "tinyint" ? "tinyint unsigned" : name
        guard let held = KeyCounters.numbers(of: range) else { return nil }
        let last = KeyCounters.number(row["last_value"])
        return SchemaKeyUse(
            column: column, type: isDecimal ? "\(name)(\(digits), 0)" : name, last: last, first: first,
            limit: step > 0 ? held.upperBound : held.lowerBound, isCycling: false, unknown: last == nil ? .neverUsed : nil
        )
    }

    // MARK: - Statements

    /// `sys` and `INFORMATION_SCHEMA` are the server's own schemas.
    private static func condition(on scope: SchemaScope) -> String {
        switch scope {
        case .allUserSchemas: return "s.name NOT IN ('sys', 'INFORMATION_SCHEMA')"
        case .schemas(let names):
            guard !names.isEmpty else { return "1 = 0" }
            return "s.name IN (" + names.map(SQLQuoting.unicode).joined(separator: ", ") + ")"
        }
    }

    /// The time `column` in whole seconds since 1970. The views give the local
    /// time of the server. Only since SQL Server 2022, version 16, does it name
    /// its time zone
    /// (https://learn.microsoft.com/en-us/sql/t-sql/functions/current-timezone-id-transact-sql).
    /// Before that the present offset is taken, so with a change of the clocks
    /// the start of the server seems to be another one and the index use is
    /// watched anew. `DATEDIFF` gives an `int`, which seconds since 1970 exceed
    /// in 2038.
    private static func secondsSQL(_ column: String, _ server: Server) -> String {
        let local = server.isAtLeast(16) ? "\(column) AT TIME ZONE CURRENT_TIMEZONE_ID()" : "SYSDATETIMEOFFSET()"
        return """
            (CONVERT(bigint, DATEDIFF(MINUTE, '19700101', \(column))) - DATEPART(TZOFFSET, \(local))) * 60 + DATEPART(SECOND, \(column))
            """
    }

    /// An account without rights may read these (tried on SQL Server 2022 and
    /// 2025). `Updateability` tells a read-only replica too
    /// (https://learn.microsoft.com/en-us/azure/azure-sql/database/read-scale-out#verify-that-a-connection-is-to-a-read-only-replica).
    static let factsSQL = """
        SELECT PARSENAME(CONVERT(nvarchar(128), SERVERPROPERTY('ProductVersion')), 4) AS version,
               CONVERT(int, SERVERPROPERTY('EngineEdition')) AS edition,
               CONVERT(bigint, DATEDIFF(MINUTE, '19700101', SYSUTCDATETIME())) * 60 + DATEPART(SECOND, SYSUTCDATETIME()) AS read_at,
               CONVERT(nvarchar(60), DATABASEPROPERTYEX(DB_NAME(), 'Updateability')) AS updateability,
               (SELECT CONVERT(int, is_auto_close_on) FROM sys.databases WHERE database_id = DB_ID()) AS auto_close
        """

    /// The rows that another session has locked, too. They are only compared
    /// with those that are read.
    private static let locked = " WITH (NOLOCK)"
    private static let committed = " WITH (READPAST)"

    private static func isNot(in objectIDs: [Int64], _ column: String) -> String? {
        objectIDs.isEmpty ? nil : "\(column) NOT IN (\(objectIDs.map(String.init).joined(separator: ", ")))"
    }

    /// Tables outside of the scope only when another session changes them.
    ///
    /// Memory-optimized tables came with SQL Server 2014, version 12
    /// (https://learn.microsoft.com/en-us/sql/relational-databases/system-catalog-views/sys-tables-transact-sql).
    private static func tablesSQL(_ condition: String, _ server: Server) -> String {
        """
        SELECT t.object_id, s.name AS schemaname, c.name AS relname,
               \(server.isAtLeast(12) ? "CONVERT(int, t.is_memory_optimized)" : "0") AS in_memory,
               CASE WHEN \(condition) THEN 1 ELSE 0 END AS in_scope, CASE WHEN c.object_id IS NULL THEN 1 ELSE 0 END AS in_change
        FROM sys.tables t\(locked) JOIN sys.schemas s\(locked) ON s.schema_id = t.schema_id
        LEFT JOIN sys.tables c\(committed) ON c.object_id = t.object_id
        WHERE \(condition) OR c.object_id IS NULL
        """
    }

    /// The view has a table only for an account that may use it
    /// (https://learn.microsoft.com/en-us/sql/relational-databases/system-catalog-views/sys-identity-columns-transact-sql).
    /// `last_value` is NULL until a number is given out (observed on SQL Server
    /// 2022). The values are `sql_variant`. An identity column has no digits
    /// after the point
    /// (https://learn.microsoft.com/en-us/sql/t-sql/statements/create-table-transact-sql-identity-property).
    private static func identitiesSQL(leavingOut objectIDs: [Int64]) -> String {
        """
        SELECT e.object_id, c.name AS column_name, TYPE_NAME(c.system_type_id) AS column_type, CONVERT(int, c.precision) AS digits,
               CONVERT(varchar(40), CONVERT(decimal(38, 0), c.seed_value)) AS first_value,
               CONVERT(varchar(40), CONVERT(decimal(38, 0), c.increment_value)) AS step,
               CONVERT(varchar(40), CONVERT(decimal(38, 0), c.last_value)) AS last_value,
               CASE WHEN c.object_id IS NULL THEN 1 ELSE 0 END AS in_change
        FROM sys.identity_columns e\(locked) LEFT JOIN sys.identity_columns c\(committed) ON c.object_id = e.object_id\
        \(isNot(in: objectIDs, "e.object_id").map { "\nWHERE \($0)" } ?? "")
        """
    }

    /// The counters began with the server or later: they also go away when the
    /// database is detached or closed, and nothing says when that was
    /// (https://learn.microsoft.com/en-us/sql/relational-databases/system-dynamic-management-objects/sys-dm-db-index-usage-stats-transact-sql).
    private static func startSQL(_ server: Server) -> String {
        "SELECT \(secondsSQL("sqlserver_start_time", server)) AS started_at FROM sys.dm_os_sys_info"
    }

    /// One row for each index and heap that the view of their use can count:
    /// heaps, trees and columnstore indexes.
    ///
    /// `index_id` is given again to the next index once one is dropped, and
    /// the number of a partition is not. A rebuild changes that as well
    /// (observed on SQL Server 2022), and the index is then watched anew.
    private static func indexesSQL(leavingOut objectIDs: [Int64]) -> String {
        """
        SELECT e.object_id, e.index_id, c.name AS indexrelname, CASE WHEN c.object_id IS NULL THEN 1 ELSE 0 END AS in_change
        FROM sys.indexes e\(locked) LEFT JOIN sys.indexes c\(committed) ON c.object_id = e.object_id AND c.index_id = e.index_id
        WHERE e.type IN (0, 1, 2, 5, 6) AND e.is_disabled = 0 AND e.is_hypothetical = 0\
        \(isNot(in: objectIDs, "e.object_id").map { " AND \($0)" } ?? "")
        """
    }

    /// What the server does for itself, such as the reading for statistics, is
    /// in columns of its own that are not read here. A MAX over a NULL makes
    /// the server send a warning.
    ///
    /// The view asks a function about each table, which waits for one in
    /// change. As a CASE the condition is tried before that, and as a plain one
    /// after it (observed on SQL Server 2022).
    private static func usesSQL(_ server: Server, leavingOut objectIDs: [Int64]) -> String {
        """
        SELECT u.object_id, u.index_id, u.user_seeks AS seeks, u.user_scans AS scans, u.user_lookups AS lookups,
               \(secondsSQL("l.at", server)) AS last_use
        FROM sys.dm_db_index_usage_stats u
        OUTER APPLY (
            SELECT MAX(v.at) AS at FROM (VALUES (u.last_user_seek), (u.last_user_scan), (u.last_user_lookup)) v(at) WHERE v.at IS NOT NULL
        ) l
        WHERE u.database_id = DB_ID()\(isNot(in: objectIDs, "u.object_id").map { " AND CASE WHEN \($0) THEN 1 ELSE 0 END = 1" } ?? "")
        """
    }
}
