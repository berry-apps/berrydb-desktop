import BerryDriverKit
import Foundation

/// The SELECTs that read a table for some measures. Nothing here sends one.
///
/// Reading in parts goes: `end(ofPart:after:)` tells where the next part
/// ends, `part(size:after:upTo:)` reads it, and so on from the end of each
/// part until there is no further one. How a condition on a key has to be
/// written differs by engine. In the wrong form it finds the same rows, and
/// the server reads all rows before them as well.
struct ReadingStatements: Sendable {
    enum Refusal: Error, Equatable {
        /// A column that is not there, or of a type that has no such number.
        case measure(ReadingMeasure)
        /// The key of a row that cannot be sent back as it was read. The rows
        /// after it cannot be found.
        case key
    }

    /// Where a part ends.
    enum PartEnd: Sendable, Equatable {
        /// The answer has the key of its last row, or no row for the last part.
        case ask(ReadingStatement)
        /// Nil for the last part.
        case known(ReadingMark?)
        /// The part ends by itself, and its answer has the key of its last row.
        case inPart
    }

    struct Sample: Sendable, Equatable {
        let kind: Evidence.SampleKind
        /// Their numbers are added up.
        let statements: [ReadingStatement]
    }

    /// A sample that is spread by the key begins at so many places.
    static let places = 50

    /// The values of a column are listed in one go for tables with fewer
    /// rows. The server groups all rows for it, however few values are asked
    /// for, and writes them to its disk where they do not fit in memory.
    static let rowsToList = ReadingLimits.smallTable

    private let reading: TableReading
    /// Those that are one number each.
    private let numbers: [ReadingMeasure]
    private let columns: [String: ReadingColumn]
    private let key: ReadingKey?
    private let dialect: any SQLDialect
    private let driver: DriverID

    /// `columns` are those of the table.
    init(
        _ reading: TableReading, columns: [ColumnInfo], key: ReadingKey?, dialect: any SQLDialect, driver: DriverID
    ) throws {
        let known = Dictionary(columns.map { ($0.name, ReadingColumn($0, driver: driver)) }, uniquingKeysWith: { first, _ in first })
        for measure in reading.measures {
            let isMeasured = switch measure {
            case .rows: true
            case .filled(let name): known[name] != nil
            case .longest(let name): known[name]?.isText == true
            case .values(let name, let most): known[name]?.canBeListed == true && most > 0
            case .withoutParent(let parent):
                !parent.columns.isEmpty && parent.columns.count == parent.key.count && parent.columns.allSatisfy { known[$0] != nil }
            }
            guard isMeasured else { throw Refusal.measure(measure) }
        }
        switch key {
        case .columns(let names): if names.isEmpty || !names.allSatisfy({ known[$0] != nil }) { throw Refusal.key }
        case .pages(let pages): if pages.parts.isEmpty { throw Refusal.key }
        case .rowID, nil: break
        }
        self.reading = reading
        self.columns = known
        self.key = key
        self.dialect = dialect
        self.driver = driver
        numbers = reading.measures.filter {
            switch $0 {
            case .rows, .values: false
            case .filled, .longest, .withoutParent: true
            }
        }
    }

    // MARK: The whole table

    /// `estimate` is the number of rows by the statistics. No statement lists
    /// the values of a column when it is nil or not below `rowsToList`.
    func whole(of estimate: Int64? = nil) -> [ReadingStatement] {
        let source = Source(from: table)
        return if let estimate, estimate < Self.rowsToList { statements(for: source) } else { [totals(of: source)] }
    }

    // MARK: The key

    /// Asks a SQLite table for the type of the largest value in the first
    /// column of the key. The answer `blob` means that the table cannot be
    /// read in parts: a column of any type can hold a BLOB, `mark(from:)`
    /// refuses one, and all of them stand behind the numbers and texts
    /// (https://www.sqlite.org/datatype3.html#sort_order), so the reading
    /// would only end there after most of the work. SQLite looks up one entry
    /// of the index for it
    /// (https://www.sqlite.org/optoverview.html#the_min_max_optimization).
    ///
    /// Nil on the other engines, where the type of the column tells, and for a
    /// table that is read by the number of the row.
    func typeOfLargestKey() -> String? {
        guard driver == .sqlite || driver == .libsql, case .columns? = key, let name = keyColumns.first else { return nil }
        return "SELECT typeof(MAX(\(name))) FROM \(table)"
    }

