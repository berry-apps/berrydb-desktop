import BerryDriverKit
import Foundation

/// The first rows of a table that hold a value, for a person to choose from.
/// The value goes to the server as a parameter, compared so that an index of
/// the column answers as it does for a literal, which it is on a connection
/// that takes no parameters.
public struct RowSearch: Sendable {
    public enum Match: Sendable {
        /// The text is the value of one of the columns.
        case equal(String)
        /// It is a part of a text in one of them. Letters compare as `LIKE` of
        /// the engine compares them, and in any case on PostgreSQL.
        case contains(String)
        case anything
    }

    /// Which connection beside the session's own reads the rows. Both see what
    /// is committed, and neither waits for the user's statements.
    public enum Lane: Sendable {
        /// For a search that an index of the column answers. It waits for no
        /// reading, and beside one it reads the whole table where there is no
        /// such index, as for the second column of a key. SQL Server also
        /// does for a `varchar` and a text with other letters than those of
        /// ASCII, which are compared by a collation of their own.
        case interactive(through: PlanRouter)
        /// Takes its turn on the server, for a search that can read the whole
        /// table.
        case reading
    }

    private let table: TableRef
    private let columns: [String: ColumnInfo]
    private let showing: [String]
    private let sortedBy: [String]
    /// What `Lane.reading` uses, the same as a reading of the whole table.
    var readingLane = BoundedReader.Surroundings()

    /// The rows have the values of `showing`, in that order. An index should
    /// begin with `sortedBy`, since the server sorts the whole table otherwise.
    public init(_ table: TableRef, columns: [ColumnInfo], showing: [String], sortedBy: [String]) {
        self.table = table
        self.columns = Dictionary(columns.map { ($0.name.lowercased(), $0) }) { first, _ in first }
        self.showing = showing
        self.sortedBy = sortedBy
    }

    /// Nil when no column can be compared with the text on this engine. No
    /// statement is recorded in the history.
    ///
    /// Throws `SidePlanRefused.noConnection` where no other connection to the
    /// session's database is to be had, `SideReadTimedOut` when the statement
    /// ran for `limit`, `ValuesNotSendable` when the connection can send the
    /// text in no form, and `CancellationError` when the caller was cancelled,
    /// which also stops the statement on the server.
    public func rows(
        _ match: Match, in names: [String], atMost: Int, on session: Session, lane: Lane, within limit: Duration
    ) async throws -> [[BerryValue]]? {
        let dialect = session.dialect, driver = session.config.driver
        guard let statement = self.statement(match, in: names, atMost: atMost, dialect: dialect, driver: driver) else { return nil }
        let each = statements(match, inEachOf: names, atMost: atMost, dialect: dialect, driver: driver)
        return Array(try await rows(of: statement, orOf: each, on: session, lane: lane, within: limit).prefix(atMost))
    }

    /// `each` has the statements for one column each when `statement` compares
    /// several. They are sent in its place when the server refuses the text
    /// for one of the columns, since another one can hold it. Each has the
    /// time `limit`, without the wait for its turn, of which `onWait` is told
    /// as in `ReadingConnection.rows`.
    func rows(
        of statement: ReadingStatement, orOf each: [ReadingStatement] = [], on session: Session, lane: Lane, within limit: Duration,
        onWait: @escaping @Sendable (Bool) -> Void = { _ in }
    ) async throws -> [[BerryValue]] {
        do {
            return try await read(statement, on: session, lane: lane, within: limit, onWait: onWait)
        } catch let error where Self.meansNoRow(error, driver: session.config.driver) {
            var found: [[BerryValue]] = []
            for statement in each {
                let more = try await self.rows(of: statement, on: session, lane: lane, within: limit, onWait: onWait)
                found += more.filter { row in !found.contains(row) }
            }
            return found
        }
    }

    private func read(
        _ statement: ReadingStatement, on session: Session, lane: Lane, within limit: Duration,
        onWait: @escaping @Sendable (Bool) -> Void
    ) async throws -> [[BerryValue]] {
        let session = session.requiring(database: table.catalog)
        switch lane {
        case .interactive(let router):
            return try await router.rows(of: statement, on: session, timeout: limit)
        case .reading:
            var reading = ReadingConnection(
                session: session, connections: readingLane.connections, turns: readingLane.turns, patience: readingLane.patience
            )
            reading.onWaitForConnection = onWait
            return try await reading.rows(statement, limit: limit, mostBytes: .max, onWait: onWait)
        }
    }

