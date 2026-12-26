import BerryDriverKit
import Foundation

public enum ExportFormat: Sendable {
    /// `formulaProtection` keeps text cells from running as formulas when
    /// the file is opened in a spreadsheet (see `CSVFormulaProtection`). On
    /// by default; a file meant for another program can turn it off to get
    /// every value exactly as stored.
    case csv(
        delimiter: String = ",", header: Bool = true, encoding: String.Encoding = .utf8,
        formulaProtection: Bool = true
    )
    case jsonArray
    case ndjson
 /// INSERT statements — multi-row VALUES batched at `batchSize`,
    /// optionally prefixed with a DDL header (CREATE TABLE …). `rules` says
    /// what the server asks for around a generated or an identity column.
    case sqlInsert(
        table: TableRef, dialect: any SQLDialect, batchSize: Int = 100, ddlHeader: String? = nil,
        rules: TableInsertRules = TableInsertRules()
    )
    /// An Excel workbook with one sheet (`WorkbookRowEncoder`), named after
    /// what was exported.
    case xlsx(sheetName: String)
}

/// What an export wrote.
public struct ExportOutcome: Equatable, Sendable {
    public let rowCount: Int
    /// The columns in which a number or a date was written as text, because
    /// the format cannot hold it as it is. Only a workbook names any.
    public let columnsWrittenAsText: [String]
}

/// Streaming exporter: rows are encoded and
/// appended to the file batch by batch — RAM stays flat regardless of result
/// size.
public enum ExportEngine {
    /// Export a live stream (no auto-LIMIT — the caller builds the stream).
    /// Returns the number of exported rows.
    ///
    /// The rows go to a file of their own that takes the place of `url`
    /// once it is complete. An export that fails or is cancelled leaves no
    /// file, since half a CSV looks like a complete one, and leaves a file
    /// that was at `url` before as it was. `onProgress` gets the rows
    /// written so far, once per batch.
    @discardableResult
    public static func export(
        stream: AsyncThrowingStream<ResultEvent, Error>,
        to url: URL,
        format: ExportFormat,
        onProgress: (@Sendable (Int) -> Void)? = nil
    ) async throws -> Int {
        try await outcome(ofExporting: stream, to: url, format: format, onProgress: onProgress).rowCount
    }

    /// `export(stream:to:format:onProgress:)`, with what the format had to
    /// change besides the number of rows.
    public static func outcome(
        ofExporting stream: AsyncThrowingStream<ResultEvent, Error>,
        to url: URL,
        format: ExportFormat,
        onProgress: (@Sendable (Int) -> Void)? = nil
    ) async throws -> ExportOutcome {
        // The folder the system makes for an item that is to replace
        // another one, on the volume of `url`
        // (https://developer.apple.com/documentation/foundation/filemanager/searchpathdirectory/itemreplacementdirectory).
        // A sandboxed app has access to the file picked in the save panel
        // but not to the folder it is in, so the part cannot stand beside
        // it. Tried on macOS 27.3 under `sandbox-exec` with a profile that
        // allows writing to that one file only: the part took the place of
        // an existing file and of a missing one, and a file beside it was
        // refused.
        let files = FileManager.default
        let folder = try files.url(for: .itemReplacementDirectory, in: .userDomainMask, appropriateFor: url, create: true)
        defer { try? files.removeItem(at: folder) }
        let part = folder.appendingPathComponent(url.lastPathComponent)
        // A result with nothing to write is still an exported file.
        files.createFile(atPath: part.path, contents: nil)
        let file = try FileHandle(forWritingTo: part)
        defer { try? file.close() }
        let outcome = try await encode(
            stream, format: format, onProgress: onProgress,
            write: { try file.write(contentsOf: $0) },
            startOver: { try file.truncate(atOffset: 0) }
        )
        try file.close()
        if files.fileExists(atPath: url.path) {
            _ = try files.replaceItemAt(url, withItemAt: part)
        } else {
            try files.moveItem(at: part, to: url)
        }
        return outcome
    }

