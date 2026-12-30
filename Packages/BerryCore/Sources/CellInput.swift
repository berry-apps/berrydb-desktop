import BerryDriverKit
import Foundation

/// How the value of a column is entered. The column's type in the catalog
/// decides, and not the value that happens to be in the cell. A type that is
/// not known here is a text the server reads.
public enum CellInput: Equatable, Sendable {
    case text
    case boolean
    case number(NumberLimit)
    case temporal(TemporalColumn)
    /// One of these, in the order of the database.
    case choice([String])

    /// - Parameter values: those of an enumerated type, where the type's name
    ///   does not list them.
    public init(catalogType: String?, driver: DriverID?, values: [String]? = nil) {
        self = .text
        // SQLite and libSQL keep any value in any column, whatever type it was
        // declared with (https://www.sqlite.org/flextypegood.html).
        guard let catalogType, let driver, Self.checkedDrivers.contains(driver) else { return }
        if let values { self = .choice(values); return }
        if let limit = NumberLimit(catalogType: catalogType, driver: driver) { self = .number(limit); return }
        if let column = TemporalColumn(catalogType: catalogType, driver: driver) { self = .temporal(column); return }
        let name = ReadValueExactness.typeName(catalogType).trimmingCharacters(in: .whitespaces)
        switch (name, driver) {
        case ("boolean", .postgres), ("bit", .sqlserver): self = .boolean
        case (_, .mysql) where name.hasPrefix("enum"):
            if let values = Self.enumValues(catalogType) { self = .choice(values) }
        default: break
        }
    }

    public var isNumber: Bool { if case .number = self { true } else { false } }
    /// Whether the column keeps a number in the 4 bytes of a `Float`.
    public var isKeptAsFloat: Bool { if case .number(let limit) = self { limit.isKeptAsFloat } else { false } }

    /// Those whose columns hold only values of their type.
    fileprivate static let checkedDrivers: Set<DriverID> = [.postgres, .mysql, .sqlserver]

    /// Why a column cannot take a text.
    public enum Refusal: Error, Equatable {
        case noNumber, notWhole, tooLarge, tooSmall, negative
        case outOfRange(String, String)
        case notBoolean, notListed
        case notTemporal(example: String)
        /// The column keeps this many digits after the decimal point, of a
        /// number or of a second, and would round the rest.
        case tooPrecise(Int)
        /// SQL Server's `smalldatetime` keeps no seconds.
        case tooPreciseForMinutes
        /// SQL Server's `datetime` keeps every third thousandth of a second.
        case betweenTicks
        /// An empty text is no value of the type, and NULL is not allowed.
        case empty
    }

    /// `text` in the form in which it is sent, which the server reads in one
    /// way whatever its language, date order, time zone or SQL mode is. What
    /// has no such form is refused, and so is a value the server would store
    /// as another one. `forComparison` is for a text that is compared with
    /// the column and not stored in it.
    func sent(_ text: String, forComparison: Bool = false) throws(Refusal) -> String {
        let trimmed = text.trimmingCharacters(in: .whitespaces)
        switch self {
        case .text: return text
        case .boolean:
            let word = trimmed.lowercased()
            if ["true", "t", "yes", "y", "on"].contains(word) { return "true" }
            if ["false", "f", "no", "n", "off"].contains(word) { return "false" }
            guard let number = Int(word) else { throw .notBoolean }
            return number == 0 ? "false" : "true"
        case .number(let limit):
            if let refusal = limit.refusal(of: trimmed) { throw refusal }
            return trimmed
        case .temporal(let column): return try column.sent(trimmed, forComparison: forComparison)
        // MySQL takes digits that are no label for a position in the list,
        // and stores an empty text for the rest without strict mode
        // (https://dev.mysql.com/doc/refman/8.4/en/enum.html).
        case .choice(let values):
            guard values.contains(text) else { throw .notListed }
            return text
        }
    }

    /// The input of a column whose values are shown as moments in UTC.
    fileprivate var shownInUTC: CellInput {
        if case .temporal(let column) = self { .temporal(column.shownInUTC) } else { self }
    }

    /// `text` as it is edited.
    public func edited(_ text: String) -> String {
        if case .temporal(let column) = self { column.edited(text) } else { text }
    }