    // MARK: A sample

    /// The smallest and the largest key, for a sample that is spread between
    /// them. Nil when the sample is taken in another way.
    func span() -> ReadingStatement? {
        guard isSpread, let name = keyColumns.first else { return nil }
        // SQLite reads the whole index for a statement with both of them
        // (https://www.sqlite.org/optoverview.html#the_min_max_optimization).
        let ends = ["MIN", "MAX"].map { "(SELECT \($0)(\(name)) FROM \(table))" }
        return ReadingStatement(sql: "SELECT \(ends.joined(separator: ", "))", parameters: [], answer: .span)
    }

    /// About `rows` rows. `estimate` is the number of rows by the
    /// statistics, `span` the answer to `span()`.
    ///
    /// PostgreSQL and SQL Server take a sample of a table and not of a view
    /// (https://www.postgresql.org/docs/current/sql-select.html#SQL-FROM,
    /// https://learn.microsoft.com/en-us/sql/t-sql/queries/from-transact-sql).
    /// Without an estimate the sample is the first rows, which every view has.
    func sample(rows: Int, of estimate: Int64?, between span: ClosedRange<Int64>? = nil) -> Sample {
        let rows = max(rows, 1)
        guard let estimate, estimate / 2 > Int64(rows) else {
            // The two halves below would have rows in common.
            return Sample(kind: .first, statements: first(rows))
        }
        if driver == .postgres || driver == .sqlserver {
            return Sample(kind: driver == .postgres ? .pages : .pagesUncommitted, statements: pages(rows, of: estimate))
        }
        if isSpread, let span { return Sample(kind: .spreadByKey, statements: spread(rows, over: span)) }
        guard !keyColumns.isEmpty else { return Sample(kind: .first, statements: first(rows)) }
        return Sample(kind: .firstAndLast, statements: firstAndLast(rows))
    }

    /// The last rows are only taken from behind the first ones. A table can be
    /// smaller than the statistics say, and a row would be counted twice.
    private func firstAndLast(_ rows: Int) -> [ReadingStatement] {
        let half = max(rows / 2, 1)
        let names = keyColumns.joined(separator: ", "), last = keyColumns.map { $0 + " DESC" }.joined(separator: ", ")
        let row = keyColumns.count > 1 ? "(\(names))" : names
        let end = "(SELECT \(names) FROM \(table) ORDER BY \(names) \(dialect.limitClause(1)) OFFSET \(half - 1))"
        return ["ORDER BY \(names)", "WHERE \(row) > \(end) ORDER BY \(last)"].flatMap {
            statements(for: Source(from: limited($0, to: half)))
        }
    }

    private var isSpread: Bool {
        guard driver != .postgres, driver != .sqlserver else { return false }
        return switch key {
        case .rowID: true
        case .columns(let names): names.count == 1 && columns[names[0]]?.isWholeNumber == true
        case .pages, nil: false
        }
    }

    private func first(_ rows: Int) -> [ReadingStatement] {
        driver == .sqlserver
            ? statements(for: Source(from: table, limit: rows))
            : statements(for: Source(from: limited(nil, to: rows)))
    }

    /// The server picks pages, not rows, and does not read the others
    /// (https://www.postgresql.org/docs/current/sql-select.html#SQL-FROM,
    /// https://learn.microsoft.com/en-us/sql/t-sql/queries/from-transact-sql).
    /// The limit counts when the table is larger than the statistics say.
    private func pages(_ rows: Int, of estimate: Int64) -> [ReadingStatement] {
        let share = max(Double(rows) / Double(estimate) * 100, 0.000001)
        let percent = String(format: "%.6f", locale: Locale(identifier: "en_US_POSIX"), share)
        if driver == .sqlserver {
            return statements(for: Source(from: "\(table) TABLESAMPLE SYSTEM (\(percent) PERCENT) REPEATABLE (1)", limit: rows))
        }
        return statements(for: Source(from: limited("TABLESAMPLE SYSTEM (\(percent)) REPEATABLE (1)", to: rows)))
    }

