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

    /// Those whose columns hold only values of their type.
    fileprivate static let checkedDrivers: Set<DriverID> = [.postgres, .mysql, .sqlserver]

    /// Why a column cannot take a text.
    public enum Refusal: Error, Equatable {
        case noNumber, notWhole, tooLarge, negative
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
    /// as another one.
    func sent(_ text: String) throws(Refusal) -> String {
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
        case .temporal(let column): return try column.sent(trimmed)
        // MySQL takes digits that are no label for a position in the list,
        // and stores an empty text for the rest without strict mode
        // (https://dev.mysql.com/doc/refman/8.4/en/enum.html).
        case .choice(let values):
            guard values.contains(text) else { throw .notListed }
            return text
        }
    }

    /// `text` as it is edited.
    public func edited(_ text: String) -> String {
        if case .temporal(let column) = self { column.edited(text) } else { text }
    }

    /// Whether the name of a PostgreSQL type leaves open what its columns
    /// take: that of an enumerated type, of a domain, and `money`, whose
    /// digits depend on a setting.
    static func needsValueType(_ catalogType: String) -> Bool {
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
    /// 8.4.13 and MariaDB 11.8.10, also with `NO_BACKSLASH_ESCAPES`.
    static func enumValues(_ type: String) -> [String]? {
        guard let open = type.firstIndex(of: "("), type.hasSuffix(")") else { return nil }
        let escapes: [Unicode.Scalar: Unicode.Scalar] = ["n": "\n", "r": "\r", "0": "\0"]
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
        /// Digits after this many places would be rounded.
        case decimal(scale: Int)
        /// A `numeric` without a precision, which has no practical limit.
        case open
        case double, single
    }

    private let kind: Kind
    private let isUnsigned: Bool
    /// The smallest and the largest value, where they are written as numbers.
    private let range: ClosedRange<Decimal>?
    /// PostgreSQL's `NaN` and infinities.
    private let hasWords: Bool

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
        switch name {
        // As a number, since PostgreSQL reads a text by `lc_monetary`, where
        // the point can stand between thousands, and SQL Server reads `1,5`
        // as 15.
        case "money" where driver == .postgres:
            if let scale = numbers.first { kind = .decimal(scale: scale) } else { kind = .open }
            range = nil
        case "money" where driver == .sqlserver, "smallmoney" where driver == .sqlserver:
            let largest = Decimal(name == "money" ? Int64.max : Int64(Int32.max)) / 10_000
            kind = .decimal(scale: 4)
            range = (-largest - Decimal(sign: .plus, exponent: -4, significand: 1))...largest
        // Four digits, as fewer are taken for a year of this century or the
        // last one. The year 0 is left out with them.
        case "year" where driver == .mysql: (kind, range) = (.whole, 1901...2155)
        // MySQL's `float(7,2)` cuts a number like a `decimal(7,2)`.
        case "numeric", "decimal", "float" where driver == .mysql && numbers.count == 2, "double" where driver == .mysql && numbers.count == 2:
            // `numeric(5,2)` has three digits before the point.
            guard let precision = numbers.first else {
                (kind, range) = (.open, nil)
                return
            }
            let scale = numbers.dropFirst().first ?? 0
            kind = .decimal(scale: scale)
            // `Decimal` has no more digits than these.
            guard precision <= 38, abs(scale) <= 38 else {
                range = nil
                return
            }
            let last = Decimal(sign: .plus, exponent: -scale, significand: 1)
            let largest = Decimal(sign: .plus, exponent: precision - scale, significand: 1) - last
            range = (isUnsigned ? 0 : -largest)...largest
        case "real" where driver != .mysql, "float" where driver == .mysql: (kind, range) = (.single, nil)
        case "real", "float", "double": (kind, range) = (.double, nil)
        default: return nil
        }
    }

    /// Why the column cannot take `text`; nil when it can.
    func refusal(of text: String) -> CellInput.Refusal? {
        if hasWords, kind != .whole, ["nan", "infinity", "-infinity", "inf", "-inf"].contains(text.lowercased()) { return nil }
        guard SQLNumericLiteral.isValid(text) else { return .noNumber }
        switch kind {
        case .open, .double, .single:
            if isUnsigned, text.hasPrefix("-"), Double(text) != 0 { return .negative }
            if kind == .double, Double(text)?.isFinite == false { return .tooLarge }
            if kind == .single, Float(text)?.isFinite == false { return .tooLarge }
            return nil
        case .whole where text.contains(where: { !$0.isNumber && $0 != "-" && $0 != "+" }): return .notWhole
        case .decimal(let scale):
            if let place = Self.lastPlace(of: text), place > scale { return .tooPrecise(scale) }
        case .whole: break
        }
        guard let range else { return nil }
        guard let number = Decimal(string: text, locale: Locale(identifier: "en_US_POSIX")), !number.isNaN else {
            // `Decimal` has no number this close to 0 or this far from it.
            return abs(Double(text) ?? 1) < 1 ? nil : .tooLarge
        }
        return range.contains(number) ? nil : .outOfRange(range.lowerBound.description, range.upperBound.description)
    }

    /// How many places after the decimal point the last digit of a number
    /// stands that is not 0: 2 for `1.250`, -2 for `1200`. Nil for 0.
    private static func lastPlace(of number: String) -> Int? {
        let parts = number.lowercased().split(separator: "e")
        let halves = (parts.first ?? "").split(separator: ".", omittingEmptySubsequences: false)
        let fraction = halves.count > 1 ? String(halves[1]) : ""
        let digits = String(halves.first ?? "") + fraction
        guard let last = digits.lastIndex(where: { ("1"..."9").contains($0) }) else { return nil }
        let zeros = digits.distance(from: last, to: digits.endIndex) - 1
        let exponent = parts.count > 1 ? Int(parts[1]) ?? 0 : 0
        return fraction.count - zeros - exponent
    }
}

/// How one column is entered.
public struct ColumnInput: Equatable, Sendable {
    /// The type whose values the column holds (`ColumnValueType`).
    public let type: String
    public let input: CellInput
    public let isNullable: Bool
    private let takesEmptyText: Bool
    /// Whether the column stores a JSON document in a form of its own and
    /// not the text it was given.
    public let isJSONStoredAnew: Bool

    public init(catalogType: String, driver: DriverID?, values: [String]? = nil, isNullable: Bool) {
        type = catalogType
        input = CellInput(catalogType: catalogType, driver: driver, values: values)
        self.isNullable = isNullable
        let isChecked = driver.map(CellInput.checkedDrivers.contains) ?? false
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