    /// Whether the server refused a text because the character set of the
    /// column cannot hold it, so that no row can. MySQL 8.4.13 and 9.7.4
    /// answer with 3988, and MariaDB 11.8.10 and 13.1.2 with 1267; for a
    /// literal it can also be 1270 or 3854
    /// (https://dev.mysql.com/doc/mysql-errors/8.4/en/server-error-reference.html#error_er_impossible_string_conversion,
    /// https://mariadb.com/docs/server/reference/error-codes/mariadb-error-codes-1200-to-1299/e1267).
    private static func meansNoRow(_ error: any Error, driver: DriverID) -> Bool {
        guard driver == .mysql, case .queryFailed(_, let code?, _)? = error as? DriverError else { return false }
        return [3988, 1267, 1270, 3854].contains(code)
    }

    // MARK: - Statements

    func statement(
        _ match: Match, in names: [String], atMost: Int, dialect: any SQLDialect, driver: DriverID
    ) -> ReadingStatement? {
        switch match {
        case .anything:
            return select(atMost: atMost, dialect: dialect, driver: driver)
        case .equal(let text):
            let compared = names.map(column).filter { Self.canCompare($0, with: text, driver: driver) }
            guard !compared.isEmpty else { return nil }
            return select(atMost: atMost, dialect: dialect, driver: driver) { values in
                compared.map { column in
                    equality(column, ColumnText(catalogType: column.declaredType).typed(text) ?? .text(text), &values, dialect)
                }.joined(separator: " OR ")
            }
        case .contains(let text):
            guard let pattern = dialect.likePattern(text, match: .contains) else { return nil }
            let searched = names.map(column).filter { ReferencedTable.isText($0.declaredType) }
            guard !searched.isEmpty else { return nil }
            // PostgreSQL's LIKE tells capital letters apart.
            let like = driver == .postgres ? "ILIKE" : "LIKE"
            return select(atMost: atMost, dialect: dialect, driver: driver) { values in
                let index = values?.reserve(.text(pattern.text))
                return searched.map { column in
                    let compared = Self.operand(pattern.text, at: index, &values).map(pattern.operand) ?? dialect.likeLiteral(pattern)
                    return "\(dialect.quoteIdentifier(column.name)) \(like) \(compared)"
                }.joined(separator: " OR ")
            }
        }
    }

    /// One for each of several columns, and none when there is only one.
    func statements(
        _ match: Match, inEachOf names: [String], atMost: Int, dialect: any SQLDialect, driver: DriverID
    ) -> [ReadingStatement] {
        guard names.count > 1 else { return [] }
        return names.compactMap { statement(match, in: [$0], atMost: atMost, dialect: dialect, driver: driver) }
    }

    /// The rows with `key`, whose values were read from the server.
    func statement(for key: [String: BerryValue], atMost: Int, dialect: any SQLDialect, driver: DriverID) -> ReadingStatement {
        let parts = key.sorted { $0.key < $1.key }
        return select(atMost: atMost, dialect: dialect, driver: driver) { values in
            parts.map { equality(column($0.key), $0.value, &values, dialect) }.joined(separator: " AND ")
        }
    }

    /// `condition` is written twice: with the places of its parameters, and
    /// without `ReadingValues` as literals.
    private func select(
        atMost: Int, dialect: any SQLDialect, driver: DriverID, where condition: ((inout ReadingValues?) -> String)? = nil
    ) -> ReadingStatement {
        guard let condition else {
            return ReadingStatement(sql: select(nil, atMost: atMost, dialect: dialect), parameters: [], answer: .rows)
        }
        var values: ReadingValues? = ReadingValues(driver: driver), noValues: ReadingValues?
        let sql = select(condition(&values), atMost: atMost, dialect: dialect)
        let parameters = values?.list ?? []
        guard !parameters.isEmpty else { return ReadingStatement(sql: sql, parameters: [], answer: .rows) }
        let literals = select(condition(&noValues), atMost: atMost, dialect: dialect)
        return ReadingStatement(sql: sql, parameters: parameters, answer: .rows, literals: literals)
    }