    private func spread(_ rows: Int, over span: ClosedRange<Int64>) -> [ReadingStatement] {
        guard let name = keyColumns.first else { return [] }
        // The whole range of the numbers is more than `Int64` can hold.
        let width = UInt64(bitPattern: span.upperBound &- span.lowerBound)
        let places = UInt64(min(Self.places, rows))
        let step = max(width / places, 1)
        let starts = (0..<places).map { $0 * step }.filter { $0 <= width }.map { span.lowerBound &+ Int64(bitPattern: $0) }
        return starts.enumerated().flatMap { index, start in
            // Only up to the next place, or a row could be read twice.
            let isLast = index == starts.count - 1
            var values = ReadingValues(driver: driver)
            let from = values.add(.int(start))
            let to = values.add(.int(isLast ? span.upperBound : starts[index + 1]))
            let part = "WHERE \(name) >= \(from) AND \(name) \(isLast ? "<=" : "<") \(to) ORDER BY \(name)"
            return statements(for: Source(from: limited(part, to: rows / Int(places)), parameters: values.list))
        }
    }

    // MARK: Parts

    /// `size` is a number of rows.
    func end(ofPart size: Int, after mark: ReadingMark?) -> PartEnd {
        switch key {
        case .pages(let pages): return .known(end(ofPart: size, after: mark, in: pages))
        case nil: return .known(nil)
        case .columns, .rowID: break
        }
        // With a key of two columns SQL Server 2022 read 5,182 pages for the
        // rows between two keys and 202 for as many rows after one.
        if driver == .sqlserver { return .inPart }
        var values = ReadingValues(driver: driver)
        let condition = mark.map { " WHERE " + after($0, &values) } ?? ""
        let names = keyColumns.joined(separator: ", ")
        return .ask(ReadingStatement(
            sql: "SELECT \(keysToRead) FROM \(table)\(condition) ORDER BY \(names) \(dialect.limitClause(1)) OFFSET \(max(size, 1) - 1)",
            parameters: values.list, answer: .end
        ))
    }

    /// The rows after `mark`, or from the first one on, up to and with `end`,
    /// or to the last one. On SQL Server the next `size` rows. `size` is the
    /// one that `end` was asked for.
    func part(size: Int, after mark: ReadingMark?, upTo end: ReadingMark?) -> [ReadingStatement] {
        var values = ReadingValues(driver: driver)
        if case .pages(let pages)? = key {
            let from = Self.page(of: mark)
            let table = pages.parts[from.part]
            let to = end.map(Self.page).flatMap { $0.part == from.part ? $0.page : nil } ?? table.pages
            let first = values.add(.text("(\(from.page),0)")), last = values.add(.text("(\(to),0)"))
            return statements(for: Source(
                from: "ONLY \(dialect.qualifiedName(of: table.table)) AS c",
                condition: "c.ctid >= \(first) AND c.ctid < \(last)", parameters: values.list
            ))
        }
        if driver == .sqlserver {
            let next = mark.map { rowsAfter($0, &values) } ?? table
            return statements(for: Source(from: next, parameters: values.list, limit: max(size, 1), isPart: true))
        }
        var conditions = mark.map { [after($0, &values)] } ?? []
        if let end { conditions.append(upTo(end, &values)) }
        // Between two keys of several columns PostgreSQL 12.22 reads the index
        // on to the last row with the same first column: 933 pages where 18.7
        // reads 30. It stops at a number of rows.
        if driver == .postgres, end != nil, keyColumns.count > 1 {
            let clause = "WHERE \(conditions.joined(separator: " AND ")) ORDER BY \(keyColumns.joined(separator: ", "))"
            return statements(for: Source(from: limited(clause, to: size), parameters: values.list))
        }
        return statements(for: Source(
            from: table, condition: conditions.isEmpty ? nil : conditions.joined(separator: " AND "), parameters: values.list
        ))
    }

