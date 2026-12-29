import BerryDriverKit
import BerryStore
import Foundation

/// How far the counters behind the keys of tables have come, from what the
/// server keeps about them. No row is read.
enum KeyCounters {
    /// The numbers that fit a column of whole numbers, or of `numeric` with a
    /// precision. Nil for another type.
    /// - Parameter type: as `format_type` of PostgreSQL or `COLUMN_TYPE` of
    ///   MySQL and MariaDB writes it.
    static func numbers(of type: String) -> ClosedRange<Decimal>? {
        let words = type.lowercased().split { "(), ".contains($0) }
        guard let name = words.first else { return nil }
        let bits: Int
        switch name {
        case "tinyint": bits = 8
        case "smallint": bits = 16
        case "mediumint": bits = 24
        case "int", "integer": bits = 32
        case "bigint": bits = 64
        case "numeric":
            guard words.count > 1, let precision = Int(words[1]) else { return nil }
            let digits = precision - (words.count > 2 ? Int(words[2]) ?? 0 : 0)
            // A `Decimal` holds 38 digits, and no sequence gives a number of
            // more than 19.
            guard digits <= 38 else { return nil }
            let most = pow(Decimal(10), max(0, digits)) - 1
            return (-most)...most
        default: return nil
        }
        if words.contains("unsigned") { return 0...(pow(Decimal(2), bits) - 1) }
        let half = pow(Decimal(2), bits - 1)
        return (-half)...(half - 1)
    }

    static func number(_ text: String?) -> Decimal? {
        text.flatMap { Decimal(string: $0, locale: numberLocale) }
    }

    private static let numberLocale = Locale(identifier: "en_US_POSIX")

    // MARK: PostgreSQL

    /// A key that takes its numbers from a sequence, by a row of
    /// `sequencesSQL` with the `last_value` of `lastValuesSQL`. The column can hold fewer numbers than the sequence
    /// gives, and only a sequence that ends before the column does starts
    /// again by itself.
    static func sequenceUse(_ row: [String: String]) -> SchemaKeyUse? {
        guard let column = row["column_name"], let type = row["column_type"], let step = number(row["step"]),
              let least = number(row["min_value"]), let most = number(row["max_value"]) else { return nil }
        let held = numbers(of: row["base_type"] ?? type) ?? least...most
        let isRising = step > 0
        let last = number(row["last_value"])
        return SchemaKeyUse(
            column: column, type: type, last: last, first: isRising ? least : most,
            limit: isRising ? min(most, held.upperBound) : max(least, held.lowerBound),
            isCycling: row["cycles"] == "yes" && (isRising ? most <= held.upperBound : least >= held.lowerBound),
            unknown: last == nil ? row["unknown"].flatMap(SchemaKeyUse.Unknown.init(rawValue:)) : nil
        )
    }

