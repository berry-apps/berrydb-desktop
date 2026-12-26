import BerryDriverKit
import Foundation

/// What the values of a column of a file can be stored as in a new table. A
/// kind takes a value only if the server gives back what the file says:
/// `00123` is no number, and neither is one with more digits than fit.
public enum CSVValueKind: Sendable, CaseIterable, Hashable {
    case wholeNumber
    case decimal
    /// Up to 15 significant digits, which a double keeps
    /// (https://www.sqlite.org/floatingpoint.html).
    case floating
    case trueOrFalse
    /// `2026-01-31`. Any other order of day and month is not clear.
    case date
    case time
    case dateTime
    /// A date and time with an offset from UTC.
    case instant
    case text

    fileprivate func accepts(_ value: String, number: CSVNumber?, moment: CSVValueKind?) -> Bool {
        switch self {
        case .wholeNumber: number?.isWhole == true && Int64(value) != nil
        case .decimal: number.map { !$0.hasExponent } ?? false
        case .floating: number.map { $0.significantDigits <= 15 } == true && Self.isExact(value)
        case .trueOrFalse: CSVValueKind.truth(of: value) != nil
        case .date, .time, .dateTime, .instant: moment == self
        case .text: true
        }
    }

    private static func isExact(_ value: String) -> Bool {
        guard let double = Double(value) else { return false }
        return double.isNormal || (double == 0 && !value.contains { ("1"..."9").contains($0) })
    }

    /// Whether `field`, of a first row, is no name but a number, a date, or a
    /// truth value.
    public static func isPlainlyAValue(_ field: String) -> Bool {
        CSVNumber(field) != nil || CSVMoment(field) != nil || truth(of: field) != nil
    }

    static func truth(of value: String) -> Bool? {
        switch value.lowercased() {
        case "true": true
        case "false": false
        default: nil
        }
    }
}

/// A number as SQL writes it, without a sign or a zero in front that a server
/// would not give back.
private struct CSVNumber {
    private(set) var wholeDigits = 0
    private(set) var fractionDigits = 0
    private(set) var significantDigits = 0
    private(set) var hasExponent = false
    /// The digits behind the point end with a zero, or are nothing else.
    private(set) var endsWithZero = false, hasOnlyZeros = false
    var isWhole: Bool { fractionDigits == 0 && !hasExponent }

    init?(_ value: String) {
        var scanner = CSVValueScanner(value)
        let isNegative = scanner.take("-")
        let whole = scanner.digits()
        guard !whole.isEmpty, whole.count == 1 || whole.first != UInt8(ascii: "0") else { return nil }
        var digits = Array(whole)
        wholeDigits = whole.count
        if scanner.take(".") {
            let fraction = scanner.digits()
            guard !fraction.isEmpty else { return nil }
            fractionDigits = fraction.count
            endsWithZero = fraction.last == UInt8(ascii: "0")
            hasOnlyZeros = fraction.allSatisfy { $0 == UInt8(ascii: "0") }
            digits += fraction
        }
        if scanner.take("e") || scanner.take("E") {
            hasExponent = true
            _ = scanner.take("+") || scanner.take("-")
            guard !scanner.digits().isEmpty else { return nil }
        }
        guard scanner.isAtEnd else { return nil }
        significantDigits = digits.drop { $0 == UInt8(ascii: "0") }.count
        if isNegative, significantDigits == 0 { return nil }
    }
}

/// A date, a time or both, in the form that every server reads the same way.
private struct CSVMoment {
    let kind: CSVValueKind

    init?(_ value: String) {
        var scanner = CSVValueScanner(value)
        let start = scanner
        guard Self.takeDate(&scanner) else {
            scanner = start
            guard Self.takeTime(&scanner) != nil, scanner.isAtEnd else { return nil }
            kind = .time
            return
        }
        if scanner.isAtEnd {
            kind = .date
            return
        }
        let hasT = scanner.take("T")
        // SQL Server reads the form with a T only with seconds
        // (https://learn.microsoft.com/en-us/sql/t-sql/data-types/datetime2-transact-sql).
        guard hasT || scanner.take(" "), let hasSeconds = Self.takeTime(&scanner), hasSeconds || !hasT else { return nil }
        if scanner.isAtEnd {
            kind = .dateTime
            return
        }
        guard scanner.take("Z") || Self.takeOffset(&scanner), scanner.isAtEnd else { return nil }
        kind = .instant
    }

