import BerryCore
import BerryDriverKit
import Foundation

/// What the assistant ran for one answer. It is saved beside the answer, so it
/// holds no value of a row and no words of a server, and nothing of it is sent.
public struct AnswerReads: Codable, Sendable, Equatable {
    /// One call of a tool, or one statement of a call that ran several.
    public struct Call: Codable, Sendable, Equatable {
        public enum Outcome: String, Codable, Sendable { case done, denied, failed, stopped }

        public let tool: String
        /// When the tool was called. A statement that needs approval runs
        /// later, once it has it.
        public let startedAt: Date
        public let outcome: Outcome
        /// The rows or documents that the assistant was given. Nil for a call
        /// that gives none, such as a change, and where only a part was given.
        public let rows: Int?
        /// Whether there were more rows than it was given.
        public let hasMore: Bool
        /// Whether they are documents, as in a store without SQL. Nil for
        /// every other call, and in a record without this value.
        public let areDocuments: Bool?
        /// Whether it was given only the start of the result, as the model on
        /// this Mac is of a long one, or the result of a search that a part of
        /// the server did not answer. How many rows or tables were in there is
        /// not known. Never for a change, which gives no rows.
        public let isPart: Bool
        public let rowsAffected: Int64?
        /// Whether the statement changed rows, by its text and its count. Nil
        /// where that is not known: without a result, for the call of a
        /// procedure, and in a record without this value. False is a read,
        /// whose text does not show what a function in it does.
        public let changedData: Bool?
        /// Whether the statement of a plan ran to measure it. Nil where that
        /// is not known, and for every other tool.
        public let planRanStatement: Bool?
        /// The tables, views or collections in a reading of the schema.
        public let tables: Int?
        /// The statement, or what was looked for. Passwords are masked. It is
        /// cut at `longestText`.
        public let text: String?
        public let isTextCut: Bool
        /// Where the rows are kept. Nil for a store without SQL: its tab opens
        /// with the statement alone.
        public let artifactID: UUID?
        public let artifactVersion: Int?

        /// Whether the call runs statements in the database, other than those
        /// that read its schema.
        public var isStatement: Bool { AnswerReads.statementTools.contains(tool) }
        /// Whether it had a statement that is not kept: a script that could
        /// hold a password, or one of a tab that the result does not name.
        public var isStatementLeftOut: Bool {
            text == nil && (isStatement || AnswerReads.toolsWithStatement.contains(tool))
        }
        /// Whether it is a plan of a statement that is not known to have run.
        public var isPlanAlone: Bool { tool == "explain_query" && planRanStatement != true }
        /// Whether a statement gave rows, or a part of them.
        public var gaveRows: Bool { rows != nil || isPart && isStatement && tool != "explain_query" }
        /// Whether rows can have been given of which the number is not known:
        /// a part of a result, or the rows of a tab, of a kept result or of
        /// another server.
        public var canHaveUncountedRows: Bool {
            isPart && gaveRows || outcome == .done && (AnswerReads.toolsWithOtherRows.contains(tool) || tool.hasPrefix("mcp:"))
        }
    }

    public private(set) var calls: [Call] = []
    /// Calls past `mostCalls`.
    public private(set) var leftOut = 0
    /// Whether every call is in `calls`.
    public var isWhole: Bool { leftOut == 0 && !hasUnlistedCalls }
    /// Whether another agent ran tools for the answer, which are not listed.
    public internal(set) var hasUnlistedCalls = false
    /// Whether the answer goes on after a question of the assistant for which
    /// something was read. That is listed with the question.
    public private(set) var continuesEarlier = false
    /// Whether the text is no answer that something could be said about: a
    /// question of the assistant, or words about a report.
    public internal(set) var isNoAnswer = false
    /// Whether the text ends before it was complete. Nil for a whole one, and
    /// in a record without this value.
    public internal(set) var isUnfinished: Bool?

    static let mostCalls = 50
    /// UTF-8 bytes.
    static let longestText = 4_096