    private func select(_ condition: String?, atMost: Int, dialect: any SQLDialect) -> String {
        func list(_ names: [String]) -> String { names.map(dialect.quoteIdentifier).joined(separator: ", ") }
        let filter = condition.map { " WHERE \($0)" } ?? ""
        let order = !sortedBy.isEmpty ? " ORDER BY \(list(sortedBy))" : dialect.requiresOrderByForLimit() ? " ORDER BY (SELECT NULL)" : ""
        return "SELECT \(list(showing)) FROM \(dialect.qualifiedName(of: table))\(filter)\(order) \(dialect.limitClause(atMost))"
    }

    /// A column that the catalog did not name has no type.
    private func column(_ name: String) -> ColumnInfo {
        columns[name.lowercased()]
            ?? ColumnInfo(name: name, declaredType: "", isNullable: true, defaultValue: nil, isPrimaryKey: false)
    }

    // MARK: - Comparing

    /// Whether the server compares the column with `text` itself. Several
    /// refuse a text that is no value of the column's type, and the search
    /// with it. A number with more digits than the column keeps would be
    /// rounded to one that can be the key of another row. SQL Server has no
    /// equality for `text` and `ntext`
    /// (https://learn.microsoft.com/en-us/sql/t-sql/language-elements/comparison-operators-transact-sql).
    private static func canCompare(_ column: ColumnInfo, with text: String, driver: DriverID) -> Bool {
        let name = ReadValueExactness.typeName(column.declaredType).trimmingCharacters(in: .whitespaces)
        if driver == .sqlserver, ["text", "ntext"].contains(name) { return false }
        if ReferencedTable.isText(column.declaredType) { return true }
        if driver == .sqlite || driver == .libsql { return name.isEmpty || isKeptBySQLite(text) }
        var type = column.declaredType
        if driver == .sqlserver, ["decimal", "numeric"].contains(name) {
            // The catalog names the digits in the exact type alone, and
            // without them a cast keeps none after the point
            // (https://learn.microsoft.com/en-us/sql/t-sql/data-types/decimal-and-numeric-transact-sql).
            guard let exact = column.exactType, !ReadValueExactness.typeNumbers(exact).isEmpty else { return false }
            type = exact
        }
        // Read by `lc_monetary`, in which a point can stand between thousands
        // (https://www.postgresql.org/docs/current/datatype-money.html).
        if driver == .postgres, name == "money" { return false }
        let input = CellInput(catalogType: type, driver: driver)
        guard input != .text else { return ["uuid", "uniqueidentifier"].contains(name) && UUID(uuidString: text) != nil }
        guard let sent = try? input.sent(text) else { return false }
        guard case .number(let limit) = input, limit.isFloatingPoint else { return true }
        return isKept(sent, inFourBytes: input.isKeptAsFloat)
    }

    /// Whether a floating-point column that holds `number` gives it back: as
    /// it was typed, or as the driver reads the four bytes of a `Float`.
    private static func isKept(_ number: String, inFourBytes: Bool) -> Bool {
        // `NaN` and the infinities.
        guard SQLNumericLiteral.isValid(number), let double = Double(number) else { return true }
        guard inFourBytes else { return NumberLimit.isSame(number, String(double)) }
        guard let float = Float(number) else { return false }
        return NumberLimit.isSame(number, String(float)) || NumberLimit.isSame(number, String(Double(float)))
    }

    /// Whether a column of numbers in SQLite would compare `text` as it is. It
    /// takes a number that is no whole one of 64 bits for a floating-point one
    /// when the first 15 digits agree
    /// (https://www.sqlite.org/datatype3.html#type_affinity).
    private static func isKeptBySQLite(_ text: String) -> Bool {
        let number = text.trimmingCharacters(in: .whitespaces)
        return Int64(number) != nil || isKept(number, inFourBytes: false)
    }

    private func equality(
        _ column: ColumnInfo, _ value: BerryValue, _ values: inout ReadingValues?, _ dialect: any SQLDialect
    ) -> String {
        // A time, bytes and what else the dialect writes in a form of its own
        // stay literals. No text that was typed is among them but a time with
        // an offset for MySQL, of which the digits alone are written.
        let operand = Self.parameter(value, for: column, &values, dialect)
            ?? dialect.literal(value, catalogType: column.declaredType)
        return "\(dialect.quoteIdentifier(column.name)) = \(operand)"
    }

