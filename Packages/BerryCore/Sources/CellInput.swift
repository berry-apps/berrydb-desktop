import BerryDriverKit
import Foundation

/// How the value of a column is entered. The column's type in the catalog
/// decides, and not the value that happens to be in the cell. A type that is
/// not known here is a text the server reads.
public enum CellInput: Equatable, Sendable {
    public enum Clock: Equatable, Sendable {
        /// The column stores what the clock on the wall shows.
        case local
        /// The column stores a moment, shown in UTC.
        case moment
        /// MySQL's `TIMESTAMP`: a moment, shown in the time zone of the
        /// connection.
        case connection
        /// SQL Server's `datetimeoffset`: a moment and its offset, which is a
        /// part of the text.
        case offset
    }

    case text
    case boolean
    case number(NumberLimit)
    case date
    case time
    case timestamp(Clock)
    /// One of these, in the order of the database.
    case choice([String])

    /// - Parameter values: those of an enumerated type, where the type's name
    ///   does not list them.
    public init(catalogType: String?, driver: DriverID?, values: [String]? = nil) {
        self = .text
        // SQLite and libSQL keep any value in any column, whatever type it was
        // declared with (https://www.sqlite.org/flextypegood.html).
        guard let catalogType, let driver, [.postgres, .mysql, .sqlserver].contains(driver) else { return }
        if let values { self = .choice(values); return }
        let name = ReadValueExactness.typeName(catalogType).trimmingCharacters(in: .whitespaces)
        if let limit = NumberLimit(catalogType: catalogType, driver: driver) { self = .number(limit); return }
        switch (name, driver) {
        case ("boolean", .postgres), ("bit", .sqlserver): self = .boolean
        case ("date", _): self = .date
        case ("time", _), ("time without time zone", .postgres), ("time with time zone", .postgres): self = .time
        case ("timestamp without time zone", .postgres), ("datetime", _), ("datetime2", .sqlserver), ("smalldatetime", .sqlserver):
            self = .timestamp(.local)
        case ("timestamp with time zone", .postgres): self = .timestamp(.moment)
        case ("timestamp", .mysql): self = .timestamp(.connection)
        case ("datetimeoffset", .sqlserver): self = .timestamp(.offset)
        case (_, .mysql) where name.hasPrefix("enum"):
            if let values = Self.enumValues(catalogType) { self = .choice(values) }
        default: break
        }
    }

    /// Whether the catalog can hold a list of values for a type of this name:
    /// not for one that is built in.
    static func mayHaveListedValues(_ catalogType: String) -> Bool {
        let builtIn: Set = [
            "text", "character varying", "character", "name", "uuid", "json", "jsonb", "bytea", "xml", "interval", "money", "inet", "cidr",
            "tsvector", "oid", "bit", "bit varying",
        ]
        let name = ReadValueExactness.typeName(catalogType)
        return CellInput(catalogType: catalogType, driver: .postgres) == .text && !builtIn.contains(name) && !name.hasSuffix("[]")
    }

    /// The values of MySQL's `enum('a','it''s')`; nil when the text is not
    /// written like that.
    static func enumValues(_ type: String) -> [String]? {
        guard let open = type.firstIndex(of: "("), type.hasSuffix(")") else { return nil }
        var values: [String] = []
        var rest = type[type.index(after: open)...].dropLast()
        while true {
            guard rest.first == "'" else { return nil }
            rest.removeFirst()
            var value = ""
            while let quote = rest.firstIndex(of: "'") {
                value += rest[..<quote]
                rest = rest[rest.index(after: quote)...]
                guard rest.first == "'" else { break }
                value += "'"
                rest.removeFirst()
            }
            values.append(value)
            if rest.isEmpty { return values }
            guard rest.first == "," else { return nil }
            rest.removeFirst()
        }
    }

    // MARK: Dates

    /// `text` as it is edited: the `Z` of a time that is shown in UTC says
    /// nothing in a column without a time zone, and MySQL refuses it.
    public func edited(_ text: String) -> String {
        guard case .timestamp(let clock) = self, clock != .offset, text.hasSuffix("Z"), Self.day(in: text) != nil else { return text }
        return String(text.dropLast())
    }

    /// `text` as it is sent. A moment is shown in UTC, so one that was typed
    /// without an offset is one in UTC, whatever the time zone of the
    /// connection is.
    public func sent(_ text: String) -> String {
        let text = edited(text)
        guard self == .timestamp(.moment), let day = Self.day(in: text) else { return text }
        let time = text[day.range.upperBound...]
        let isPlain = time.allSatisfy { $0.isASCII && ($0.isNumber || " T:.".contains($0)) }
        guard isPlain else { return text }
        return text + (time.contains(":") ? "+00:00" : " 00:00:00+00:00")
    }

