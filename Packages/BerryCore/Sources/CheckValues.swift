import BerryDriverKit

/// The values that a check constraint lists for one column.
///
/// Every server writes `status IN ('new', 'open')` back in a form of its own.
/// Observed with PostgreSQL 12 and 18, MySQL 8.4.13, MariaDB 11.8.10 and SQL
/// Server 2019; SQLite and libSQL keep the text as it was typed:
///
///     PostgreSQL, text     CHECK ((status = ANY (ARRAY['new'::text, 'open'::text])))
///     PostgreSQL, varchar  CHECK (((status)::text = ANY ((ARRAY['new'::character varying, …])::text[])))
///     MySQL                (`status` in (_utf8mb4'new',_utf8mb4'open'))
///     MariaDB              `status` in ('new','open')
///     SQL Server           ([status]='open' OR [status]='new')
///
/// These forms are read, with `OR` between them and with `status IS NULL`.
/// Any other one gives nothing: a range, a function, `AND`, `NOT`, a
/// collation, a second column. So does a list with NULL in it. Compared with
/// NULL a value is neither equal nor different, and a check refuses only what
/// is false, so that one takes every value.
public enum CheckValues {
    /// The values that a check allows for `column`. Nil when the text has
    /// another form, or is about another column.
    ///
    /// - Parameter definition: the condition, or the constraint with `CHECK`
    ///   before it. On MySQL not the text of
    ///   `information_schema.CHECK_CONSTRAINTS`, where a character that is not
    ///   ASCII is another one. Whether the check is enforced is for the caller
    ///   to know (`TableCheck.isEnforced`): the condition does not say it.
    public static func values(of definition: String, column: String, driver: DriverID) -> [String]? {
        guard let list = list(in: definition, driver: driver), isSame(list.column, column, driver: driver) else { return nil }
        return list.values
    }

    /// The same with the column the check names.
    static func list(in definition: String, driver: DriverID) -> (column: String, values: [String])? {
        guard [.postgres, .mysql, .sqlserver, .sqlite, .libsql].contains(driver) else { return nil }
        var reader = Reader(driver: driver, rest: CatalogToken.all(
            in: definition, readsBackslashes: driver == .mysql, readsArrays: driver == .postgres
        ).filter { $0.kind != .comment }[...])
        guard let values = reader.constraint(), !values.isEmpty, let column = reader.column else { return nil }
        // SQL Server turns the list around. It keeps the order of a condition
        // that was typed with OR, which looks the same.
        var seen: Set<String> = []
        return (column, (driver == .sqlserver ? values.reversed() : values).filter { seen.insert($0).inserted })
    }

    /// PostgreSQL alone writes the name of the column as it is. The others
    /// keep it as it was typed in the check.
    static func isSame(_ name: String, _ other: String, driver: DriverID) -> Bool {
        driver == .postgres ? name == other : name.lowercased() == other.lowercased()
    }

    /// Reads from the front. A part that is not there leaves the reader
    /// somewhere behind it, so what tries two forms goes back to a copy.
    private struct Reader {
        let driver: DriverID
        var rest: ArraySlice<CatalogToken>
        /// The one column of the check, once it was named.
        var column: String?

        mutating func constraint() -> [String]? {
            guard acceptWord("CHECK") else {
                guard let values = condition(), rest.isEmpty else { return nil }
                return values
            }
            guard accept("("), let values = condition(), accept(")") else { return nil }
            // NOT VALID and NO INHERIT. One that is NOT ENFORCED refuses
            // nothing.
            let isKnown = rest.allSatisfy { token in ["NOT", "VALID", "NO", "INHERIT"].contains { token.isWord($0) } }
            return isKnown ? values : nil
        }

        private mutating func condition() -> [String]? {
            guard var values = term() else { return nil }
            while acceptWord("OR") {
                guard let more = term() else { return nil }
                values += more
            }
            return values
        }

        private mutating func term() -> [String]? {
            let start = self
            if let values = comparison() { return values }
            self = start
            guard accept("("), let values = condition(), accept(")") else { return nil }
            return values
        }

        private mutating func comparison() -> [String]? {
            let start = self
            if acceptColumn() {
                if acceptWord("IS") { return acceptWord("NULL") ? [] : nil }
                if acceptWord("IN") { return accept("(") ? values(until: ")") : nil }
                if acceptEquals() {
                    guard driver == .postgres, acceptWord("ANY") else { return value().map { [$0] } }
                    guard accept("("), let values = array(), accept(")") else { return nil }
                    return values
                }
            }
            self = start
            guard let value = value(), acceptEquals(), acceptColumn() else { return nil }
            return [value]
        }

