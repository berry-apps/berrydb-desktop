import BerryDriverKit
import CFreeTDS
import Foundation

/// Sends a batch, with values apart from its text as a call of
/// `sp_executesql`
/// (https://learn.microsoft.com/en-us/sql/relational-databases/system-stored-procedures/sp-executesql-transact-sql).
enum SQLServerCall {
    /// As `dbsqlexec` answers, so the caller reads both alike. Every text for
    /// the server goes through here, and is refused when `dbcmd` would read
    /// only a part of it.
    static func send(_ sql: String, binding: [TypedParameter] = [], on dbproc: OpaquePointer) throws -> RETCODE {
        try StatementText.requireWhole(sql)
        guard !binding.isEmpty else {
            dbcmd(dbproc, sql)
            return dbsqlexec(dbproc)
        }
        let texts = [sql, binding.map(declaration).joined(separator: ", ")] + binding.map(text)
        // DB-Library keeps the address of each value and reads it in
        // `dbrpcsend`.
        var buffers: [UnsafeMutableBufferPointer<UInt8>] = []
        defer { buffers.forEach { $0.deallocate() } }
        guard dbrpcinit(dbproc, "sp_executesql", 0) == SUCCEED else { return FAIL }
        for (index, text) in texts.enumerated() {
            let bytes = Array((text ?? "").utf8)
            let buffer = UnsafeMutableBufferPointer<UInt8>.allocate(capacity: bytes.count)
            _ = buffer.initialize(from: bytes)
            buffers.append(buffer)
            let name = index < 2 ? nil : binding[index - 2].name
            // An empty value is left out and takes its default: with a
            // length of 0 DB-Library sends NULL (`dbrpcparam` in FreeTDS
            // 1.6.5 `src/dblib/rpc.c`).
            if text?.isEmpty == true { continue }
            // As VARCHAR, up to 4000 bytes go as NVARCHAR; NTEXT goes as
            // NVARCHAR(MAX) (the same function, and `tds_set_param_type` in
            // `src/tds/data.c`).
            let type = bytes.count > 4000 ? SYBNTEXT : SYBVARCHAR
            guard dbrpcparam(
                dbproc, name, 0, Int32(type), -1, DBINT(bytes.count), bytes.isEmpty ? nil : buffer.baseAddress
            ) == SUCCEED else {
                cfreetds_dbrpcreset(dbproc)
                return FAIL
            }
        }
        guard dbrpcsend(dbproc) == SUCCEED else { return FAIL }
        return dbsqlok(dbproc)
    }

    /// A batch that answers with its own plan and ends before `sql`. Sent with
    /// values, it holds the plan of `sql` for them: the server generally
    /// compiles the statements of a batch before it runs the first one
    /// (https://learn.microsoft.com/en-us/archive/blogs/conor_cunningham_msft/conor-vs-dynamic-sql-vs-procedures-vs-plan-quality-for-parameterized-queries),
    /// looks at the values of `sp_executesql` as it does
    /// (https://learn.microsoft.com/en-us/sql/relational-databases/query-processing-architecture-guide#parameter-sensitivity),
    /// and executes nothing that follows a RETURN
    /// (https://learn.microsoft.com/en-us/sql/t-sql/language-elements/return-transact-sql).
    ///
    /// `mark` is another one for each call. A text the server has seen before
    /// gets the plan it kept, which was made for the values of that time.
    static func compiled(_ sql: String, mark: String) -> String {
        """
        SELECT /* \(mark) */ p.query_plan AS [Microsoft SQL Server 2005 XML Showplan] FROM sys.dm_exec_requests r \
        CROSS APPLY sys.dm_exec_text_query_plan(r.plan_handle, 0, -1) p WHERE r.session_id = @@SPID;
        RETURN;
        \(sql)
        """
    }

    /// The showplan of `compiled` without the statements before the one that
    /// was asked about. Nil when the server made no plan for that one, as for
    /// a procedure, whose plan is apart, and for a table that is not there.
    static func ownPlan(in showplan: String, mark: String) -> String? {
        let bytes = Array(showplan.utf8)
        let statements = topStatements(in: bytes)
        guard statements.count > 1, let first = statements.first, let last = statements.last else { return nil }
        let own = String(decoding: bytes[last], as: UTF8.self)
        guard own.contains("<QueryPlan"), !own.contains(mark) else { return nil }
        let head = String(decoding: bytes[..<first.lowerBound], as: UTF8.self)
        return head + own + String(decoding: bytes[last.upperBound...], as: UTF8.self)
    }