    /// The sequence behind each column that has one: the one its default
    /// calls or that of an identity, and otherwise one that belongs to it,
    /// which an application can call by itself
    /// (https://www.postgresql.org/docs/current/catalog-pg-depend.html).
    ///
    /// `unknown` says why there will be no last value: for want of a right, or
    /// for an unlogged sequence on a standby
    /// (https://www.postgresql.org/docs/current/view-pg-sequences.html).
    ///
    /// - Parameters:
    ///   - condition: on the schema of the table, `n.nspname`.
    ///   - leavesOutPartitions: a partition has the default of its table.
    static func sequencesSQL(_ condition: String, leavesOutPartitions: Bool) -> String {
        """
        SELECT n.nspname AS schemaname, c.relname, a.attname AS column_name, format_type(a.atttypid, a.atttypmod) AS column_type,
               CASE WHEN t.typtype = 'd' THEN format_type(t.typbasetype, t.typtypmod) END AS base_type,
               q.seqmin AS min_value, q.seqmax AS max_value, q.seqincrement AS step, CASE WHEN q.seqcycle THEN 'yes' END AS cycles,
               sn.nspname AS sequence_schema, s.relname AS sequence_name,
               CASE WHEN NOT has_sequence_privilege(q.seqrelid, 'USAGE, SELECT') THEN 'noRight'
                    WHEN s.relpersistence = 'u' AND pg_is_in_recovery() THEN 'onStandby' END AS unknown
        FROM (
            SELECT DISTINCT ON (relid, attnum) relid, attnum, seqid
            FROM (
                SELECT refobjid AS relid, refobjsubid AS attnum, objid AS seqid, CASE deptype WHEN 'i' THEN 0 ELSE 2 END AS place
                FROM pg_catalog.pg_depend
                WHERE classid = 'pg_catalog.pg_class'::regclass AND refclassid = 'pg_catalog.pg_class'::regclass
                  AND deptype IN ('a', 'i') AND refobjsubid > 0
                UNION ALL
                SELECT f.adrelid, f.adnum, d.refobjid, 1
                FROM pg_catalog.pg_depend d JOIN pg_catalog.pg_attrdef f ON f.oid = d.objid
                WHERE d.classid = 'pg_catalog.pg_attrdef'::regclass AND d.refclassid = 'pg_catalog.pg_class'::regclass
            ) named
            WHERE seqid IN (SELECT seqrelid FROM pg_catalog.pg_sequence)
            ORDER BY relid, attnum, place, seqid
        ) k
        JOIN pg_catalog.pg_sequence q ON q.seqrelid = k.seqid
        JOIN pg_catalog.pg_class s ON s.oid = k.seqid JOIN pg_catalog.pg_namespace sn ON sn.oid = s.relnamespace
        JOIN pg_catalog.pg_class c ON c.oid = k.relid JOIN pg_catalog.pg_namespace n ON n.oid = c.relnamespace
        JOIN pg_catalog.pg_attribute a ON a.attrelid = k.relid AND a.attnum = k.attnum
        JOIN pg_catalog.pg_type t ON t.oid = a.atttypid
        WHERE \(condition)\(leavesOutPartitions ? " AND NOT c.relispartition" : "")
        ORDER BY k.relid, k.attnum
        """
    }

    /// The last values of the named sequences. NULL for one that was not used
    /// since it was made or set with RESTART, wherever that was.
    ///
    /// Reading a value takes a lock on the sequence and keeps it until the
    /// transaction ends (`lock_and_open_sequence` in
    /// https://github.com/postgres/postgres/blob/REL_18_STABLE/src/backend/commands/sequence.c).
    /// 20,001 at once fill the lock table of a server with the default
    /// settings, which all sessions share. The names have to stand in the
    /// condition: a join reads, and locks, every sequence of the database
    /// (observed on 14 and 18).
    static func lastValuesSQL(of sequences: [(schema: String, name: String)]) -> String {
        let namesOfSchema = Dictionary(grouping: sequences, by: \.schema).sorted { $0.key < $1.key }
        let conditions = namesOfSchema.map { schema, sequences in
            let names = sequences.map { SQLQuoting.postgres($0.name) }.joined(separator: ", ")
            return "(schemaname = \(SQLQuoting.postgres(schema)) AND sequencename IN (\(names)))"
        }
        return "SELECT schemaname, sequencename, last_value FROM pg_catalog.pg_sequences WHERE " + conditions.joined(separator: " OR ")
    }

    // MARK: MySQL and MariaDB

    /// The key that the server numbers in a table, by its row of
    /// `autoIncrementSQL`. Nil when the counter cannot be told: for a table
    /// whose number of rows is not known, for a type of other numbers, and for
    /// MyISAM where the column is not the first one of its index. That one is
    /// numbered within the columns before it, and the server gives 1 for the
    /// table (observed on MySQL 8.4.13 and MariaDB 11.8.10).
    ///
    /// From 8.0 on MySQL gives both numbers as they were when somebody first
    /// looked at the table, for as long as `information_schema_stats_expiry`
    /// says, a day by default
    /// (https://dev.mysql.com/doc/refman/8.4/en/information-schema-optimization.html).
    /// So a key can be further than this says, and one of a table that was
    /// empty then is still `neverUsed` after rows came in. ANALYZE TABLE ends
    /// that, but the number it leaves can be cut (`isCut`). MariaDB has no such
    /// setting and gives the present numbers.
    ///
    /// - Parameters:
    ///   - next: `AUTO_INCREMENT`, the number that comes next. For a table
    ///     without a row it is 1, or NULL for InnoDB on MySQL (observed on
    ///     8.4.13).
    ///   - rows: `TABLE_ROWS`.
    ///   - isLookedUp: whether both are of `currentNumbersSQL`.
    static func autoIncrementUse(
        _ row: [String: String], next: String?, rows: Int64?, isLookedUp: Bool = false
    ) -> SchemaKeyUse? {
        guard let column = row["column_name"], let type = row["column_type"], let limit = numbers(of: type)?.upperBound else { return nil }
        guard let next = number(next), next > 1 else {
            guard rows == 0 else { return nil }
            return SchemaKeyUse(
                column: column, type: type, first: 1, limit: limit, isCycling: false, unknown: .neverUsed, isLookedUp: isLookedUp
            )
        }
        // MariaDB 11.8.10 gives 129 for a TINYINT that ends with 127.
        return SchemaKeyUse(
            column: column, type: type, last: min(next - 1, limit), first: 1, limit: limit, isCycling: false, isLookedUp: isLookedUp
        )
    }