    /// Whether the name of a PostgreSQL type leaves open what its columns
    /// take: that of an enumerated type, of a domain, and `money`, whose
    /// digits depend on a setting.
    public static func needsValueType(_ catalogType: String) -> Bool {
        let builtIn: Set = [
            "text", "character varying", "character", "name", "uuid", "json", "jsonb", "bytea", "xml", "interval", "inet", "cidr",
            "tsvector", "oid", "bit", "bit varying",
        ]
        let name = ReadValueExactness.typeName(catalogType)
        if name == "money" { return true }
        return CellInput(catalogType: catalogType, driver: .postgres) == .text && !builtIn.contains(name) && !name.hasSuffix("[]")
    }

    /// The values of MySQL's `enum('a','it''s')`; nil when the text is not
    /// written like that. A quote is doubled, and MySQL writes a backslash, a
    /// line break, a carriage return and a NUL as an escape
    /// (`append_unescaped` in `sql/table.cc` of MySQL 8.4). Checked on MySQL
    /// 8.4.13 and MariaDB 11.8.10, also with `NO_BACKSLASH_ESCAPES`. In a
    /// check MariaDB writes a tab as an escape too
    /// (https://mariadb.com/kb/en/string-literals/ has all of them).
    static func enumValues(_ type: String) -> [String]? {
        guard let open = type.firstIndex(of: "("), type.hasSuffix(")") else { return nil }
        let escapes: [Unicode.Scalar: Unicode.Scalar] = ["n": "\n", "r": "\r", "0": "\0", "t": "\t", "b": "\u{8}", "Z": "\u{1A}"]
        var values: [String] = []
        // By scalar: a line break after a carriage return is one `Character`.
        var rest = type[type.index(after: open)...].dropLast().unicodeScalars
        while true {
            guard rest.popFirst() == "'" else { return nil }
            var value = String.UnicodeScalarView()
            var isClosed = false
            while let next = rest.popFirst() {
                if next == "\\", let escaped = rest.popFirst() {
                    value.append(escapes[escaped] ?? escaped)
                } else if next != "'" {
                    value.append(next)
                } else if rest.first == "'" {
                    value.append(rest.removeFirst())
                } else {
                    isClosed = true
                    break
                }
            }
            guard isClosed else { return nil }
            values.append(String(value))
            if rest.isEmpty { return values }
            guard rest.popFirst() == "," else { return nil }
        }
    }

    /// The day at the start of `text`, for a calendar. Nil for what a calendar
    /// cannot show, such as `infinity`, `0000-00-00` or a year before 1.
    public static func day(in text: String) -> (range: Range<String.Index>, year: Int, month: Int, day: Int)? {
        let end = text.firstIndex { !$0.isASCII || !($0.isNumber || "-/".contains($0)) } ?? text.endIndex
        let parts = text[..<end].split(omittingEmptySubsequences: false) { "-/".contains($0) }
        guard parts.count == 3, parts[0].count == 4, (1...2).contains(parts[1].count), (1...2).contains(parts[2].count), !text.hasSuffix("BC"),
              let year = Int(parts[0]), let month = Int(parts[1]), let day = Int(parts[2]), year >= 1,
              BerryValue.daysSince1970(year: year, month: month, day: day) != nil
        else { return nil }
        return (text.startIndex..<end, year, month, day)
    }

    /// `text` with another day and everything after the day as it was. Nil
    /// when it has a time that cannot be told from the rest.
    public static func setting(year: Int, month: Int, day: Int, in text: String) -> String? {
        let new = String(format: "%04d-%02d-%02d", year, month, day)
        let old = text.prefix { $0.isASCII && ($0.isNumber || "-/".contains($0)) }
        let rest = text[old.endIndex...]
        if Self.day(in: text) != nil { return new + rest }
        // An hour that is being typed.
        if rest.first == "T" || rest.first == " ", (2...3).contains(rest.count), rest.dropFirst().allSatisfy(\.isNumber) { return new + rest }
        guard text.contains(":") else { return new }
        // The calendar has no years before the first one.
        let time = rest.hasSuffix(" BC") ? rest.dropLast(3) : rest
        if time.first == "T" || time.first == " " { return new + time }
        guard time.first == ":", old.count <= 2 else { return nil }
        return "\(new) \(old)\(time)"
    }
}