    /// From the year 1000, where MySQL's `DATE` starts
    /// (https://dev.mysql.com/doc/refman/8.4/en/datetime.html).
    private static func takeDate(_ scanner: inout CSVValueScanner) -> Bool {
        guard let year = scanner.number(4), year >= 1000, scanner.take("-"), let month = scanner.number(2),
              (1...12).contains(month), scanner.take("-"), let day = scanner.number(2)
        else { return false }
        let isLeap = year % 4 == 0 && (year % 100 != 0 || year % 400 == 0)
        let days = [31, isLeap ? 29 : 28, 31, 30, 31, 30, 31, 31, 30, 31, 30, 31]
        return (1...days[month - 1]).contains(day)
    }

    /// Whether the time has seconds, nil when it is none. Microseconds are
    /// what MySQL and PostgreSQL keep.
    private static func takeTime(_ scanner: inout CSVValueScanner) -> Bool? {
        guard let hour = scanner.number(2), hour < 24, scanner.take(":"), let minute = scanner.number(2), minute < 60 else { return nil }
        guard scanner.take(":") else { return false }
        guard let second = scanner.number(2), second < 60 else { return nil }
        guard scanner.take(".") else { return true }
        return (1...6).contains(scanner.digits().count) ? true : nil
    }

    private static func takeOffset(_ scanner: inout CSVValueScanner) -> Bool {
        guard scanner.take("+") || scanner.take("-"), let hours = scanner.number(2), scanner.take(":"),
              let minutes = scanner.number(2)
        else { return false }
        return hours * 60 + minutes <= 14 * 60 && minutes < 60
    }
}

private struct CSVValueScanner {
    private var rest: Substring.UTF8View

    init(_ value: String) { rest = Substring(value).utf8 }

    var isAtEnd: Bool { rest.isEmpty }

    mutating func take(_ character: Unicode.Scalar) -> Bool {
        guard rest.first == UInt8(ascii: character) else { return false }
        rest.removeFirst()
        return true
    }

    mutating func digits() -> Substring.UTF8View {
        let digits = rest.prefix { (UInt8(ascii: "0")...UInt8(ascii: "9")).contains($0) }
        rest = rest[digits.endIndex...]
        return digits
    }

    /// The number of exactly `count` digits.
    mutating func number(_ count: Int) -> Int? {
        let found = digits()
        guard found.count == count else { return nil }
        return found.reduce(0) { $0 * 10 + Int($1 - UInt8(ascii: "0")) }
    }
}

/// What all values of a column have in common. Every row is read for it: a
/// type that fits the first rows can lose a value of a later one.
public struct CSVColumnProfile: Sendable, Equatable {
    public struct Cell: Sendable, Equatable {
        public let line: Int
        /// Its start alone when it is long.
        public let value: String
    }

    /// The first value that a kind does not take.
    public private(set) var misfits: [CSVValueKind: Cell] = [:]
    public private(set) var hasValues = false
    private var hasExponent = false
    private var wholeDigits = 1, fractionDigits = 0
    /// How the numbers of the column are written.
    private var fractionLength: Int?, hasWholeNumber = false
    private var fractionsDiffer = false, aFractionEndsWithZero = false, aFractionHasOnlyZeros = false
    /// In UTF-16 units, as SQL Server counts, and never fewer than characters.
    private var longestLength = 0, longestLine = 0, mostBytes = 0
    /// A letter takes more bytes than UTF-16 units unless it is an ASCII one.
    private var isASCII = true
    /// The first line where the field is the text for NULL, is empty, or is
    /// written as `""`.
    private var markerLine: Int?, bareLine: Int?, quotedLine: Int?

    /// The digits a decimal has on SQL Server at most
    /// (https://learn.microsoft.com/en-us/sql/t-sql/data-types/decimal-and-numeric-transact-sql),
    /// and those behind the point on MySQL
    /// (https://dev.mysql.com/doc/refman/8.4/en/precision-math-decimal-characteristics.html).
    private static let mostDigits = 38, mostFractionDigits = 30

