import BerryDriverKit
import Foundation

/// What a connection in read-only mode may send: reads, transaction control
/// and settings of its own session, except those that would end the mode.
/// Everything else is refused before it is sent, on every engine, and no
/// approval changes that. Where `DriverID.enforcesReadOnlyMode` holds, the
/// server refuses writes as well, among them those inside a function that a
/// read calls, which the text does not show.
package enum ReadOnlyMode {
    package static func refusal(of operations: [ClassifiedOperation]) -> ReadOnlyRefusal? {
        var refusal: ReadOnlyRefusal?
        for operation in operations {
            switch operation.effect {
            case .read, .transactionControl, .sessionState: continue
            case .unknown: refusal = .unrecognized
            case .lockingRead, .dataWrite, .schemaChange, .dataLossDDL, .schemaDrop, .privilege, .accountDrop,
                 .sessionControl, .serverSideEffect, .procedural, .statistics:
                return .change
            }
        }
        return refusal
    }

    package static func refusal(of sql: String, driver: DriverID?) -> ReadOnlyRefusal? {
        finding(in: sql, driver: driver) ?? refusal(of: DangerGuard.classify(sql, driver: driver))
            ?? (driver == .mysql && asksForPlanOfWrite(sql) ? .planOfWrite : nil)
    }

    /// MySQL 8.4.13 and MariaDB 11.8.10 answer it with error 1792 in a
    /// read-only transaction, which does not say what to do about it.
    private static func asksForPlanOfWrite(_ sql: String) -> Bool {
        SQLLexer.lex(sql, driver: .mysql).statements.contains { statement in
            let tokens = statement.tokens
            func word(_ index: Int) -> String? {
                guard tokens.indices.contains(index), tokens[index].kind == .word, tokens[index].depth == 0,
                      // The column `t.update`.
                      index == 0 || tokens[index - 1].kind != .punctuation(".") else { return nil }
                return tokens[index].text(in: sql).uppercased()
            }
            guard let lead = word(0), ["EXPLAIN", "DESCRIBE", "DESC"].contains(lead) else { return false }
            return tokens.indices.contains { index in
                switch word(index) {
                case "DELETE": true
                case "UPDATE": word(index - 1) != "FOR"
                // Both are also functions of a read.
                case "INSERT", "REPLACE": index + 1 < tokens.count && tokens[index + 1].kind != .punctuation("(")
                default: false
                }
            }
        }
    }

    static func refusal(of request: WriteRequest) -> ReadOnlyRefusal? {
        switch request {
        case .sqlStatements(let statements, let target): refusal(ofAny: statements, driver: target.driver)
        // What a statement does says more than how often it runs.
        case .repeatedBatch(let statements, _, let target):
            refusal(ofAny: statements, driver: target.driver) ?? .repeatedBatch
        case .accountCreation: .change
        case .sqlStream, .externalTool: .file
        case .classified(let operations, _): refusal(of: operations)
        }
    }

    /// Reads a statement that stands there more than once only the first time.
    private static func refusal(ofAny statements: [String], driver: DriverID?) -> ReadOnlyRefusal? {
        var seen: Set<String> = []
        for sql in statements where seen.insert(sql).inserted {
            if let refusal = refusal(of: sql, driver: driver) { return refusal }
        }
        return nil
    }

    // MARK: Statements that classify as harmless

    private static let settings = ["TRANSACTION_READ_ONLY", "TX_READ_ONLY", "QUERY_ONLY"]
    private static let leads: Set<String> = [
        "SET", "RESET", "DISCARD", "BEGIN", "START", "PRAGMA", "XA", "PREPARE", "COMMIT", "ROLLBACK",
    ]

    /// Statements that would end the mode, and those that finish a
    /// transaction prepared somewhere else. Both classify as transaction
    /// control or as a setting of the session.
    private static func finding(in sql: String, driver: DriverID?) -> ReadOnlyRefusal? {
        for reading in SQLLexer.readings(sql, driver: driver).readings {
            for statement in reading.statements {
                let words = statement.tokens.compactMap { token -> String? in
                    switch token.kind {
                    case .word: token.text(in: sql).uppercased()
                    case .quotedIdentifier, .string: SQLStatementClassifier.unquoted(token.text(in: sql)).uppercased()
                    default: nil
                    }
                }
                guard let lead = words.first else { continue }
                // `set_config` is the function form of SET.
                guard leads.contains(lead) || words.contains("SET_CONFIG") else { continue }
                if endsMode(words, lead: lead) { return .endsMode }
                // COMMIT PREPARED and MySQL's XA COMMIT save the writes of a
                // transaction another session left behind
                // (https://www.postgresql.org/docs/current/sql-commit-prepared.html,
                // https://dev.mysql.com/doc/refman/8.4/en/xa-statements.html).
                let second = words.dropFirst().first
                if lead == "XA" || second == "PREPARED" || (lead == "PREPARE" && second == "TRANSACTION") { return .change }
            }
        }
        return nil
    }

    private static func endsMode(_ words: [String], lead: String) -> Bool {
        // MySQL joins the scope to the name, as in
        // `@@session.transaction_read_only`.
        if words.contains(where: { word in settings.contains(where: word.hasSuffix) }) { return true }
        if zip(words, words.dropFirst()).contains(where: { $0 == "READ" && $1 == "WRITE" }) { return true }
        let second = words.dropFirst().first
        // MariaDB's `SET STATEMENT … FOR` runs the statement behind FOR with
        // other settings (https://mariadb.com/kb/en/set-statement/).
        if lead == "SET", second == "STATEMENT" { return true }
        return (lead == "RESET" || lead == "DISCARD") && second == "ALL"
    }
}