/// What a number column holds. A server refuses a number outside of it.
public struct NumberLimit: Equatable, Sendable {
    private enum Kind: Equatable {
        case whole
        /// `whole` digits before the point, any number of them when nil. The
        /// digits after `scale` places would be rounded.
        case decimal(whole: Int?, scale: Int)
        case double, single
    }

    private let kind: Kind
    private let isUnsigned: Bool
    /// The smallest and the largest value, where they are written as numbers.
    private var range: ClosedRange<Decimal>?
    /// The largest value of a `decimal`, where it is short enough to read.
    private var largest: String?
    /// Whether a number is kept in the 4 bytes of a `Float`. The driver reads
    /// 1.23 of such a column as 1.2300000190734863.
    fileprivate var isKeptAsFloat: Bool { kind == .single || isCutToFloat }
    private var isCutToFloat = false
    /// Whether the column keeps the nearest binary number for a decimal one.
    var isFloatingPoint: Bool { kind == .double || kind == .single }
    /// PostgreSQL's `NaN` and infinities.
    private let hasWords: Bool

    /// A `numeric` without a precision
    /// (https://www.postgresql.org/docs/current/datatype-numeric.html).
    private static let open = Kind.decimal(whole: 131_072, scale: 16_383)

    init?(catalogType: String, driver: DriverID) {
        guard !catalogType.hasSuffix("[]") else { return nil }
        let words = ReadValueExactness.typeName(catalogType).split(separator: " ").map(String.init)
        isUnsigned = words.contains("unsigned")
        let sizes = ["tinyint": 8, "smallint": 16, "mediumint": 24, "int": 32, "integer": 32, "bigint": 64]
        let name = words.first ?? ""
        if let bits = sizes[name] {
            // SQL Server's `tinyint` alone starts at 0.
            let startsAtZero = isUnsigned || (driver == .sqlserver && name == "tinyint")
            let steps = pow(Decimal(2), startsAtZero ? bits : bits - 1)
            kind = .whole
            range = (startsAtZero ? 0 : -steps)...(steps - 1)
            hasWords = false
            return
        }
        let numbers = ReadValueExactness.typeNumbers(catalogType)
        hasWords = driver == .postgres && name != "money"
        // MySQL's `float(7,2)` cuts a number like a `decimal(7,2)`.
        let isCut = driver == .mysql && numbers.count == 2 && ["float", "double"].contains(name)
        switch name {
        // As a number, since PostgreSQL reads a text by `lc_monetary`, where
        // the point can stand between thousands, and SQL Server reads `1,5`
        // as 15.
        case "money" where driver == .postgres: kind = numbers.first.map { .decimal(whole: nil, scale: $0) } ?? Self.open
        case "money" where driver == .sqlserver, "smallmoney" where driver == .sqlserver:
            let largest = Decimal(name == "money" ? Int64.max : Int64(Int32.max)) / 10_000
            kind = .decimal(whole: nil, scale: 4)
            range = (-largest - Decimal(sign: .plus, exponent: -4, significand: 1))...largest
        // Four digits, as fewer are taken for a year of this century or the
        // last one. The year 0 is left out with them.
        case "year" where driver == .mysql: (kind, range) = (.whole, 1901...2155)
        case "numeric", "decimal",
             _ where isCut:
            guard let precision = numbers.first else {
                kind = Self.open
                return
            }
            let scale = numbers.dropFirst().first ?? 0
            // `numeric(5,2)` has three digits before the point.
            kind = .decimal(whole: precision - scale, scale: scale)
            largest = precision <= 38 && abs(scale) <= 38 ? Self.nines(precision, scale: scale) : nil
            isCutToFloat = name == "float"
        case "real" where driver != .mysql: kind = .single
        case "float" where driver == .mysql: kind = .single
        case "real", "float", "double": kind = .double
        default: return nil
        }
    }