    /// Of a column without rows.
    public init() {}

    /// Reads `rows` once.
    public static func all(of rows: CSVFile.Rows, columnCount: Int, nullMarker: String) throws -> [CSVColumnProfile] {
        var profiles = [CSVColumnProfile](repeating: CSVColumnProfile(), count: columnCount)
        let next = try rows.makeReader()
        while let record = try next() {
            try Task.checkCancellation()
            for column in profiles.indices {
                profiles[column].add(column < record.fields.count ? record.fields[column] : "", of: record, column, nullMarker)
            }
        }
        return profiles
    }

    private mutating func add(_ value: String, of record: CSVParser.Record, _ column: Int, _ nullMarker: String) {
        if value.isEmpty {
            if record.isQuotedEmpty(column) { quotedLine = quotedLine ?? record.line } else { bareLine = bareLine ?? record.line }
            return
        }
        if value == nullMarker {
            markerLine = markerLine ?? record.line
            return
        }
        hasValues = true
        let length = value.utf16.count
        if length > longestLength { (longestLength, longestLine) = (length, record.line) }
        let byteCount = value.utf8.count
        mostBytes = max(mostBytes, byteCount)
        if byteCount != length { isASCII = false }
        // Text fits always, and most columns are found to be text early.
        guard misfits.count < CSVValueKind.allCases.count - 1 else { return }
        let number = CSVNumber(value), moment = CSVMoment(value)?.kind
        for kind in CSVValueKind.allCases where misfits[kind] == nil {
            var fits = kind.accepts(value, number: number, moment: moment)
            if fits, kind == .decimal, let number {
                let whole = max(wholeDigits, number.wholeDigits), fraction = max(fractionDigits, number.fractionDigits)
                fits = whole + fraction <= Self.mostDigits && fraction <= Self.mostFractionDigits
                if fits { (wholeDigits, fractionDigits) = (whole, fraction) }
            }
            if !fits { misfits[kind] = Cell(line: record.line, value: String(value.prefix(100))) }
        }
        if let number { note(number) }
    }

    private mutating func note(_ number: CSVNumber) {
        if number.hasExponent { hasExponent = true }
        guard number.fractionDigits > 0 else {
            hasWholeNumber = true
            return
        }
        if let fractionLength, fractionLength != number.fractionDigits { fractionsDiffer = true }
        fractionLength = number.fractionDigits
        if number.endsWithZero { aFractionEndsWithZero = true }
        if number.hasOnlyZeros { aFractionHasOnlyZeros = true }
    }

    /// Numbers have the same count of digits behind the point, or no zeros at
    /// their end. In a column that has both, `1.1` and `1.10`, or `1` and
    /// `1.0`, can be two versions, and as numbers they would be one value.
    private var canHoldVersions: Bool {
        (fractionsDiffer && aFractionEndsWithZero) || (hasWholeNumber && aFractionHasOnlyZeros)
    }

    /// The first line that has NULL in the column, when its empty fields are
    /// stored as `value`.
    public func firstNullLine(emptyFields value: CSVImporter.EmptyFieldValue) -> Int? {
        let lines = switch value {
        case .null: [markerLine, bareLine, quotedLine]
        case .asWritten: [markerLine, bareLine]
        case .text: [markerLine]
        }
        return lines.compactMap { $0 }.min()
    }

    // MARK: Types

    /// The kind that every value has. Text when there is no value to tell,
    /// for numbers with an exponent, since `12e5` can be a part number, and
    /// for those that can be versions.
    public func likelyKind(on driver: DriverID) -> CSVValueKind {
        guard hasValues else { return .text }
        var kinds: [CSVValueKind] = [.wholeNumber, .trueOrFalse, .date, .time, .dateTime, .instant]
        if !hasExponent, !canHoldVersions { kinds += [.decimal, .floating] }
        return kinds.first { misfits[$0] == nil && type(for: $0, on: driver, isKey: false) != nil } ?? .text
    }