        /// `(status)::text` too, which has the text of the column. A cast to
        /// `character varying(2)` would cut it.
        private mutating func acceptColumn() -> Bool {
            if accept("(") {
                guard acceptColumn(), accept(")") else { return false }
            } else {
                guard let token = rest.first, token.kind == .quotedName || (token.kind == .word && token.text.first?.isNumber == false),
                      CheckValues.isSame(column ?? token.name, token.name, driver: driver) else { return false }
                column = token.name
                rest.removeFirst()
            }
            guard driver == .postgres, accept(":") else { return true }
            return accept(":") && acceptWord("text")
        }

        /// SQLite takes `==` as well.
        private mutating func acceptEquals() -> Bool {
            guard accept("=") else { return false }
            if driver == .sqlite || driver == .libsql { _ = accept("=") }
            return true
        }

        private mutating func array() -> [String]? {
            if accept("(") {
                guard let values = array(), accept(")"), accept(":"), accept(":"), acceptWord("text"), accept("["), accept("]") else { return nil }
                return values
            }
            return acceptWord("ARRAY") && accept("[") ? values(until: "]") : nil
        }

        private mutating func values(until end: String) -> [String]? {
            var values: [String] = []
            repeat {
                guard let value = value() else { return nil }
                values.append(value)
            } while accept(",")
            return accept(end) ? values : nil
        }

        /// Numbers stand in parentheses on SQL Server, and MySQL writes
        /// `-(3)`.
        private mutating func value() -> String? {
            var value: String?
            if accept("(") {
                value = self.value()
                guard accept(")") else { return nil }
            } else if accept("-") {
                let isInside = accept("(")
                value = number().map { "-" + $0 }
                if isInside, !accept(")") { return nil }
            } else {
                value = string() ?? number()
            }
            guard let value else { return nil }
            while driver == .postgres, accept(":") {
                guard accept(":"), acceptCast(of: value) else { return nil }
            }
            return value
        }

        /// Only types that keep the whole value: `character varying(1)` cuts
        /// a text, and a whole number loses what is behind the point.
        private mutating func acceptCast(of value: String) -> Bool {
            if acceptWord("text") || acceptWord("bpchar") { return true }
            if acceptWord("character") { return acceptWord("varying") }
            guard SQLNumericLiteral.isValid(value) else { return false }
            if acceptWord("numeric") || acceptWord("real") { return true }
            if acceptWord("double") { return acceptWord("precision") }
            return !value.contains { ".eE".contains($0) } && (acceptWord("integer") || acceptWord("bigint") || acceptWord("smallint"))
        }

        /// Digits, and a point between them. SQLite gives a column of text
        /// the number and not its digits, `2.5` for `2.50`.
        private mutating func number() -> String? {
            guard let whole = acceptDigits(), whole == "0" || !whole.hasPrefix("0") else { return nil }
            guard accept(".") else { return whole }
            guard let fraction = acceptDigits() else { return nil }
            if driver == .sqlite || driver == .libsql, fraction.hasSuffix("0") { return nil }
            return "\(whole).\(fraction)"
        }

        private mutating func acceptDigits() -> String? {
            guard let token = rest.first, token.kind == .word, token.text.allSatisfy({ $0.isASCII && $0.isNumber }) else { return nil }
            rest.removeFirst()
            return token.text
        }

        /// A text of MySQL has its character set before it. SHOW CREATE TABLE
        /// writes `?` for a character of `_latin1` that is not ASCII.
        private mutating func string() -> String? {
            let prefixes: [String] = switch driver {
            case .mysql: ["_utf8mb4", "_utf8mb3", "_utf8"]
            case .sqlserver: ["N"]
            default: []
            }
            if let first = rest.first, prefixes.contains(where: first.isWord) { rest.removeFirst() }
            // With a combining mark behind it, a quote is another character.
            guard let token = rest.first, token.kind == .string, token.source.count >= 2, token.source.last == "'", token.source.first == "'"
            else { return nil }
            rest.removeFirst()
            if driver == .mysql { return CellInput.enumValues("(\(token.source))")?.first }
            // Two of them can stand for one, by standard_conforming_strings
            // (https://www.postgresql.org/docs/current/runtime-config-compatible.html).
            if driver == .postgres, token.source.contains("\\\\") { return nil }
            // The server reads a line that ends in a backslash as one with
            // the next line (`SQLQuoting.transactSQL`).
            if driver == .sqlserver, ["\\\n", "\\\r\n", "\\\r"].contains(where: { token.source.contains($0) }) { return nil }
            return token.name
        }

        private mutating func accept(_ symbol: String) -> Bool {
            guard let token = rest.first, token.kind == .symbol, token.text == symbol else { return false }
            rest.removeFirst()
            return true
        }

        private mutating func acceptWord(_ word: String) -> Bool {
            guard rest.first?.isWord(word) == true else { return false }
            rest.removeFirst()
            return true
        }
    }
}