    /// Why the column cannot take `text`; nil when it can.
    func refusal(of text: String) -> CellInput.Refusal? {
        if hasWords, kind != .whole, ["nan", "infinity", "-infinity", "inf", "-inf"].contains(text.lowercased()) { return nil }
        guard SQLNumericLiteral.isValid(text) else { return .noNumber }
        if kind == .whole, text.contains(where: { !$0.isNumber && $0 != "-" && $0 != "+" }) { return .notWhole }
        let places: (first: Int, last: Int)?
        switch Self.places(of: text) {
        case .success(let found): places = found
        case .failure(.tooPrecise):
            if case .decimal(_, let scale) = kind { return .tooPrecise(scale) }
            return .tooSmall
        case .failure(let refusal): return refusal
        }
        // A 0, however it is written.
        guard let places else { return range?.contains(0) == false ? outside : nil }
        let isNegative = text.hasPrefix("-")
        switch kind {
        case .double, .single:
            if isUnsigned, isNegative { return .negative }
            let stored = kind == .double ? Double(text) : Float(text).map(Double.init)
            guard let stored, stored.isFinite else { return .tooLarge }
            return stored == 0 ? .tooSmall : nil
        case .decimal(let whole, let scale):
            if places.last > scale, !isFloat(text, of: scale) { return .tooPrecise(scale) }
            if let whole, places.first > whole || (isUnsigned && isNegative) { return outside }
        case .whole: break
        }
        guard let range else { return nil }
        guard let number = Decimal(string: text, locale: Locale(identifier: "en_US_POSIX")), !number.isNaN else { return .tooLarge }
        return range.contains(number) ? nil : outside
    }

    private var outside: CellInput.Refusal {
        if let range { return .outOfRange(range.lowerBound.description, range.upperBound.description) }
        guard let largest else { return .tooLarge }
        return .outOfRange(isUnsigned ? "0" : "-" + largest, largest)
    }

    /// Whether `text` is how a `Float` of `scale` places is read.
    private func isFloat(_ text: String, of scale: Int) -> Bool {
        guard isCutToFloat, let number = Double(text), let float = Float(text) else { return false }
        return Float(String(format: "%.\(scale)f", number)) == float
    }

    /// Where the first and the last digit of a number stand that are not 0,
    /// counted from the point: 3 and 2 for `120.250`, 4 and -2 for `1200`, -1
    /// and 2 for `0.05`. Nil for 0. An exponent that no column has room for is
    /// refused before anything is calculated with it.
    private static func places(of number: String) -> Result<(first: Int, last: Int)?, CellInput.Refusal> {
        let parts = number.lowercased().split(separator: "e")
        let halves = (parts.first ?? "").drop { $0 == "-" || $0 == "+" }.split(separator: ".", omittingEmptySubsequences: false)
        let whole = halves.first ?? "", fraction = halves.count > 1 ? halves[1] : ""
        var exponent = 0
        if parts.count > 1 {
            guard let written = Int(parts[1]), (-200_000...200_000).contains(written) else {
                return .failure(parts[1].hasPrefix("-") ? .tooPrecise(0) : .tooLarge)
            }
            exponent = written
        }
        let digits = whole + fraction
        guard let first = digits.firstIndex(where: { $0 != "0" }), let last = digits.lastIndex(where: { $0 != "0" }) else {
            return .success(nil)
        }
        let before = digits.distance(from: digits.startIndex, to: first), after = digits.distance(from: last, to: digits.endIndex) - 1
        return .success((whole.count - before + exponent, fraction.count - after - exponent))
    }

    /// Whether two texts write the same number. Every digit counts, of which
    /// a `Decimal` keeps 38.
    static func isSame(_ one: String, _ other: String) -> Bool {
        guard case .success(let place) = places(of: one), case .success(let otherPlace) = places(of: other) else { return false }
        guard let ends = place, let otherEnds = otherPlace else { return place == nil && otherPlace == nil }
        return ends == otherEnds && one.hasPrefix("-") == other.hasPrefix("-") && digits(of: one) == digits(of: other)
    }

    /// Without the zeros before the first and after the last other digit.
    private static func digits(of number: String) -> String {
        let written = number.lowercased().prefix { $0 != "e" }.filter(\.isNumber).drop { $0 == "0" }
        let zeros = written.reversed().prefix { $0 == "0" }.count
        return String(written.dropLast(zeros))
    }