    /// Append one exported stream to an already-open handle — lets a caller
    /// (e.g. `BackupService`) concatenate many objects' data into one file,
    /// interleaved with its own text (DDL headers), without truncating.
    @discardableResult
    public static func export(
        stream: AsyncThrowingStream<ResultEvent, Error>,
        to handle: FileHandle,
        format: ExportFormat
    ) async throws -> Int {
        let start = try handle.offset()
        return try await encode(
            stream, format: format, onProgress: nil,
            write: { try handle.write(contentsOf: $0) },
            startOver: { try handle.truncate(atOffset: start) }
        ).rowCount
    }

    /// Text held before it is written; one row can be longer.
    private static let chunkByteLimit = 4 * 1024 * 1024

    /// Encodes every batch as it arrives and hands it to `write`.
    ///
    /// One statement can return several result sets of different shapes, for
    /// example a SQL Server batch. The output then starts over with each
    /// one, as the grid does (`ResultBuffer.consume`), because rows of one
    /// shape under the header of another are wrong data. Some drivers repeat
    /// the same columns before each batch, which changes nothing.
    private static func encode(
        _ stream: AsyncThrowingStream<ResultEvent, Error>,
        format: ExportFormat,
        onProgress: (@Sendable (Int) -> Void)?,
        write: (Data) throws -> Void,
        startOver: () throws -> Void
    ) async throws -> ExportOutcome {
        var encoder = makeEncoder(format)
        var rowCount = 0
        var shape: [ColumnMeta]?

        func begin(_ columns: [ColumnMeta]) throws {
            shape = columns
            if let head = try encoder.begin(columns: columns) { try write(head) }
        }

        for try await event in stream {
            switch event {
            case .columns(let columns):
                if let shape {
                    guard shape != columns else { continue }
                    try startOver()
                    encoder = makeEncoder(format)
                    rowCount = 0
                }
                try begin(columns)
            case .rows(let batch):
                if shape == nil { try begin([]) }
                var chunk = Data()
                for row in batch {
                    let text = try encoder.encode(row: row)
                    if chunk.isEmpty { chunk = text } else { chunk.append(text) }
                    rowCount += 1
                    // Rows already in memory arrive as one batch, which a
                    // cancelled export would otherwise encode to its end.
                    if rowCount.isMultiple(of: 4096) { try Task.checkCancellation() }
                    // Rows are batched by number, and a batch of rows with a
                    // file in each is larger still as text.
                    if chunk.count >= chunkByteLimit {
                        try write(chunk)
                        chunk = Data()
                    }
                }
                try write(chunk)
                onProgress?(rowCount)
            case .complete:
                break
            }
        }
        // The loop also ends, without an error, when this task is cancelled:
        // `AsyncThrowingStream` returns nil to a cancelled consumer.
        try Task.checkCancellation()
        if shape == nil { try begin([]) }
        if let tail = try encoder.end() { try write(tail) }
        return ExportOutcome(rowCount: rowCount, columnsWrittenAsText: encoder.columnsWrittenAsText)
    }

    /// Export rows already in RAM (a grid's ResultBuffer content).
    @discardableResult
    public static func export(
        columns: [ColumnMeta],
        rows: [[BerryValue]],
        to url: URL,
        format: ExportFormat
    ) async throws -> Int {
        try await outcome(ofExporting: columns, rows: rows, to: url, format: format).rowCount
    }

    /// `export(columns:rows:to:format:)`, with what the format had to change.
    /// The rows are counted first, so a result too large for a sheet is
    /// refused before any of it is encoded.
    public static func outcome(
        ofExporting columns: [ColumnMeta],
        rows: [[BerryValue]],
        to url: URL,
        format: ExportFormat
    ) async throws -> ExportOutcome {
        if case .xlsx = format { try WorkbookRowEncoder.checkFits(columnCount: columns.count, rowCount: rows.count) }
        let stream = AsyncThrowingStream<ResultEvent, Error> { continuation in
            continuation.yield(.columns(columns))
            continuation.yield(.rows(rows))
            continuation.finish()
        }
        return try await outcome(ofExporting: stream, to: url, format: format)
    }