    /// `value` as a parameter that leaves the column as it is: a server that
    /// converts the column to the type of the parameter cannot look the value
    /// up in an index.
    ///
    /// - PostgreSQL takes a value without a type for one of the column's type
    ///   (https://www.postgresql.org/docs/current/typeconv-oper.html), so that
    ///   `character`, `uuid` and an enum compare by their own rules. The
    ///   collation is that of the column, as for a constant
    ///   (https://www.postgresql.org/docs/current/collation.html).
    /// - MySQL and MariaDB compare two texts, or two whole numbers, as they are
    ///   (https://dev.mysql.com/doc/refman/8.4/en/type-conversion.html). A
    ///   decimal needs the cast of `ReadingColumn`.
    /// - SQLite converts a value without an affinity, as a parameter is, by the
    ///   affinity of the column (https://www.sqlite.org/datatype3.html).
    /// - SQL Server converts the side whose type comes later in its order
    ///   (https://learn.microsoft.com/en-us/sql/t-sql/data-types/data-type-precedence-transact-sql),
    ///   and the driver sends `bigint` and `nvarchar`, which come before `int`
    ///   and `varchar`. A number is cast to the type of the column.
    private static func parameter(
        _ value: BerryValue, for column: ColumnInfo, _ values: inout ReadingValues?, _ dialect: any SQLDialect
    ) -> String? {
        guard let driver = values?.driver else { return nil }
        let type = ReadValueExactness.typeName(column.declaredType).trimmingCharacters(in: .whitespaces)
        func number(_ parameter: SQLParameter) -> String? {
            guard let place = values?.add(parameter) else { return nil }
            // An alias type takes no cast.
            guard driver != .sqlserver || numbersOfSQLServer.contains(type) else { return place }
            return ReadingColumn(column, driver: driver).placeholder(place)
        }
        func text(_ text: String) -> String? {
            let index = values?.reserve(.text(text))
            return operand(text, at: index, &values)
        }
        switch value {
        case .int(let whole):
            return number(.int(whole))
        case .decimal(let digits):
            // A number with an exponent is a `float` to SQL Server
            // (https://learn.microsoft.com/en-us/sql/t-sql/data-types/constants-transact-sql).
            let isExact = driver == .sqlserver && !["float", "real"].contains(type)
            return number(.text(isExact ? withoutExponent(digits) : digits))
        case .double(let double) where double.isFinite:
            return number(driver == .sqlserver ? .text(String(double)) : .double(double))
        case .uuid(let id):
            return text(id.uuidString.lowercased())
        case .text(let typed):
            let plain = dialect.literal(value), compared = dialect.literal(value, catalogType: column.declaredType)
            // MySQL has a function for a time with an offset.
            guard compared.hasPrefix(plain), let place = text(typed) else { return nil }
            // The collation by which SQL Server finds one row and no other.
            guard driver != .sqlserver else { return place + String(compared.dropFirst(plain.count)) }
            return ReadingColumn(column, driver: driver).placeholder(place)
        default:
            return nil
        }
    }

    /// The parameter reserved at `index` for `text`, with the type that SQL
    /// Server gives the literal of the dialect: `varchar` of its length for
    /// ASCII, and `varchar(max)` for more than 8,000 bytes
    /// (https://learn.microsoft.com/en-us/sql/t-sql/data-types/constants-transact-sql).
    /// `LIKE` ignores blanks at the end of a `varchar` for such a pattern only
    /// (https://learn.microsoft.com/en-us/sql/t-sql/language-elements/like-transact-sql).
    /// A cast to the length of the column would cut a longer text, which could
    /// then equal the key of another row. Nil without `values`.
    private static func operand(_ text: String, at index: Int?, _ values: inout ReadingValues?) -> String? {
        guard let index, let place = values?.write(index) else { return nil }
        guard values?.driver == .sqlserver, text.utf8.allSatisfy({ $0 < 0x80 }) else { return place }
        let length = text.utf8.count
        return "CAST(\(place) AS varchar(\(length > 8_000 ? "max" : String(max(length, 1)))))"
    }

    private static let numbersOfSQLServer: Set<String> = [
        "tinyint", "smallint", "int", "bigint", "decimal", "numeric", "money", "smallmoney", "float", "real",
    ]

    private static func withoutExponent(_ number: String) -> String {
        guard number.lowercased().contains("e") else { return number }
        return Decimal(string: number, locale: Locale(identifier: "en_US_POSIX"))?.description ?? number
    }
}