    private static let statementTools: Set = ["run_sql", "run_tab_statements", "get_sample_rows", "explain_query"]
    private static let toolsWithOtherRows: Set = ["get_artifact", "read_artifact_chunk", "read_current_tab"]
    /// Tools that write a statement into a tab and do not run it.
    static let writingTools: Set = ["propose_sql", "propose_query", "create_debug_tab"]
    /// Tools whose text is a statement in the language of the database.
    private static let toolsWithStatement = writingTools.union(["run_sql", "run_tab_statements"])

    init(isNoAnswer: Bool = false) { self.isNoAnswer = isNoAnswer }

    /// For the text that comes after `earlier`, in which the assistant asked
    /// something or wrote a report.
    /// - Parameter earlier: nil for an answer of an earlier version. It is not
    ///   known then what was read, so nothing is said.
    init(after earlier: AnswerReads?, isReport: Bool) {
        isNoAnswer = isReport || earlier == nil
        guard let earlier else { return }
        continuesEarlier = !earlier.calls.isEmpty || earlier.continuesEarlier
        hasUnlistedCalls = !earlier.isWhole
    }

    /// Notes a call and returns what is noted of it, also when it is past
    /// `mostCalls`.
    /// - Parameters:
    ///   - outcome: nil for a call that was stopped.
    ///   - isCut: whether only the start of the result was given to the
    ///     assistant.
    ///   - driver: nil for a database without SQL.
    @discardableResult
    mutating func add(
        _ tool: String, _ outcome: ToolOutcome?, isCut: Bool = false, text: String?, began: Date, driver: DriverID?
    ) -> [Call] {
        let noted = Self.calls(of: tool, outcome, isCut: isCut, text: text, began: began, driver: driver)
        let kept = noted.prefix(Self.mostCalls - calls.count)
        calls += kept
        leftOut += noted.count - kept.count
        return noted
    }

    // MARK: - Reading a result

    private static func calls(
        of tool: String, _ outcome: ToolOutcome?, isCut: Bool, text: String?, began: Date, driver: DriverID?
    ) -> [Call] {
        let json = outcome?.resultJSON.flatMap { try? JSONSerialization.jsonObject(with: Data($0.utf8)) }
        let answer = json as? [String: Any] ?? [:]
        func call(_ ended: Call.Outcome, _ result: [String: Any], _ text: String?) -> Call {
            let counted = ended == .done ? Counted(result, of: tool, text: text, driver: driver) : Counted()
            let isPart = (isCut || counted.isIncomplete) && ended == .done && !counted.isChange
            let whole = masked(text, of: tool, driver: driver)
            let shown = whole.map { PlanPayload.prefix(of: $0, bytes: longestText) }
            let artifact = result["sample"] == nil ? (answer["artifact_id"] as? String).flatMap(UUID.init(uuidString:)) : nil
            return Call(
                tool: tool, startedAt: began, outcome: ended, rows: isPart ? nil : counted.rows,
                hasMore: !isPart && counted.hasMore, areDocuments: counted.areDocuments ? true : nil,
                isPart: isPart, rowsAffected: counted.rowsAffected,
                changedData: ended == .done ? changedData(result, of: tool, text: text, driver: driver) : nil,
                planRanStatement: outcome?.planRanStatement,
                tables: isPart ? nil : counted.tables, text: shown, isTextCut: shown != whole,
                artifactID: artifact, artifactVersion: artifact == nil ? nil : answer["artifact_version"] as? Int
            )
        }
        guard tool == "run_tab_statements", outcome?.status == "ok",
              let statements = answer["statements"] as? [[String: Any]]
        else {
            return [call(ending(of: outcome, answer), answer, text)]
        }
        var calls = statements.map { call($0["error"] == nil ? .done : .failed, $0, $0["sql"] as? String) }
        // A statement that was not approved ends the run and is not in the
        // answer. One that failed is.
        if answer["stopped_early"] as? Bool == true, !calls.contains(where: { $0.outcome == .failed }) {
            calls.append(call(.denied, [:], nil))
        }
        return calls
    }