    /// The statements whose plans tell whether the server finds a part
    /// (`PartPlan`): the one with all numbers, and the one that finds the end
    /// where that is apart, since only there the rows have to be in order.
    func toCheck(size: Int, after mark: ReadingMark, upTo end: ReadingMark?) -> [ReadingStatement] {
        let first = Array(part(size: size, after: mark, upTo: end).prefix(1))
        guard case .ask(let ending) = self.end(ofPart: size, after: mark) else { return first }
        return first + [ending]
    }

    /// The end of a part from the answer to `PartEnd.ask`, or from the last
    /// columns of an answer that ends with the key. Nil when there was no row
    /// or the last part was read.
    func mark(from values: [BerryValue]) throws -> ReadingMark? {
        guard !values.allSatisfy(\.isNull) else { return nil }
        switch key {
        case .rowID:
            guard values.count == 1, case .int(let number) = values[0] else { throw Refusal.key }
            return ReadingMark(place: .key([.int(number)]))
        case .columns(let names):
            let sent = zip(names, values).compactMap { columns[$0]?.parameter(for: $1, dialect: dialect) }
            guard values.count == names.count, sent.count == names.count else { throw Refusal.key }
            return ReadingMark(place: .key(sent))
        case .pages, nil:
            throw Refusal.key
        }
    }

    private static func page(of mark: ReadingMark?) -> (part: Int, page: Int64) {
        if case .page(let part, let page)? = mark?.place { (part, page) } else { (0, 0) }
    }

    /// A part stays in one table.
    private func end(ofPart size: Int, after mark: ReadingMark?, in pages: PagesOfTable) -> ReadingMark? {
        let from = Self.page(of: mark)
        let count = pages.pages(for: size)
        if from.page + count < pages.parts[from.part].pages {
            return ReadingMark(place: .page(part: from.part, page: from.page + count))
        }
        return from.part + 1 < pages.parts.count ? ReadingMark(place: .page(part: from.part + 1, page: 0)) : nil
    }

    // MARK: Conditions on the key

    /// As the statement names them.
    private var keyColumns: [String] {
        switch key {
        case .columns(let names): names.map(name)
        case .rowID(let number): [name(number)]
        case .pages, nil: []
        }
    }

    /// The same as `mark(from:)` takes them.
    private var keysToRead: String {
        guard case .columns(let names)? = key else { return keyColumns.joined(separator: ", ") }
        return names.map { columns[$0]?.asKey(name($0)) ?? name($0) }.joined(separator: ", ")
    }

    private func after(_ mark: ReadingMark, _ values: inout ReadingValues) -> String { compare(mark, ">", ">", &values) }

    private func upTo(_ mark: ReadingMark, _ values: inout ReadingValues) -> String { compare(mark, "<", "<=", &values) }

    /// For the 10,000 rows after a key of two columns in the middle of a
    /// table, `(a, b) > (x, y)` has PostgreSQL 18.7 read 10,000 entries of
    /// the index, and MySQL 8.4.13 and MariaDB 11.8.10 all 1,230,000 of it;
    /// `a > x OR (a = x AND b > y)` has these two read 9,999, and PostgreSQL
    /// 230,000 from the beginning. SQLite 3.54 seeks by both columns with the
    /// first form alone. SQL Server has a form of its own, `rowsAfter`.
    private func compare(_ mark: ReadingMark, _ before: String, _ last: String, _ values: inout ReadingValues) -> String {
        guard case .key(let parameters) = mark.place, parameters.count == keyColumns.count else { return "1 = 0" }
        let names = keyColumns
        let sent = parameters.map { values.reserve($0) }
        func value(_ index: Int) -> String { placeholder(index, values.write(sent[index])) }
        if names.count == 1 { return "\(names[0]) \(last) \(value(0))" }
        if driver == .postgres || driver == .sqlite || driver == .libsql {
            let list = names.indices.map { value($0) }.joined(separator: ", ")
            return "(\(names.joined(separator: ", "))) \(last) (\(list))"
        }
        func from(_ index: Int) -> String {
            if index == names.count - 1 { return "\(names[index]) \(last) \(value(index))" }
            let first = "\(names[index]) \(before) \(value(index))"
            return "(\(first) OR (\(names[index]) = \(value(index)) AND \(from(index + 1))))"
        }
        return from(0)
    }

