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
    }

    static func refusal(of request: WriteRequest) -> ReadOnlyRefusal? {
        switch request {
        case .sqlStatements(let statements, let target):
            statements.lazy.compactMap { refusal(of: $0, driver: target.driver) }.first
        case .accountCreation: .change
        case .sqlStream, .externalTool: .file
        case .classified(let operations, _): refusal(of: operations)
        }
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
