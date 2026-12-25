import BerryDriverKit
import CFreeTDS
import Foundation

/// Sends a batch, with values apart from its text as a call of
/// `sp_executesql`
/// (https://learn.microsoft.com/en-us/sql/relational-databases/system-stored-procedures/sp-executesql-transact-sql).
enum SQLServerCall {
    /// As `dbsqlexec` answers, so the caller reads both alike.
    static func send(_ sql: String, binding: [TypedParameter], on dbproc: OpaquePointer) -> RETCODE {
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

    /// The server converts the text it is sent to the declared type.
    static func declaration(of parameter: TypedParameter) -> String {
        let text = text(of: parameter)
        let type = switch parameter.type {
        case .text: (text?.utf16.count ?? 0) > 4000 ? "nvarchar(max)" : "nvarchar(4000)"
        case .integer: "bigint"
        case .decimal: decimalType(for: text ?? "")
        case .boolean: "bit"
        case .date: "date"
        case .timestamp: hasOffset(text ?? "") ? "datetimeoffset" : "datetime2"
        }
        return "\(parameter.name) \(type)" + (text?.isEmpty == true ? " = N''" : "")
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