    /// See `Call.changedData`. A write that counts no changed row is not
    /// known to have changed none: a trigger can have changed others.
    private static func changedData(_ result: [String: Any], of tool: String, text: String?, driver: DriverID?) -> Bool? {
        guard tool == "run_sql" || tool == "run_tab_statements" else { return nil }
        // Of a document, vector or search store.
        if let type = result["type"] as? String, ["write", "writeMany"].contains(type) { return true }
        guard let text else { return nil }
        guard let driver else { return ReadOnlyStatement.isReadOnlyMongoShell(text) ? false : nil }
        if ReadOnlyStatement.isReadOnlySQL(text, driver: driver) { return false }
        let effects = DangerGuard.classify(text, driver: driver).map(\.effect)
        if effects.contains(.unknown) { return nil }
        // MySQL counts no rows for it.
        if effects.contains(.schemaDrop(.truncate)) { return true }
        let isWrite = effects.contains { if case .dataWrite = $0 { true } else { false } }
        return isWrite && (result["rows_affected"] as? NSNumber)?.int64Value != 0 ? true : nil
    }

    /// The stores without SQL give an error in an answer that is "ok".
    private static func ending(of outcome: ToolOutcome?, _ answer: [String: Any]) -> Call.Outcome {
        switch outcome?.status {
        case nil: .stopped
        case "ok": answer["error"] == nil ? .done : .failed
        case "denied": .denied
        default: .failed
        }
    }

    /// The numbers of a result. Nothing else is taken out of it.
    private struct Counted {
        var rows: Int?
        var hasMore = false
        var areDocuments = false
        var isChange = false
        var isIncomplete = false
        var rowsAffected: Int64?
        var tables: Int?

        init() {}

        init(_ result: [String: Any], of tool: String, text: String?, driver: DriverID?) {
            if tool == "get_schema" { tables = ((result["objects"] ?? result["collections"]) as? [Any])?.count }
            // The rows of a plan are its lines.
            guard AnswerReads.statementTools.contains(tool), tool != "explain_query" else { return }
            // Of a document, vector or search store.
            if let sample = result["sample"] as? [Any] {
                areDocuments = true
                isIncomplete = result["incomplete"] != nil
                hasMore = result["more_available"] as? Bool == true || (result["result_count"] as? Int ?? 0) > sample.count
                // A search can ask for totals instead of documents.
                if sample.isEmpty, hasMore || result["aggregations"] != nil { hasMore = false } else { rows = sample.count }
                return
            }
            guard let given = result["rows"] as? [Any] else { return }
            // PostgreSQL and MySQL name no columns for a query without rows,
            // so that alone does not tell it from a change.
            let hasColumns = (result["columns"] as? [Any])?.isEmpty == false
            if hasColumns || !given.isEmpty || tool == "get_sample_rows"
                || text.map({ ReadOnlyStatement.isReadOnlySQL($0, driver: driver) }) == true {
                rows = given.count
                hasMore = result["truncated"] as? Bool == true
            } else {
                isChange = true
                rowsAffected = (result["rows_affected"] as? NSNumber)?.int64Value
            }
        }
    }

    /// `text` without its passwords. It is masked whole, since the start of a
    /// password that a cut ends would not be recognised.
    private static func masked(_ text: String?, of tool: String, driver: DriverID?) -> String? {
        guard let text, !text.isEmpty else { return nil }
        guard toolsWithStatement.contains(tool) else { return SQLSecretRedactor.redact(prose: text) }
        if let driver { return SQLSecretRedactor.redact(text, driver: driver) }
        // Nothing finds every password in a script, and a script with a mask
        // in it would run with the mask, so one that could have some is left
        // out.
        return ValueMask.isAboutSecrets(text) || SQLSecretRedactor.redact(prose: text) != text ? nil : text
    }
}

extension AnswerReads {
    /// For the store. Nil when it cannot be written.
    func encoded() -> String? {
        (try? JSONEncoder().encode(self)).map { String(decoding: $0, as: UTF8.self) }
    }

    /// Nil when there is none, or none that this version can read.
    init?(encoded: String?) {
        guard let encoded, let reads = try? JSONDecoder().decode(Self.self, from: Data(encoded.utf8)) else { return nil }
        self = reads
    }
}