    /// The rows of SQL Server after `mark`, one SELECT for each column of the
    /// key. In one condition with OR, SQL Server 2022 read 2,595 pages from
    /// the beginning of the table to a mark in its middle: there it does not
    /// seek with a parameter that is cast to the type of the column, and read
    /// 39 without the cast. It read 35 for these SELECTs, and puts their rows
    /// in order without a sort.
    private func rowsAfter(_ mark: ReadingMark, _ values: inout ReadingValues) -> String {
        guard case .key(let parameters) = mark.place, parameters.count == keyColumns.count else { return "\(table) WHERE 1 = 0" }
        let names = keyColumns
        let sent = parameters.enumerated().map { placeholder($0, values.write(values.reserve($1))) }
        guard names.count > 1 else { return "\(table) WHERE \(names[0]) > \(sent[0])" }
        let selects = names.indices.reversed().map { index in
            let conditions = (0..<index).map { "\(names[$0]) = \(sent[$0])" } + ["\(names[index]) > \(sent[index])"]
            return "SELECT \(fields(with: names)) FROM \(table) WHERE \(conditions.joined(separator: " AND "))"
        }
        return "(\(selects.joined(separator: " UNION ALL "))) AS c"
    }

    private func placeholder(_ index: Int, _ written: String) -> String {
        guard case .columns(let names)? = key else { return written }
        return columns[names[index]]?.placeholder(written) ?? written
    }

    // MARK: The numbers

    /// The rows to measure.
    private struct Source {
        /// Names them `c`.
        var from: String
        var condition: String?
        var parameters: [SQLParameter] = []
        /// Of SQL Server alone; elsewhere it is in `from`.
        var limit: Int?
        /// Whether the rows are the next ones by the key.
        var isPart = false
    }

    private var table: String { "\(dialect.qualifiedName(of: reading.table)) AS c" }

    private func name(_ column: String) -> String { "c.\(dialect.quoteIdentifier(column))" }

    /// The columns that the measures read, after those of the key where
    /// `names` has them.
    private func fields(with names: [String] = []) -> String {
        var read: [String] = []
        for measure in reading.measures {
            switch measure {
            case .rows: break
            case .filled(let column), .longest(let column), .values(let column, _): read.append(column)
            case .withoutParent(let parent): read += parent.columns
            }
        }
        var seen: Set<String> = []
        let all = (names + read.map(name)).filter { seen.insert($0).inserted }
        return all.isEmpty ? "1 AS one" : all.joined(separator: ", ")
    }

    /// The first rows that `clause` leaves, with the columns that are read.
    private func limited(_ clause: String?, to rows: Int) -> String {
        "(SELECT \(fields()) FROM \(table) \(clause.map { $0 + " " } ?? "")\(dialect.limitClause(max(rows, 1)))) AS c"
    }

    private func statements(for source: Source) -> [ReadingStatement] {
        [totals(of: source)] + reading.measures.compactMap { measure in
            guard case .values(let column, let most) = measure else { return nil }
            return list(column, atMost: most, of: source)
        }
    }

    private func totals(of source: Source) -> ReadingStatement {
        guard driver == .sqlserver else {
            let results = ["COUNT(*)"] + numbers.map { "\(aggregate(of: $0))(\(counted($0)))" }
            let condition = source.condition.map { " WHERE \($0)" } ?? ""
            return ReadingStatement(
                sql: "SELECT \(results.joined(separator: ", ")) FROM \(source.from)\(condition)",
                parameters: source.parameters, answer: .totals(numbers, endsWithKey: false)
            )
        }
        // SQL Server takes no subquery within an aggregate
        // (https://learn.microsoft.com/en-us/sql/t-sql/functions/count-big-transact-sql),
        // so each row comes with what is counted in it.
        var fields = numbers.enumerated().map { "\(counted($1)) AS m\($0)" }
        var results = ["COUNT_BIG(*)"] + numbers.enumerated().map { "\(aggregate(of: $1))(r.m\($0))" }
        if source.isPart, let limit = source.limit {
            for (index, column) in keyColumns.enumerated() {
                fields.append("\(column) AS k\(index)")
                results.append("MAX(CASE WHEN r.n = \(limit) THEN r.k\(index) END)")
            }
            fields.append("ROW_NUMBER() OVER (ORDER BY \(keyColumns.joined(separator: ", "))) AS n")
        }
        return ReadingStatement(
            sql: "SELECT \(results.joined(separator: ", ")) FROM (\(rows(fields, of: source))) AS r",
            parameters: source.parameters, answer: .totals(numbers, endsWithKey: source.isPart)
        )
    }

