import Foundation

/// The value a text stands for in a column. The column's type decides, not
/// the look of the text: `00123` is a number in an `integer` column and five
/// characters in a `varchar` one.
public struct ColumnText: Sendable {
    private enum Kind {
        case binary
        case integer
        /// Decimal and floating point.
        case number
        /// DynamoDB's number. It converts no string to one, and refuses a
        /// string for a key of this type (checked on dynamodb-local 3.3.2).
        case unconvertedNumber
        /// Any other named type. The server reads the text itself, as a date,
        /// a UUID, a user-defined type and so on.
        case text
        /// Nothing says what the column holds, or it can hold anything.
        case unknown
    }

    private let kind: Kind

    /// `catalogType` is the type as the catalog names it, nil when it is not
    /// known.
    public init(catalogType: String?) {
        kind = Self.kind(of: catalogType)
    }

    private static func kind(of catalogType: String?) -> Kind {
        guard let catalogType else { return .unknown }
        if BinaryText.isBinary(catalogType) { return .binary }
        // The first word, so that `int unsigned` and `double precision` are
        // found. An array such as `integer[]` is one word and stays text.
        let words = ReadValueExactness.typeName(catalogType).split(separator: " ")
        switch words.first ?? "" {
        case "tinyint", "smallint", "mediumint", "int", "integer", "bigint", "int2", "int4", "int8", "year":
            return .integer
        case "decimal", "numeric", "real", "double", "float", "float4", "float8", "money", "smallmoney":
            return .number
        case "number", "n":
            return .unconvertedNumber
        // `bit` is a number on MySQL, digits on PostgreSQL and a truth value on
        // SQL Server, and the type does not tell them apart. The dialect
        // writes the value in the form its server reads (`BitLiteralWriting`).
        case "", "any", "sql_variant", "bit", "null":
            return .unknown
        default:
            return .text
        }
    }

    /// Whether an empty text can be a value of a column of the catalog's
    /// `catalogType`. Elsewhere a server refuses it, or stores what nobody
    /// wrote: SQL Server has 0 and 1900-01-01 for it. A type with a name that
    /// is not known here can be one of characters.
    public static func takesEmptyText(_ catalogType: String) -> Bool {
        switch kind(of: catalogType) {
        case .binary, .integer, .number, .unconvertedNumber: return false
        case .text, .unknown: break
        }
        let name = ReadValueExactness.typeName(catalogType)
        switch name.split(separator: " ").first ?? "" {
        case "date", "time", "timetz", "datetime", "datetime2", "smalldatetime", "datetimeoffset", "timestamp", "timestamptz",
             "interval", "bit", "bool", "boolean", "uuid", "uniqueidentifier", "json", "jsonb", "enum":
            return false
        default:
            return !name.hasSuffix("[]")
        }
    }

    /// Whether the catalog's `catalogType` is one of characters whose values
    /// the server fills up with blanks. The blanks at the end say nothing
    /// there: `character` of PostgreSQL
    /// (https://www.postgresql.org/docs/current/datatype-character.html),
    /// `char` and `nchar` of SQL Server
    /// (https://learn.microsoft.com/en-us/sql/t-sql/language-elements/string-comparison-assignment),
    /// and `CHAR` of MySQL, which takes them off when it is read
    /// (https://dev.mysql.com/doc/refman/8.4/en/char.html). SQLite fills up
    /// nothing, whatever a column is declared as.
    public static func isBlankFilled(_ catalogType: String) -> Bool {
        ["character", "char", "nchar", "bpchar"].contains(ReadValueExactness.typeName(catalogType).trimmingCharacters(in: .whitespaces))
    }

    /// `text` as a column that fills up its values means it.
    public static func withoutFilling(_ text: String) -> String {
        var scalars = Substring(text).unicodeScalars
        while scalars.last == " " { scalars.removeLast() }
        return String(scalars)
    }

    /// Whether the catalog's `catalogType` is `bit` or `bit varying`.
    static func isBit(_ catalogType: String?) -> Bool {
        guard let catalogType else { return false }
        return ["bit", "bit varying", "varbit"].contains(ReadValueExactness.typeName(catalogType).trimmingCharacters(in: .whitespaces))
    }

    /// The value of `text` typed into a cell that holds none, or nil when it
    /// is only part of a binary value (`BinaryText`).
    ///
    /// Text that is no number of the column's kind stays text, for the server
    /// to convert or refuse. A decimal keeps the digits it was typed with,
    /// where `Double` has about 16.
    public func typed(_ text: String) -> BerryValue? {
        switch kind {
        case .binary:
            return BinaryText.value(of: text)
        case .integer:
            return Int64(text).map(BerryValue.int) ?? .text(text)
        case .number, .unconvertedNumber:
            if let integer = Int64(text) { return .int(integer) }
            guard SQLNumericLiteral.isValid(text), Double(text)?.isFinite == true else { return .text(text) }
            return .decimal(text)
        case .text:
            return .text(text)
        case .unknown:
            // A number only if it is written back the way it was typed, so
            // that a code such as `00123` or `1e5` loses nothing.
            if let integer = Int64(text), String(integer) == text { return .int(integer) }
            if let double = Double(text), double.isFinite, String(double) == text { return .double(double) }
            return .text(text)
        }
    }

    /// The value of `text` read from a file or the clipboard, or nil as in
    /// `typed`. A server that converts strings is left to do it, and refuses
    /// `7.5` for an integer that it would round if it came as a number.
    public func imported(_ text: String) -> BerryValue? {
        switch kind {
        case .binary, .unconvertedNumber: typed(text)
        case .integer, .number, .text, .unknown: .text(text)
        }
    }
}
