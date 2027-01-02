import BerryDriverKit
import Foundation

/// Copy-as builders: selection → CSV / JSON / SQL INSERT / Markdown / HTML.
/// Pure string builders so every format is unit-testable.
public enum ClipboardFormatter {
    /// Protected against formulas by default, like a CSV file: a copied
    /// range pasted into a spreadsheet runs formulas the same way an opened
    /// file does. The grid marks the clipboard (`GridCopy.write`), and
    /// `TableTabState.pasteRows` removes the protection again when the
    /// marked text is pasted back into a grid.
    public static func csv(
        columns: [ColumnMeta], rows: [[BerryValue]], formulaProtection: Bool = true
    ) -> String {
        var encoder = CSVRowEncoder(delimiter: ",", includeHeader: true, formulaProtection: formulaProtection)
        var out = Data()
        if let head = encoder.begin(columns: columns) { out.append(head) }
        for row in rows { out.append(encoder.encode(row: row)) }
        return String(data: out, encoding: .utf8) ?? ""
    }

    public static func json(columns: [ColumnMeta], rows: [[BerryValue]]) -> String {
        let names = columns.map(\.name)
        let objects = rows.map { JSONValueEncoding.object(columnNames: names, row: $0) }
        return "[\n" + objects.joined(separator: ",\n") + "\n]"
    }

    /// Multi-row INSERT via the session dialect — pastes straight back into
    /// any SQL editor (values rendered by the same literal engine as
 /// ChangeSet).
    public static func sqlInserts(
        table: TableRef,
        columns: [ColumnMeta],
        rows: [[BerryValue]],
        dialect: any SQLDialect
    ) -> String {
        guard !rows.isEmpty else { return "" }
        let names = columns.map { dialect.quoteIdentifier($0.name) }.joined(separator: ", ")
        let values = rows.map { row in
            "(" + row.map { dialect.literal($0) }.joined(separator: ", ") + ")"
        }
        return "INSERT INTO \(dialect.qualifiedName(of: table)) (\(names)) VALUES\n"
            + values.joined(separator: ",\n") + ";"
    }

    /// A table to read, in a note or a chat, with values as the grid shows
    /// them: a long binary value ends after its first bytes and says so.
    public static func markdown(columns: [ColumnMeta], rows: [[BerryValue]]) -> String {
        let header = "| " + columns.map { markdownCell($0.name) }.joined(separator: " | ") + " |"
        let divider = "|" + columns.map { _ in "---" }.joined(separator: "|") + "|"
        let body = rows.map { row in
            "| " + row.map { markdownCell($0.displayString ?? "NULL") }.joined(separator: " | ") + " |"
        }
        return ([header, divider] + body).joined(separator: "\n")
    }

    /// A table for a mail or a document, with values as the grid shows them.
    /// NULL is an italic "NULL", which neither an empty text nor the text
    /// "NULL" looks like. Runs of spaces and tabs are kept by `pre-wrap`, line
    /// breaks become `<br>` for a reader that drops the style. A spreadsheet
    /// runs a pasted cell that starts with `=`, so names and values that are
    /// not numbers carry `CSVFormulaProtection`, as in a CSV.
    public static func html(columns: [ColumnMeta], rows: [[BerryValue]]) -> String {
        let header = "<tr>" + columns.map {
            "<th>\(htmlText(CSVFormulaProtection.protect($0.name)))</th>"
        }.joined() + "</tr>"
        let body = rows.map { row in
            "<tr>" + row.map { value in
                guard let text = value.displayString else { return "<td><i>NULL</i></td>" }
                return "<td>\(htmlText(value.isNumeric ? text : CSVFormulaProtection.protect(text)))</td>"
            }.joined() + "</tr>"
        }
        return (["<table style=\"white-space: pre-wrap\">", "<thead>", header, "</thead>", "<tbody>"]
            + body + ["</tbody>", "</table>"]).joined(separator: "\n")
    }

    /// `&` goes first, so that the other entities are not escaped again.
    private static func htmlText(_ text: String) -> String {
        [
            ("&", "&amp;"), ("<", "&lt;"), (">", "&gt;"), ("\"", "&quot;"), ("'", "&#39;"),
            ("\r\n", "<br>"), ("\r", "<br>"), ("\n", "<br>"),
        ].reduce(text) { $0.replacingOccurrences(of: $1.0, with: $1.1, options: .literal) }
    }

    /// `text` in one line, with a backslash before each sign that would not be
    /// shown as itself. The others stay, since a chat that reads no Markdown
    /// shows the backslash: `snake_case`, `count(*)` and `a < b` need none
    /// (https://github.github.com/gfm/, sections 2.4, 4.10, 6.2 and 6.11).
    private static func markdownCell(_ text: String) -> String {
        let bytes = Array(text.replacingOccurrences(of: "\r\n", with: "\n").utf8)
        func isWord(_ byte: UInt8) -> Bool {
            switch byte {
            case UInt8(ascii: "0")...UInt8(ascii: "9"), UInt8(ascii: "A")...UInt8(ascii: "Z"),
                UInt8(ascii: "a")...UInt8(ascii: "z"), 128...: true
            default: false
            }
        }
        func isSpace(_ byte: UInt8) -> Bool { byte <= 32 }
        var escaped: Set<Int> = []
        // Signs that change what stands between two of them.
        var paired: [UInt8: [(range: Range<Int>, opens: Bool, closes: Bool)]] = [:]
        var position = 0
        while position < bytes.count {
            let byte = bytes[position], start = position
            position += 1
            let next = position < bytes.count ? bytes[position] : 32
            switch byte {
            case UInt8(ascii: "|"): escaped.insert(start)
            case UInt8(ascii: "\\") where !isWord(next) && !isSpace(next): escaped.insert(start)
            case UInt8(ascii: "<") where isWord(next) || "/!?".utf8.contains(next): escaped.insert(start)
            case UInt8(ascii: "]") where next == UInt8(ascii: "("): escaped.insert(start)
            case UInt8(ascii: "&"):
                let end = bytes[position...].drop { isWord($0) || $0 == UInt8(ascii: "#") }.first
                if end == UInt8(ascii: ";") { escaped.insert(start) }
            case UInt8(ascii: "*"), UInt8(ascii: "_"), UInt8(ascii: "~"), UInt8(ascii: "`"):
                while position < bytes.count, bytes[position] == byte { position += 1 }
                let before = start > 0 ? bytes[start - 1] : 32, after = position < bytes.count ? bytes[position] : 32
                if byte == UInt8(ascii: "_"), isWord(before), isWord(after) { break }
                let isCode = byte == UInt8(ascii: "`")
                paired[byte, default: []].append((start..<position, isCode || !isSpace(after), isCode || !isSpace(before)))
            default: break
            }
        }
        for runs in paired.values {
            guard let first = runs.firstIndex(where: \.opens), runs[(first + 1)...].contains(where: \.closes) else { continue }
            for run in runs { escaped.formUnion(run.range) }
        }
        var cell: [UInt8] = []
        for (index, byte) in bytes.enumerated() {
            if escaped.contains(index) { cell.append(UInt8(ascii: "\\")) }
            cell.append(byte == 10 || byte == 13 ? 32 : byte)
        }
        return String(decoding: cell, as: UTF8.self)
    }
}