    private static func makeEncoder(_ format: ExportFormat) -> any RowEncoder {
        switch format {
        case .csv(let delimiter, let header, let encoding, let formulaProtection):
            CSVRowEncoder(
                delimiter: delimiter, includeHeader: header, encoding: encoding,
                formulaProtection: formulaProtection
            )
        case .jsonArray:
            JSONArrayRowEncoder()
        case .ndjson:
            NDJSONRowEncoder()
        case .sqlInsert(let table, let dialect, let batchSize, let ddlHeader, let rules):
            SQLInsertRowEncoder(
                table: table, dialect: dialect,
                batchSize: max(1, batchSize), ddlHeader: ddlHeader, rules: rules
            )
        case .xlsx(let sheetName):
            WorkbookRowEncoder(sheetName: sheetName)
        }
    }
}

// MARK: - Encoders

protocol RowEncoder {
    mutating func begin(columns: [ColumnMeta]) throws -> Data?
    mutating func encode(row: [BerryValue]) throws -> Data
    mutating func end() throws -> Data?
    var columnsWrittenAsText: [String] { get }
}

extension RowEncoder {
    var columnsWrittenAsText: [String] { [] }
}

struct CSVRowEncoder: RowEncoder {
    let delimiter: String
    let includeHeader: Bool
    let encoding: String.Encoding
    let formulaProtection: Bool
    private var columnNames: [String] = []

    init(
        delimiter: String, includeHeader: Bool, encoding: String.Encoding = .utf8,
        formulaProtection: Bool = true
    ) {
        self.delimiter = delimiter
        self.includeHeader = includeHeader
        self.encoding = encoding
        self.formulaProtection = formulaProtection
    }

    /// Encode a chunk WITHOUT a byte-order mark — for UTF-16 the BOM is written
    /// once in `begin()`, so chunks use the fixed little-endian variant instead
    /// of `.utf16` (which would prepend a BOM to every row). Falls back to UTF-8.
    private func data(_ string: String) -> Data {
        let chunkEncoding: String.Encoding = (encoding == .utf16) ? .utf16LittleEndian : encoding
        return string.data(using: chunkEncoding) ?? Data(string.utf8)
    }

    mutating func begin(columns: [ColumnMeta]) -> Data? {
        columnNames = columns.map(\.name)
        var out = Data()
 // UTF-16 LE BOM up front so Excel reads non-ASCII correctly.
        if encoding == .utf16 { out.append(contentsOf: [0xFF, 0xFE]) }
        if includeHeader, !columnNames.isEmpty {
            out.append(data(columnNames.map { escape($0, isNumber: false) }.joined(separator: delimiter) + "\n"))
        }
        return out.isEmpty ? nil : out
    }

    /// NULL is an empty field without quotes, which tells it from the quoted
    /// empty string. Binary values are written whole (`BinaryText`); in UTF-8
    /// they go straight into the output, as they can be files of many
    /// megabytes.
    func encode(row: [BerryValue]) -> Data {
        var output = Data()
        var text = ""
        for (index, value) in row.enumerated() {
            if index > 0 { text += delimiter }
            if encoding == .utf8, let binary = value.binary {
                output.append(data(text))
                text = ""
                BinaryText.append(binary, to: &output)
            } else if value.binary != nil {
                text += value.fullText ?? ""
            } else if let field = value.fullText {
                text += escape(field, isNumber: value.isNumeric)
            }
        }
        text += "\n"
        guard !output.isEmpty else { return data(text) }
        output.append(data(text))
        return output
    }

    func end() -> Data? { nil }

    /// Numbers are never protected, so a negative number stays a number in
    /// the spreadsheet.
    private func escape(_ field: String, isNumber: Bool) -> String {
        if formulaProtection, !isNumber, CSVFormulaProtection.needsProtection(field) {
            return quoted("'" + field)
        }
        return field.isEmpty || needsQuotes(field) ? quoted(field) : field
    }

