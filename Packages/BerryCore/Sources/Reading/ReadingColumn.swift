import BerryDriverKit
import Foundation

/// What a reading can do with a column, by the type that the catalog names.
package struct ReadingColumn: Sendable {
    let name: String
    private let type: String
    private let exactType: String?
    private let driver: DriverID

    package init(_ column: ColumnInfo, driver: DriverID) {
        name = column.name
        type = column.declaredType
        exactType = column.exactType
        self.driver = driver
    }

    /// In lower case, without a length and without what follows it, such as
    /// `unsigned`. A type of PostgreSQL can be several words.
    private var typeName: String {
        let name = ReadValueExactness.typeName(type).trimmingCharacters(in: .whitespaces)
        return driver == .postgres ? name : name.split(separator: " ").first.map(String.init) ?? ""
    }

    /// Whether parts can begin at a value of the column: the driver reads it
    /// exactly, and the server compares it in the order of the index. MySQL
    /// sorts an enumerated type by the numbers of its values
    /// (https://dev.mysql.com/doc/refman/8.4/en/enum.html), which the driver
    /// does not read. `datetime` of SQL Server reads a text by the language
    /// of the login
    /// (https://learn.microsoft.com/en-us/sql/t-sql/data-types/datetime-transact-sql).
    /// In SQLite each value has its own type (`parameter(for:dialect:)`).
    var isKey: Bool {
        switch driver {
        case .postgres:
            [
                "smallint", "integer", "bigint", "numeric", "text", "character varying", "character", "uuid", "date",
                "timestamp without time zone", "timestamp with time zone",
            ].contains(typeName)
        case .mysql:
            ["tinyint", "smallint", "mediumint", "int", "bigint", "decimal", "char", "varchar", "date", "datetime"].contains(typeName)
        case .sqlserver:
            [
                "tinyint", "smallint", "int", "bigint", "decimal", "numeric", "char", "varchar", "nchar", "nvarchar",
                "uniqueidentifier", "date", "datetime2",
            ].contains(typeName)
        case .sqlite, .libsql: !BinaryText.isBinary(type)
        default: false
        }
    }

    /// Whether a place between two values can be worked out.
    package var isWholeNumber: Bool {
        ["tinyint", "smallint", "mediumint", "int", "integer", "bigint"].contains(typeName)
    }

    /// A column of SQLite without a type can hold text.
    package var isText: Bool {
        ReferencedTable.isText(type) || (type.isEmpty && (driver == .sqlite || driver == .libsql))
    }

    /// Whether the server groups the values of the column, which some types
    /// have no order or equality for. PostgreSQL groups by their text.
    var canBeListed: Bool {
        if BinaryText.isBinary(type) { return false }
        return switch driver {
        case .sqlserver:
            ![
                "xml", "json", "geography", "geometry", "hierarchyid", "sql_variant", "vector", "timestamp", "rowversion",
            ].contains(typeName)
        case .mysql:
            ![
                "geometry", "point", "linestring", "polygon", "multipoint", "multilinestring", "multipolygon",
                "geometrycollection", "geomcollection", "vector",
            ].contains(typeName)
        default: true
        }
    }

    /// The value to group by, with `column` as the statement names it. The
    /// first characters of a long text stand for it.
    func listed(_ column: String) -> String {
        let length = ReadingMeasure.listedCharacters
        if driver == .postgres {
            return ["smallint", "integer", "bigint", "numeric"].contains(typeName) ? column : "SUBSTR(\(column)::text, 1, \(length))"
        }
        guard isText || typeName == "json" else { return column }
        return "\(driver == .sqlserver ? "SUBSTRING" : "SUBSTR")(\(column), 1, \(length))"
    }

    /// Its number of characters.
    func characters(of column: String) -> String {
        switch driver {
        case .postgres: "LENGTH(\(column)::text)"
        case .mysql: "CHAR_LENGTH(\(column))"
        // `LEN` leaves out blanks at the end
        // (https://learn.microsoft.com/en-us/sql/t-sql/functions/len-transact-sql),
        // and a text of 8,000 bytes joined with another one is cut unless one
        // of them is `max`
        // (https://learn.microsoft.com/en-us/sql/t-sql/language-elements/string-concatenation-transact-sql).
        case .sqlserver: "LEN(CAST(\(column) AS nvarchar(max)) + N'.') - 1"
        default: "LENGTH(\(column))"
        }
    }

    /// Of MySQL, which counts up to 2^64 - 1 in it, more than `Int64` holds.
    private var isUnsignedBigint: Bool { driver == .mysql && typeName == "bigint" && type.lowercased().contains("unsigned") }

    /// Whether `asKey(_:)` reads the column as a text. The driver has no
    /// number above `Int64.max`, and gives a date in the far past or future
    /// in another form than the others.
    private var isKeyReadAsText: Bool { isUnsignedBigint || (driver == .mysql && ["date", "datetime"].contains(typeName)) }

    /// What to select for `parameter(for:dialect:)`, with `column` as the
    /// statement names it.
    func asKey(_ column: String) -> String { isKeyReadAsText ? "CAST(\(column) AS CHAR)" : column }

    /// Nil for a value that would not find its own place again.
    func parameter(for value: BerryValue, dialect: any SQLDialect) -> SQLParameter? {
        switch value {
        case .text(let text) where isKeyReadAsText: return .text(text)
        // A column of SQLite can hold one whatever its type is.
        case .double(let number) where driver == .sqlite || driver == .libsql: return number.isFinite ? .double(number) : nil
        default: break
        }
        guard !value.isNull, dialect.nullSafeEquals(name, value, catalogType: type) != nil else { return nil }
        switch value {
        case .int(let number): return .int(number)
        case .timestamp(let date, let hasTimezone):
            return .text(SQLTimestampText.utc(date, fractionDigits: 6) + (hasTimezone ? "+00:00" : ""))
        case .text(let text), .decimal(let text):
            // The cast of `placeholder(_:)` goes through the code page of the
            // database, which need not be that of the column.
            if driver == .sqlserver, ["char", "varchar"].contains(typeName), !text.utf8.allSatisfy({ $0 < 0x80 }) { return nil }
            return .text(text)
        case .uuid, .date: return value.displayString.map(SQLParameter.text)
        default: return nil
        }
    }

    /// `parameter` with the type of the column, where the server would
    /// otherwise compare the two as another type and not use the index.
    func placeholder(_ parameter: String) -> String {
        switch driver {
        // SQL Server converts the `varchar` of an index to the `nvarchar` of
        // a parameter
        // (https://learn.microsoft.com/en-us/sql/t-sql/data-types/data-type-precedence-transact-sql).
        case .sqlserver: "CAST(\(parameter) AS \(exactType ?? type))"
        // MySQL compares a decimal with a text as two floating-point numbers
        // (https://dev.mysql.com/doc/refman/8.4/en/type-conversion.html).
        case .mysql where typeName == "decimal":
            "CAST(\(parameter) AS DECIMAL(\(ReadValueExactness.typeNumbers(type).map(String.init).joined(separator: ", "))))"
        // MySQL gives a parameter the type of the cast around it
        // (https://dev.mysql.com/doc/refman/8.4/en/prepare.html), for
        // `UNSIGNED` a signed one, so that a text above `Int64.max` became
        // `Int64.max` without an error (`Item_typecast_unsigned::resolve_type`
        // and `Item_param::val_int` in the source of 8.4.3). The inner cast
        // keeps it a text.
        case .mysql where isUnsignedBigint: "CAST(CAST(\(parameter) AS CHAR) AS UNSIGNED)"
        // PostgreSQL gives a value without a type that of the column.
        //
        // A date of MySQL is never cast, since it can have a month or day 0.
        // With NO_ZERO_DATE and NO_ZERO_IN_DATE a condition with
        // `CAST('2024-00-00' AS date)` left no row and gave no error (MySQL
        // 8.4.13): a count would be too small without a word. As the text
        // parameter of a prepared statement, which the driver sends, the value
        // found the right rows there and on MariaDB 11.8.10.
        default: parameter
        }
    }
}