    /// The day at the start of `text`, for a calendar. Nil for what a calendar
    /// cannot show, such as `infinity`, `0000-00-00` or a year before 1.
    public static func day(in text: String) -> (range: Range<String.Index>, year: Int, month: Int, day: Int)? {
        let end = text.firstIndex { !$0.isASCII || !($0.isNumber || $0 == "-") } ?? text.endIndex
        let parts = text[..<end].split(separator: "-", omittingEmptySubsequences: false)
        guard parts.count == 3, parts[0].count == 4, parts[1].count == 2, parts[2].count == 2, !text.hasSuffix("BC"),
              let year = Int(parts[0]), let month = Int(parts[1]), let day = Int(parts[2]), year >= 1,
              BerryValue.daysSince1970(year: year, month: month, day: day) != nil
        else { return nil }
        return (text.startIndex..<end, year, month, day)
    }

    /// `text` with another day and everything after the day as it was.
    public static func setting(year: Int, month: Int, day: Int, in text: String) -> String {
        let new = String(format: "%04d-%02d-%02d", year, month, day)
        guard let old = Self.day(in: text) else { return new }
        return new + text[old.range.upperBound...]
    }
}

/// What a number column holds. A server refuses a number outside of it.
public struct NumberLimit: Equatable, Sendable {
    private enum Kind: Equatable {
        case whole
        /// Digits after this many places are rounded by the servers.
        case decimal(scale: Int)
        /// A `numeric` without a precision, which has no practical limit.
        case open
        case double, single
    }

    private let kind: Kind
    /// The smallest and the largest value, where they are written as numbers.
    public let range: ClosedRange<Decimal>?
    /// PostgreSQL's `NaN` and infinities.
    private let hasWords: Bool

    init?(catalogType: String, driver: DriverID) {
        let words = ReadValueExactness.typeName(catalogType).split(separator: " ").map(String.init)
        let isUnsigned = words.contains("unsigned")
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
        hasWords = driver == .postgres
        switch name {
        case "numeric", "decimal":
            // `numeric(5,2)` has three digits before the point.
            let inside = catalogType.split(separator: "(").dropFirst().first?.split(separator: ")").first ?? ""
            let numbers = inside.split(separator: ",").compactMap { Int($0.trimmingCharacters(in: .whitespaces)) }
            let precision = numbers.first ?? 0, scale = numbers.dropFirst().first ?? 0
            guard (1...38).contains(precision), (0...precision).contains(scale) else {
                (kind, range) = (.open, nil)
                return
            }
            let last = Decimal(sign: .plus, exponent: -scale, significand: 1)
            let largest = Decimal(sign: .plus, exponent: precision - scale, significand: 1) - last
            kind = .decimal(scale: scale)
            range = (isUnsigned ? 0 : -largest)...largest
        case "real" where driver != .mysql, "float" where driver == .mysql: (kind, range) = (.single, nil)
        case "real", "float", "double": (kind, range) = (.double, nil)
        default: return nil
        }
    }

    public enum Refusal: Equatable, Sendable {
        case noNumber, notWhole, tooLarge
        case outOfRange(Decimal, Decimal)
    }

    /// Why the column cannot take `text`; nil when it can.
    public func refusal(of text: String) -> Refusal? {
        let text = text.trimmingCharacters(in: .whitespaces)
        if hasWords, ["nan", "infinity", "-infinity", "inf", "-inf"].contains(text.lowercased()) { return nil }
        guard SQLNumericLiteral.isValid(text) else { return .noNumber }
        switch kind {
        case .open: return nil
        case .double: return Double(text)?.isFinite == false ? .tooLarge : nil
        case .single: return Float(text)?.isFinite == false ? .tooLarge : nil
        case .whole, .decimal: break
        }
        // `Decimal` has no number this close to 0.
        if let number = Double(text), abs(number) < 1e-100 { return kind == .whole && number != 0 ? .notWhole : nil }
        guard let range, var number = Decimal(string: text, locale: Locale(identifier: "en_US_POSIX")), !number.isNaN else { return .tooLarge }
        if case .decimal(let scale) = kind {
            var rounded = Decimal()
            NSDecimalRound(&rounded, &number, scale, .plain)
            number = rounded
        } else if text.contains(where: { !$0.isNumber && $0 != "-" && $0 != "+" }) {
            return .notWhole
        }
        return range.contains(number) ? nil : .outOfRange(range.lowerBound, range.upperBound)
    }
}

/// How one column is entered.
public struct ColumnInput: Equatable, Sendable {
    public let input: CellInput
    public let isNullable: Bool

    public init(input: CellInput, isNullable: Bool) {
        self.input = input
        self.isNullable = isNullable
    }
}