    /// Whether `AUTO_INCREMENT` in `table` may stand for a higher number. What
    /// MySQL keeps of it ends at the highest signed BIGINT: for a BIGINT
    /// UNSIGNED key at 17000000000000000000 the first look at the table gives
    /// 17000000000000000001, and each one after it, or after ANALYZE TABLE,
    /// 9223372036854775807 (observed on 8.4.13). Half of the numbers would
    /// then seem to be left where 8% are.
    ///
    /// - Parameters:
    ///   - table: a row of TABLES with `next_number` and `version`.
    ///   - column: its row of `autoIncrementSQL`.
    static func isCut(_ table: [String: String], column: [String: String]) -> Bool {
        let version = MySQLVersion(table["version"])
        guard version.major >= 8, !version.isMariaDB, !version.isOther, number(table["next_number"]) == Decimal(Int64.max),
              let most = column["column_type"].flatMap(numbers(of:))?.upperBound else { return false }
        return most > Decimal(Int64.max)
    }

    /// For how many seconds MySQL keeps the numbers of TABLES. With 0 it looks
    /// them up and leaves what it keeps as it is, also in a read-only
    /// transaction (observed on 8.4.13). A SET_VAR hint does not change it
    /// (https://dev.mysql.com/doc/refman/8.4/en/server-system-variables.html#sysvar_information_schema_stats_expiry).
    /// The session variable needs no right
    /// (https://dev.mysql.com/doc/refman/8.4/en/system-variable-privileges.html).
    static let expiryQuery = "SELECT @@SESSION.information_schema_stats_expiry AS kept_for"

    static func settingExpiry(to seconds: Int64) -> String {
        "SET SESSION information_schema_stats_expiry = \(seconds)"
    }

    /// The numbers of the named tables, to be read while the expiry is 0.
    /// `kept_for` tells whether it was: behind a proxy the statement can reach
    /// another session than the setting did.
    static func currentNumbersSQL(of tables: [(schema: String, name: String)]) -> String {
        let namesOfSchema = Dictionary(grouping: tables, by: \.schema).sorted { $0.key < $1.key }
        let conditions = namesOfSchema.map { schema, tables in
            let names = tables.map { MySQLStringLiteral.render($0.name) }.joined(separator: ", ")
            return "(TABLE_SCHEMA = \(MySQLStringLiteral.render(schema)) AND TABLE_NAME IN (\(names)))"
        }
        return """
            SELECT TABLE_SCHEMA AS table_schema, TABLE_NAME AS table_name, TABLE_ROWS AS n_rows, AUTO_INCREMENT AS next_number,
                   @@SESSION.information_schema_stats_expiry AS kept_for
            FROM information_schema.TABLES WHERE \(conditions.joined(separator: " OR "))
            """
    }

    /// A table has at most one such column
    /// (https://dev.mysql.com/doc/refman/8.4/en/create-table.html). TABLES
    /// gives a number for a MyISAM table without one as well (observed on
    /// 8.4.13).
    static func autoIncrementSQL(_ condition: String) -> String {
        """
        SELECT TABLE_SCHEMA AS table_schema, TABLE_NAME AS table_name, COLUMN_NAME AS column_name, COLUMN_TYPE AS column_type
        FROM information_schema.COLUMNS WHERE EXTRA LIKE '%auto_increment%' AND \(condition)
        """
    }
}
