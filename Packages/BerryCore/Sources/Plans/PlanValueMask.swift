import BerryDriverKit
import Foundation

/// Takes the values of a statement out of its plan, for a statement that
/// somebody else sent. Names, costs and counts stay, so the plan has the same
/// steps, and what is shown and saved comes from the masked document. The
/// number of a LIMIT or TOP goes too, and then nothing is said about whether a
/// read stops early.
///
/// The servers write conditions as SQL, with names and values in one
/// text, and that text is read by the lexer. What a member or an attribute
/// means that is not known here is taken for such a text.
enum PlanValueMask {
    /// Nil where the document is not built as expected, so that nothing tells
    /// where a value stands.
    static func mask(_ plan: RawPlan) -> RawPlan? {
        var masked = plan
        switch plan.format {
        case .mysqlJSON where plan.columns.count > 1:
            guard let extra = plan.columns.firstIndex(where: { $0.name == "Extra" }) else { return nil }
            for row in masked.rows.indices where masked.rows[row].indices.contains(extra) {
                guard let text = masked.rows[row][extra].displayString else { continue }
                masked.rows[row][extra] = .text(ListedStatementText.planTextWithoutValues(text, driver: .mysql))
            }
        case .mysqlJSON, .postgresJSON:
            let isPostgres = plan.format == .postgresJSON
            guard let text = document(of: plan), let json = try? OrderedJSON(plan) else { return nil }
            guard let clean = mask(json, text, driver: isPostgres ? .postgres : .mysql) else { return nil }
            let cell: BerryValue = isPostgres ? .json(clean) : .text(clean)
            masked.rows = [[cell]]
        case .sqlServerShowplanXML:
            guard let text = document(of: plan), let clean = maskShowplan(text) else { return nil }
            masked.rows = [[.text(clean)]]
        default: return nil
        }
        return masked
    }

    private static func document(of plan: RawPlan) -> String? {
        guard plan.rows.count == 1, plan.rows[0].count == 1 else { return nil }
        return plan.rows[0][0].displayString
    }

    // MARK: JSON

    /// Members whose text is a name, a number or a heading of the server, on
    /// MySQL and behind them on PostgreSQL.
    private static let plainMembers: Set<String> = [
        "table_name", "alias", "schema_name", "index_name", "key", "possible_keys", "used_key_parts", "used_columns", "key_columns",
        "partitions", "key_length", "filtered", "data_read_per_join", "json_schema_version", "heading",
        "Relation Name", "Schema", "Alias", "Index Name", "CTE Name", "Subplan Name", "Tuplestore Name", "Function Name",
        "Table Function Name", "Custom Plan Provider", "Conflict Arbiter Indexes",
    ]
    /// Numbers of MySQL that stand in the statement.
    private static let limits: Set<String> = ["limit", "limit_offset", "per_chunk_limit"]

    private static func mask(_ json: OrderedJSON, _ text: String, driver: DriverID) -> String? {
        let bytes = Array(text.utf8)
        let encoder = JSONEncoder()
        encoder.outputFormatting = .withoutEscapingSlashes
        var clean: [UInt8] = [], copied = 0
        /// The containers around the part, with the member that each is.
        var open: [(name: String, next: Int)] = []
        for index in json.parts.indices {
            let part = json.parts[index]
            while let last = open.last, last.next <= index { open.removeLast() }
            let name = part.name ?? open.last?.name ?? ""
            let new: String
            switch part.kind {
            case .object, .array:
                open.append((name, part.next))
                continue
            case .number where limits.contains(name): new = "?"
            // PostgreSQL lists the changed settings of the connection that plans.
            case .string where open.last?.name == "Settings": continue
            case .string where !plainMembers.contains(name) && !name.hasSuffix("cost"):
                let old = json.text(of: index)
                new = masked(old, inMember: name, driver: driver)
                if new == old { continue }
            default: continue
            }
            guard let written = try? encoder.encode(new) else { return nil }
            clean += bytes[copied..<part.source.lowerBound]
            clean += Array(written)
            copied = part.source.upperBound
        }
        clean += bytes[copied...]
        return String(decoding: clean, as: UTF8.self)
    }

