import BerryCore
import BerryDriverKit
import Foundation

/// The answer of `explain_query` for one plan. A plan can be longer than a
/// tool result may be, such as SQL Server's XML for a join of many tables, so
/// a long one is cut and the answer says how much of it is missing.
enum PlanPayload {
    /// UTF-8 bytes of plan text, as for schema text in `get_schema`. JSON
    /// doubles quotes and backslashes, which leaves the answer far below the
    /// 256 KiB the AI service takes for one tool result.
    static let byteLimit = 60_000
    /// What one line of a tree takes beside its text.
    static let bytesPerNode = 40

    static func object(for plan: RawPlan) -> [String: Any] {
        if plan.format != .sqlServerShowplanXML,
           let tree = ExplainTreeParser.parse(columns: plan.columns, rows: plan.rows) {
            return object(for: tree)
        }
        // Unrecognized EXPLAIN shape → raw grid, same shape as run_sql.
        let rows = plan.rows.map { $0.map(\.displayString) }
        let sizes = rows.map { $0.reduce(0) { $0 + ($1?.utf8.count ?? 0) } }
        var kept: [[String?]] = []
        var size = 0
        for (row, rowSize) in zip(rows, sizes) {
            guard size + rowSize <= byteLimit else { break }
            kept.append(row)
            size += rowSize
        }
        var note: String?
        if kept.isEmpty, let first = rows.first {
            let isXML = plan.format == .sqlServerShowplanXML
            var left = byteLimit
            kept = [first.map { cell in
                let piece = cell.map { prefix(of: $0, bytes: left, isXML: isXML) }
                left -= piece?.utf8.count ?? 0
                return piece
            }]
            let shown = "\(number(byteLimit - left)) of \(number(sizes.reduce(0, +)))"
            note = "The plan is cut: the first \(shown) bytes are shown"
                + (isXML ? ", so the text is not well-formed XML and operators near the end are missing. "
                    + "Explain a smaller part of the query to see them." : ".")
        } else if kept.count < rows.count {
            note = lines(kept.count, of: rows.count)
        }
        return marked(
            ["columns": plan.columns.map(\.name), "rows": kept.map { $0.map { $0 as Any? ?? NSNull() } }], note: note
        )
    }

    /// PlanNode is not Codable, so the JSON is built by hand. Lines are kept
    /// in the order they are read, so each has its parent.
    private static func object(for tree: [PlanNode]) -> [String: Any] {
        var left = byteLimit
        var kept = 0
        var count = 0
        func json(_ nodes: [PlanNode]) -> [[String: Any]] {
            nodes.compactMap { node in
                count += 1
                let size = node.text.utf8.count + bytesPerNode
                let fits = size <= left
                left = fits ? left - size : 0
                if fits { kept += 1 }
                let children = json(node.children)
                return fits ? ["id": node.id, "text": node.text, "children": children] : nil
            }
        }
        let plan = json(tree)
        return marked(["plan": plan], note: kept < count ? lines(kept, of: count) : nil)
    }

    /// The longest start of `text` in `bytes` that splits no character, and
    /// no tag of an XML text.
    private static func prefix(of text: String, bytes: Int, isXML: Bool) -> String {
        guard text.utf8.count > bytes else { return text }
        var length = bytes
        var start = ""
        while length > 0 {
            if let whole = String(text.utf8.prefix(length)) {
                start = whole
                break
            }
            length -= 1
        }
        guard isXML, let end = start.lastIndex(of: ">") else { return start }
        return String(start[...end])
    }

    private static func marked(_ object: [String: Any], note: String?) -> [String: Any] {
        guard let note else { return object }
        return object.merging(["truncated": true, "note": note]) { _, new in new }
    }

    private static func lines(_ kept: Int, of count: Int) -> String {
        "The plan is cut: \(number(kept)) of \(number(count)) lines are shown."
    }

    private static func number(_ value: Int) -> String {
        value.formatted(.number.locale(Locale(identifier: "en_US")))
    }
}