    private func list(_ column: String, atMost most: Int, of source: Source) -> ReadingStatement {
        let value = columns[column]?.listed(name(column)) ?? name(column)
        let grouped = "FROM (\(rows(["\(value) AS v"], of: source))) AS r WHERE r.v IS NOT NULL GROUP BY r.v"
        let sql = driver == .sqlserver
            ? "SELECT TOP (\(most + 1)) r.v, COUNT_BIG(*) \(grouped)"
            : "SELECT r.v, COUNT(*) \(grouped) \(dialect.limitClause(most + 1))"
        return ReadingStatement(sql: sql, parameters: source.parameters, answer: .values(column, atMost: most))
    }

    private func rows(_ fields: [String], of source: Source) -> String {
        let limit = source.limit.map { "TOP (\($0)) " } ?? ""
        let condition = source.condition.map { " WHERE \($0)" } ?? ""
        let order = source.isPart ? " ORDER BY \(keyColumns.joined(separator: ", "))" : ""
        return "SELECT \(limit)\(fields.isEmpty ? "1 AS one" : fields.joined(separator: ", ")) FROM \(source.from)\(condition)\(order)"
    }

    private func aggregate(of measure: ReadingMeasure) -> String {
        if case .longest = measure { return "MAX" }
        return driver == .sqlserver ? "COUNT_BIG" : "COUNT"
    }

    /// What a row gives to its number, NULL when it is not counted.
    private func counted(_ measure: ReadingMeasure) -> String {
        switch measure {
        case .longest(let column):
            return columns[column]?.characters(of: name(column)) ?? name(column)
        case .withoutParent(let parent):
            // Not a join. The parent can have two rows for one value where
            // its key is of another type or collation, and a join would then
            // count the row twice.
            let pairs = zip(parent.key, parent.columns).map { "p.\(dialect.quoteIdentifier($0)) = \(name($1))" }
            let isSet = parent.columns.map { "\(name($0)) IS NOT NULL" }
            let isMissing = "NOT EXISTS (SELECT 1 FROM \(dialect.qualifiedName(of: parent.parent)) AS p WHERE \(pairs.joined(separator: " AND ")))"
            return "CASE WHEN \((isSet + [isMissing]).joined(separator: " AND ")) THEN 1 END"
        case .filled(let column):
            return "CASE WHEN \(name(column)) IS NOT NULL THEN 1 END"
        case .rows, .values:
            return "1"
        }
    }
}

/// The parameters of one statement, in the order in which its text names
/// them.
struct ReadingValues {
    let driver: DriverID
    private(set) var list: [SQLParameter] = []
    private var reserved: [SQLParameter] = []
    private var places: [Int: String] = [:]

    init(driver: DriverID) { self.driver = driver }

    mutating func add(_ value: SQLParameter) -> String { write(reserve(value)) }

    mutating func reserve(_ value: SQLParameter) -> Int {
        reserved.append(value)
        return reserved.count - 1
    }

    /// The placeholder of a reserved value. A `?` cannot name a value that
    /// was named before, so MySQL is sent it once more.
    mutating func write(_ index: Int) -> String {
        if let place = places[index] { return place }
        list.append(reserved[index])
        let place: String
        switch driver {
        case .postgres: place = "$\(list.count)"
        case .sqlserver: place = ReadingStatement.variable(list.count - 1)
        case .sqlite, .libsql: place = "?\(list.count)"
        default: return "?"
        }
        places[index] = place
        return place
    }
}