    private static func masked(_ text: String, inMember name: String, driver: DriverID) -> String {
        // Nothing says how MySQL writes the bounds of a range that are
        // texts, so they are not told from names.
        if name == "ranges" { return "?" }
        guard name == "operation", let range = text.range(of: " over (") else {
            return ListedStatementText.planTextWithoutValues(text, driver: driver)
        }
        return ListedStatementText.planTextWithoutValues(String(text[..<range.lowerBound]), driver: .mysql) + " over (?)"
    }

    // MARK: SQL Server

    /// Attributes with SQL in them. Others with an apostrophe are read like
    /// these.
    private static func holdsSQL(_ attribute: String) -> Bool {
        attribute == "Expression" || ["Text", "String", "Value", "Query"].contains { attribute.hasSuffix($0) }
    }

    /// The document is not parsed: SQL Server writes every text of a showplan
    /// as an attribute in double quotes, and one with anything else is refused.
    private static func maskShowplan(_ text: String) -> String? {
        guard text.utf8.count <= OrderedJSON.planSizeLimit else { return nil }
        let bytes = Array(text.utf8)
        let quote = UInt8(ascii: "\"")
        var clean: [UInt8] = [], copied = 0, offset = 0, isInTag = false
        while let start = bytes[offset...].firstIndex(of: quote) {
            guard isMarkup(bytes[offset..<start], isInTag: &isInTag), isInTag, start > offset, bytes[start - 1] == UInt8(ascii: "="),
                  let end = bytes[(start + 1)...].firstIndex(of: quote)
            else { return nil }
            let name = bytes[offset..<(start - 1)].reversed().prefix { !isSpace($0) && $0 != UInt8(ascii: "<") }
            let attribute = String(decoding: Array(name.reversed()), as: UTF8.self)
            let written = String(decoding: bytes[(start + 1)..<end], as: UTF8.self)
            if holdsSQL(attribute) || written.contains("'") || written.contains("&apos;") || written.contains("&#") {
                clean += bytes[copied...start]
                clean += Array(maskedAttribute(written).utf8)
                copied = end
            }
            offset = end + 1
        }
        guard isMarkup(bytes[offset...], isInTag: &isInTag), !isInTag else { return nil }
        clean += bytes[copied...]
        return String(decoding: clean, as: UTF8.self)
    }

    private static func isSpace(_ byte: UInt8) -> Bool { [0x20, 0x09, 0x0A, 0x0D].contains(byte) }

    /// Whether `bytes` are tags and the space between them, without a text, a
    /// comment or an attribute in other quotes.
    private static func isMarkup(_ bytes: ArraySlice<UInt8>, isInTag: inout Bool) -> Bool {
        for byte in bytes {
            switch byte {
            case UInt8(ascii: "<"):
                guard !isInTag else { return false }
                isInTag = true
            case UInt8(ascii: ">"):
                guard isInTag else { return false }
                isInTag = false
            case UInt8(ascii: "'"), UInt8(ascii: "!"): return false
            default: guard isInTag || isSpace(byte) else { return false }
            }
        }
        return true
    }

    private static func maskedAttribute(_ written: String) -> String {
        var text = written.replacingOccurrences(of: "&#([xX]0*[9aAdD]|0*(9|10|13));", with: "\n", options: .regularExpression)
        guard !text.contains("&#") else { return "?" }
        for (entity, character) in [("&lt;", "<"), ("&gt;", ">"), ("&quot;", "\""), ("&apos;", "'"), ("&amp;", "&")] {
            text = text.replacingOccurrences(of: entity, with: character)
        }
        var clean = ListedStatementText.planTextWithoutValues(text, driver: .sqlserver)
        for (character, entity) in [("&", "&amp;"), ("<", "&lt;"), (">", "&gt;"), ("\"", "&quot;"), ("\n", "&#xA;")] {
            clean = clean.replacingOccurrences(of: character, with: entity)
        }
        return clean
    }
}