    /// The type of a column of `kind`, nil on an engine that has none which
    /// keeps every such value.
    public func type(for kind: CSVValueKind, on driver: DriverID, isKey: Bool) -> String? {
        let isLite = driver == .sqlite || driver == .libsql
        switch kind {
        case .wholeNumber:
            return isLite ? "INTEGER" : "bigint"
        case .decimal:
            // SQLite would make a floating point number of it
            // (https://www.sqlite.org/datatype3.html#type_affinity).
            if isLite { return nil }
            // Room for larger numbers than those of the file.
            let precision = min(max(wholeDigits, 16) + fractionDigits, Self.mostDigits)
            return driver == .postgres ? "numeric" : "decimal(\(precision),\(fractionDigits))"
        case .floating:
            return isLite ? "REAL" : driver == .postgres ? "double precision" : driver == .mysql ? "double" : "float"
        case .trueOrFalse:
            return isLite ? "BOOLEAN" : driver == .postgres ? "boolean" : driver == .mysql ? "tinyint(1)" : "bit"
        case .date:
            return isLite ? "DATE" : "date"
        case .time:
            return isLite ? "TIME" : driver == .postgres ? "time" : "time(6)"
        case .dateTime:
            return isLite ? "DATETIME" : driver == .postgres ? "timestamp" : driver == .mysql ? "datetime(6)" : "datetime2(6)"
        case .instant:
            // MySQL converts it to the time zone of the session and forgets
            // the offset (https://dev.mysql.com/doc/refman/8.4/en/datetime.html).
            return isLite ? "DATETIME" : driver == .postgres ? "timestamptz" : driver == .mysql ? nil : "datetimeoffset(6)"
        case .text:
            return textType(on: driver, isKey: isKey)
        }
    }

    /// As `type(for:on:isKey:)`, with what else a new table has to say. A text
    /// without a character set gets that of the database on MySQL and MariaDB
    /// (https://dev.mysql.com/doc/refman/8.4/en/charset-table.html), and one
    /// that is not listed here has no place for some letters
    /// (https://dev.mysql.com/doc/refman/8.4/en/charset-unicode.html).
    /// `characterSet` is that of the database, and nil when it is not known.
    /// Then the values of the file decide.
    public func declaration(for kind: CSVValueKind, on driver: DriverID, isKey: Bool, characterSet: String?) -> String? {
        guard let plain = type(for: kind, on: driver, isKey: isKey) else { return nil }
        guard driver == .mysql, kind == .text else { return plain }
        let takesEveryLetter = ["utf8mb4", "utf16", "utf16le", "utf32"]
        let isEnough = characterSet.map { takesEveryLetter.contains($0.lowercased()) } ?? isASCII
        return isEnough ? plain : plain + " CHARACTER SET utf8mb4"
    }

    private func textType(on driver: DriverID, isKey: Bool) -> String {
        switch driver {
        case .mysql:
            // An index needs a length
            // (https://dev.mysql.com/doc/refman/8.4/en/column-indexes.html).
            if isKey { return "varchar(\(Self.keyLength(on: driver) ?? 0))" }
            return mostBytes <= 65_535 ? "text" : mostBytes <= 16_777_215 ? "mediumtext" : "longtext"
        case .sqlserver:
            if isKey { return "nvarchar(\(Self.keyLength(on: driver) ?? 0))" }
            return longestLength <= 4000 ? "nvarchar(4000)" : "nvarchar(max)"
        case .postgres:
            return "text"
        default:
            return "TEXT"
        }
    }

    /// The characters of a text that can be the key: 900 bytes on SQL Server
    /// (https://learn.microsoft.com/en-us/sql/sql-server/maximum-capacity-specifications-for-sql-server).
    /// MySQL has 767 bytes in the row formats of its older tables
    /// (https://dev.mysql.com/doc/refman/8.4/en/innodb-limits.html).
    private static func keyLength(on driver: DriverID) -> Int? {
        switch driver {
        case .mysql: 191
        case .sqlserver: 450
        default: nil
        }
    }

    /// The first line with a text that is too long for the key, and how long
    /// it may be.
    public func tooLongForKey(on driver: DriverID) -> (line: Int, limit: Int)? {
        guard let limit = Self.keyLength(on: driver), longestLength > limit else { return nil }
        return (longestLine, limit)
    }
}

/// Names for a new table and its columns that need no quotes and that the
/// server takes.
public enum CSVNames {
    /// One for each field of the header. A `nil` or blank one is numbered.
    public static func columns(_ header: [String], on driver: DriverID) -> [String] {
        var taken: Set<String> = []
        return header.enumerated().map { index, field in
            unique(valid(field, on: driver) ?? "column_\(index + 1)", among: &taken)
        }
    }