    /// Compared by code point, as a reader does. Swift joins CR LF, and a
    /// delimiter or quote with a combining mark behind it, into one
    /// `Character` that equals neither, and the field would break its row.
    private func needsQuotes(_ field: String) -> Bool {
        field.utf8.contains { byte in
            switch byte {
            case UInt8(ascii: "\""), UInt8(ascii: "\n"), UInt8(ascii: "\r"): true
            default: delimiter.utf8.contains(byte)
            }
        }
    }

    private func quoted(_ field: String) -> String {
        "\"" + field.replacingOccurrences(of: "\"", with: "\"\"", options: .literal) + "\""
    }
}

private extension BerryValue {
    /// A decimal is kept verbatim as the driver received it, so it counts as
    /// a number only when it reads as one.
    var isNumeric: Bool {
        switch self {
        case .int, .double: true
        case .decimal(let text): SQLNumericLiteral.isValid(text)
        default: false
        }
    }
}

struct JSONArrayRowEncoder: RowEncoder {
    private var columnNames: [String] = []
    private var first = true

    mutating func begin(columns: [ColumnMeta]) -> Data? {
        columnNames = columns.map(\.name)
        return Data("[".utf8)
    }

    mutating func encode(row: [BerryValue]) -> Data {
        let object = JSONValueEncoding.object(columnNames: columnNames, row: row)
        let prefix = first ? "\n" : ",\n"
        first = false
        return Data((prefix + object).utf8)
    }

    mutating func end() -> Data? {
        Data((first ? "]" : "\n]").utf8)
    }
}

struct NDJSONRowEncoder: RowEncoder {
    private var columnNames: [String] = []

    mutating func begin(columns: [ColumnMeta]) -> Data? {
        columnNames = columns.map(\.name)
        return nil
    }

    func encode(row: [BerryValue]) -> Data {
        Data((JSONValueEncoding.object(columnNames: columnNames, row: row) + "\n").utf8)
    }

    func end() -> Data? { nil }
}

/// INSERT-statement encoder: buffers up to `batchSize` rows into one
/// multi-row `INSERT … VALUES (…),(…)` statement — RAM stays flat because the
/// buffer never exceeds one batch, which also ends at `batchByteLimit`: a
/// hundred rows with long values would otherwise make one statement larger
/// than a server takes (64 MB by default on MySQL,
/// https://dev.mysql.com/doc/refman/8.4/en/server-system-variables.html#sysvar_max_allowed_packet).
/// Values render through the dialect's literal escaping, the same safe path
/// as ChangeSet.
struct SQLInsertRowEncoder: RowEncoder {
    let table: TableRef
    let dialect: any SQLDialect
    let batchSize: Int
    let ddlHeader: String?
    private let rules: TableInsertRules
    /// Whether each column is written.
    private var isWritten: [Bool] = []
    private var takesIdentity = false
    private var hasIdentityInsertOn = false
    private var columnNames: [String] = []
    private var pending: [[BerryValue]] = []
    private var pendingBytes = 0
    static let batchByteLimit = 4 * 1024 * 1024

    init(
        table: TableRef, dialect: any SQLDialect, batchSize: Int, ddlHeader: String?, rules: TableInsertRules = TableInsertRules()
    ) {
        self.rules = rules
        self.table = table
        self.dialect = dialect
        self.batchSize = batchSize
        self.ddlHeader = ddlHeader
    }

    mutating func begin(columns: [ColumnMeta]) -> Data? {
        isWritten = columns.map { !rules.generatedColumns.contains($0.name) }
        columnNames = written(columns).map(\.name)
        takesIdentity = rules.identityColumn.map(columnNames.contains) ?? false
        let header = [rules.opening.joined(separator: "\n"), ddlHeader ?? ""].filter { !$0.isEmpty }
        return header.isEmpty ? nil : Data((header.joined(separator: "\n\n") + "\n\n").utf8)
    }