    /// The largest number of `precision` digits.
    private static func nines(_ precision: Int, scale: Int) -> String {
        let nines = String(repeating: "9", count: precision)
        if scale <= 0 { return nines + String(repeating: "0", count: -scale) }
        if scale >= precision { return "0." + String(repeating: "0", count: scale - precision) + nines }
        return "\(nines.dropLast(scale)).\(nines.suffix(scale))"
    }
}

/// How one column is entered.
public struct ColumnInput: Equatable, Sendable {
    /// The type whose values the column holds (`ColumnValueType`).
    public let type: String
    public private(set) var input: CellInput
    public let isNullable: Bool
    private let takesEmptyText: Bool
    /// Whether the column stores a JSON document in a form of its own and
    /// not the text it was given.
    public let isJSONStoredAnew: Bool
    /// The values that the checks of the column list, for an input that
    /// offers them. Empty without such a check. They keep no other value
    /// back: a check can be another one by now, and it is the server that
    /// refuses.
    public var offered: [String] { listed ?? [] }
    private var listed: [String]?
    /// Whether the server fills the values up with blanks, so that `open` is
    /// read back with some behind it (`ColumnText.isBlankFilled`).
    public let isBlankFilled: Bool

    public init(catalogType: String, driver: DriverID?, values: [String]? = nil, isNullable: Bool) {
        type = catalogType
        input = CellInput(catalogType: catalogType, driver: driver, values: values)
        self.isNullable = isNullable
        let isChecked = driver.map(CellInput.checkedDrivers.contains) ?? false
        isBlankFilled = isChecked && ColumnText.isBlankFilled(catalogType)
        if case .choice(let list) = input {
            takesEmptyText = list.contains("")
        } else {
            takesEmptyText = !isChecked || BinaryText.isBinary(catalogType) || ColumnText.takesEmptyText(catalogType)
        }
        // PostgreSQL's `json` keeps the text
        // (https://www.postgresql.org/docs/current/datatype-json.html).
        let name = ReadValueExactness.typeName(catalogType)
        isJSONStoredAnew = isChecked && (name == "jsonb" || (name == "json" && driver != .postgres))
    }

    /// Adds a check that lists `values` and that the server enforces. Where
    /// there are several, those that all of them list are offered. A type with
    /// an input of its own keeps that, and a number that the column cannot
    /// keep is left out.
    mutating func offer(_ values: [String]) {
        guard input.isNumber || (input == .text && !BinaryText.isBinary(type)) else { return }
        var kept: [String] = []
        for value in values where (try? input.sent(value)) != nil {
            let value = isBlankFilled ? ColumnText.withoutFilling(value) : value
            if !kept.contains(value) { kept.append(value) }
        }
        listed = listed.map { listed in listed.filter { value in kept.contains { isAlike($0, value) } } } ?? kept
    }

    /// Whether a server can take the two for one value. Case and accents
    /// count or not by the collation, which is not read here: a value too many
    /// is refused by the server, and one that is missing looks forbidden.
    private func isAlike(_ one: String, _ other: String) -> Bool {
        if one == other { return true }
        if input.isNumber {
            guard let one = Decimal(string: one), let other = Decimal(string: other) else { return false }
            return one == other
        }
        return one.compare(other, options: [.caseInsensitive, .diacriticInsensitive, .widthInsensitive]) == .orderedSame
    }

    /// The same column where MySQL's `TIMESTAMP` is shown in UTC, which it is
    /// when the driver knows the time zone of the session
    /// (`QueryStats.showsTimestampsInUTC`). A time that is entered without a
    /// zone is one in UTC as well then.
    public var shownInUTC: ColumnInput {
        var shown = self
        shown.input = input.shownInUTC
        return shown
    }

    /// `text` as it is sent, nil for NULL. An emptied date or number is NULL:
    /// SQL Server would store 1900-01-01 or 0 for the empty text, and MySQL
    /// without strict mode a zero date.
    public func entered(_ text: String) throws(CellInput.Refusal) -> String? {
        // A label can be of spaces.
        if case .choice(let list) = input, list.contains(text) { return text }
        let isEmpty = text.isEmpty || (input != .text && text.trimmingCharacters(in: .whitespaces).isEmpty)
        guard isEmpty, !takesEmptyText else { return try input.sent(text) }
        guard isNullable else { throw .empty }
        return nil
    }
}