    public static func table(ofFile name: String, on driver: DriverID) -> String {
        valid((name as NSString).deletingPathExtension, on: driver) ?? "import"
    }

    /// PostgreSQL cuts a longer name off
    /// (https://www.postgresql.org/docs/current/sql-syntax-lexical.html#SQL-SYNTAX-IDENTIFIERS),
    /// and the others take one of 64 characters or more.
    private static let byteLimit = 63

    /// Letters and digits stay, whatever the language. PostgreSQL finds a
    /// name with capitals only in quotes, so there it is in lower case.
    private static func valid(_ text: String, on driver: DriverID) -> String? {
        let parts = text.precomposedStringWithCanonicalMapping.split { !($0.isLetter || $0.isNumber || $0 == "_") }
        var name = parts.joined(separator: "_")
        guard name.contains(where: { $0 != "_" }) else { return nil }
        if driver == .postgres { name = name.lowercased() }
        if name.first?.isNumber == true { name = "_" + name }
        name = cut(name, to: byteLimit)
        return reserved.contains(name.lowercased()) ? name + "_" : name
    }

    /// MySQL, for one, takes two names that differ in case for the same column
    /// (https://dev.mysql.com/doc/refman/8.4/en/identifier-case-sensitivity.html).
    /// The names for PostgreSQL are in lower case already.
    private static func unique(_ name: String, among taken: inout Set<String>) -> String {
        var candidate = name, number = 2
        while !taken.insert(candidate.lowercased()).inserted {
            let suffix = "_\(number)"
            candidate = cut(name, to: byteLimit - suffix.utf8.count) + suffix
            number += 1
        }
        return candidate
    }

    private static func cut(_ name: String, to bytes: Int) -> String {
        var name = name
        while name.utf8.count > bytes { name.removeLast() }
        return name
    }

    /// Words that at least one engine takes for a name only in quotes, among
    /// those likely in a header, and the columns that every PostgreSQL table
    /// has already (https://www.postgresql.org/docs/current/ddl-system-columns.html).
    /// The lists of the engines:
    /// https://www.postgresql.org/docs/current/sql-keywords-appendix.html,
    /// https://dev.mysql.com/doc/refman/8.4/en/keywords.html,
    /// https://learn.microsoft.com/en-us/sql/t-sql/language-elements/reserved-keywords-transact-sql,
    /// https://www.sqlite.org/lang_keywords.html
    private static let reserved = Set("""
        add all alter analyze and any as asc authorization backup before begin between both break browse bulk by call \
        cascade case change check close column commit condition constraint contains continue convert create cross cube \
        current current_date current_time current_timestamp current_user cursor database databases dec declare default \
        delete desc describe distinct distributed div do double drop each else elseif end errlvl escape except exec \
        execute exists exit explain external false fetch file float for force foreign freetext from full fulltext \
        function generated get goto grant group grouping groups having high_priority holdlock identity if ignore in \
        index infile initially inner inout insert int intersect interval into is iterate join key keys kill lag last_value \
        lateral lead leading leave left like limit linear lines load localtime localtimestamp lock long loop manual match \
        merge mod national natural not null nullif of off offset offsets on only open option optionally or order out outer \
        outfile over overlaps parallel partition percent percent_rank pivot plan placing precision primary print proc \
        procedure public purge raiserror range rank read reads real reconfigure recursive references regexp release rename \
        repeat replace replication require restore restrict return returning revert revoke right rlike rollback row \
        row_number rowcount rowguidcol rows rule save schema schemas securityaudit select sensitive separator session_user \
        set setuser show shutdown signal similar smallint some spatial specific sql ssl starting statistics stored \
        symmetric system system_user table tablesample terminated textsize then to top trailing tran transaction trigger \
        true truncate tsequal undo union unique unlock unpivot unsigned update updatetext usage use user using values \
        varbinary varchar varying verbose view virtual waitfor when where while window with within write xor year_month \
        zerofill ctid cmax cmin tableoid xmax xmin
        """.split(separator: " ").map(String.init))
}