    mutating func encode(row: [BerryValue]) -> Data {
        pending.append(row)
        pendingBytes += row.payloadBytes
        guard pending.count >= batchSize || pendingBytes >= Self.batchByteLimit else { return Data() }
        return flush()
    }

    mutating func end() -> Data? {
        var last = flush()
        if hasIdentityInsertOn {
            hasIdentityInsertOn = false
            last += Data("SET IDENTITY_INSERT \(dialect.qualifiedName(of: table)) OFF;\n".utf8)
        }
        for line in rules.closing { last += Data((line + "\n").utf8) }
        return last.isEmpty ? nil : last
    }

    /// `items`, one for each column, without those of generated columns.
    private func written<Item>(_ items: [Item]) -> [Item] {
        guard !rules.generatedColumns.isEmpty else { return items }
        return zip(items, isWritten).filter(\.1).map(\.0)
    }

    private mutating func flush() -> Data {
        guard !pending.isEmpty, !columnNames.isEmpty else { return Data() }
        let cols = columnNames.map(dialect.quoteIdentifier).joined(separator: ", ")
        let tuples = pending
            .map { row in "(" + written(row).map(dialect.literal).joined(separator: ", ") + ")" }
            .joined(separator: ",\n  ")
        pending.removeAll(keepingCapacity: true)
        pendingBytes = 0
        let target = dialect.qualifiedName(of: table)
        var head = "INSERT INTO \(target) (\(cols))"
        switch rules.identity {
        case .overridingSystemValue where takesIdentity: head += " OVERRIDING SYSTEM VALUE"
        case .identityInsert where takesIdentity && !hasIdentityInsertOn:
            hasIdentityInsertOn = true
            head = "SET IDENTITY_INSERT \(target) ON;\n" + head
        default: break
        }
        return Data("\(head) VALUES\n  \(tuples);\n".utf8)
    }
}

/// Hand-rolled JSON encoding: keeps column order, streams row by row, and
/// maps BerryValue types faithfully (numbers stay numbers, NULL stays null,
/// bytes become base64).
enum JSONValueEncoding {
    static func object(columnNames: [String], row: [BerryValue]) -> String {
        var parts: [String] = []
        parts.reserveCapacity(row.count)
        for (index, value) in row.enumerated() {
            let name = index < columnNames.count ? columnNames[index] : "col\(index)"
            parts.append("\(string(name)):\(scalar(value))")
        }
        return "{" + parts.joined(separator: ",") + "}"
    }

    static func scalar(_ value: BerryValue) -> String {
        switch value {
        case .null:
            return "null"
        case .bool(let b):
            return b ? "true" : "false"
        case .int(let i):
            return String(i)
        case .double(let d):
            return d.isFinite ? String(d) : "null"
        case .decimal(let s):
            // Verbatim when numeric, else quoted — never lose precision.
            let numeric = CharacterSet(charactersIn: "0123456789.+-eE")
            return s.unicodeScalars.allSatisfy { numeric.contains($0) } && !s.isEmpty
                ? s : string(s)
        case .text(let s):
            return string(s)
        case .json(let s):
            // Already JSON from the DBMS — embed as-is.
            return s
        case .bytes(let data):
            return string(data.base64EncodedString())
        case .date, .timestamp, .uuid:
            return string(value.fullText ?? "")
        case .unknown(let raw, _):
            return string(raw.base64EncodedString())
        }
    }

    static func string(_ s: String) -> String {
        var out = "\""
        for scalar in s.unicodeScalars {
            switch scalar {
            case "\"": out += "\\\""
            case "\\": out += "\\\\"
            case "\n": out += "\\n"
            case "\r": out += "\\r"
            case "\t": out += "\\t"
            default:
                if scalar.value < 0x20 {
                    out += String(format: "\\u%04x", scalar.value)
                } else {
                    out.unicodeScalars.append(scalar)
                }
            }
        }
        return out + "\""
    }
}