    /// Where each statement of the batch stands, without the statements inside
    /// one. Not read as XML, since the text is shown and saved as it came.
    private static func topStatements(in bytes: [UInt8]) -> [Range<Int>] {
        var found: [Range<Int>] = []
        var depth = 0, start = 0, offset = 0
        var list: Int?
        while let open = bytes[offset...].firstIndex(of: UInt8(ascii: "<")) {
            // Within a value `<` is written `&lt;`, and `>` can stand as it is.
            var end = open + 1, isInValue = false
            while end < bytes.count, isInValue || bytes[end] != UInt8(ascii: ">") {
                if bytes[end] == UInt8(ascii: "\"") { isInValue.toggle() }
                end += 1
            }
            guard end < bytes.count else { return [] }
            offset = end + 1
            let isEnd = bytes[open + 1] == UInt8(ascii: "/"), isEmpty = bytes[end - 1] == UInt8(ascii: "/")
            if isEnd {
                depth -= 1
                if depth == list { return found }
            } else {
                if list == nil, bytes[(open + 1)...].starts(with: Array("Statements".utf8)) {
                    list = depth
                } else if let list, depth == list + 1 {
                    start = open
                }
                if !isEmpty { depth += 1 }
            }
            if isEnd || isEmpty, let list, depth == list + 1 { found.append(start..<offset) }
        }
        return []
    }

    /// `sql` for a session that answers with plans. There the server answers
    /// a call with values with nothing at all, and `EXEC sp_executesql` with
    /// a plan of the EXEC (observed on SQL Server 16.0.4335.5). So the
    /// parameters are declared and have no values, which gives the plan for
    /// any value: the server does not look at the value of a variable, and
    /// with `OPTION (RECOMPILE)` only as the statement runs
    /// (https://learn.microsoft.com/en-us/sql/relational-databases/query-processing-architecture-guide#parameter-sensitivity).
    static func planned(_ sql: String, declaring parameters: [TypedParameter]) -> String {
        guard !parameters.isEmpty else { return sql }
        return "DECLARE " + parameters.map { "\($0.name) \(type(of: $0))" }.joined(separator: ", ") + "; " + sql
    }

    static func declaration(of parameter: TypedParameter) -> String {
        "\(parameter.name) \(type(of: parameter))" + (text(of: parameter)?.isEmpty == true ? " = N''" : "")
    }

    /// The server converts the text it is sent to this type.
    private static func type(of parameter: TypedParameter) -> String {
        let written = text(of: parameter) ?? ""
        return switch parameter.type {
        case .text: written.utf16.count > 4000 ? "nvarchar(max)" : "nvarchar(4000)"
        case .integer: "bigint"
        case .decimal: decimalType(for: written)
        case .boolean: "bit"
        case .date: "date"
        case .timestamp: hasOffset(written) ? "datetimeoffset" : "datetime2"
        }
    }

    /// Nil for NULL.
    static func text(of parameter: TypedParameter) -> String? {
        switch parameter.value {
        case .null: nil
        case .bool(let value): value ? "1" : "0"
        case .int(let value): String(value)
        case .double(let value): String(value)
        case .text(let value): value
        }
    }

    /// Wide enough for the digits written, since a value is rounded to the
    /// scale of its type without a word.
    private static func decimalType(for text: String) -> String {
        let parts = text.split(separator: ".", omittingEmptySubsequences: false)
        let whole = parts[0].filter(\.isNumber).count
        let scale = parts.count > 1 ? parts[1].count : 0
        return "decimal(\(min(max(whole + scale, 1), 38)), \(min(scale, 38)))"
    }

    /// `+07:00` or `Z` after the time.
    private static func hasOffset(_ text: String) -> Bool {
        guard let time = text.firstIndex(of: ":") else { return false }
        return text[time...].contains { "Zz+-".contains($0) }
    }
}
