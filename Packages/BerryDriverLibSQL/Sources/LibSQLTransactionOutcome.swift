import Foundation

/// What the probe step placed before a script statement reported. The probe
/// is `SELECT 1` under the condition "the previous statement succeeded and
/// the connection is in autocommit", so it runs exactly when no transaction
/// is open just before the statement. sqld evaluates a step's condition when
/// the step is reached, against the connection's autocommit flag at that
/// moment (`try_step` and `eval_cond` in
/// https://github.com/tursodatabase/libsql/blob/libsql-server-v0.24.33/libsql-server/src/connection/program.rs).
enum LibSQLProbeResult: Equatable, Sendable {
    /// No transaction was open before the statement.
    case ran
    /// A transaction was open before the statement. A skipped step has
    /// neither a result nor an error
    /// (https://github.com/tursodatabase/libsql/blob/main/docs/HRANA_3_SPEC.md,
    /// "Batches").
    case skipped
    /// The probe itself failed, or the response had no entry for it, so
    /// nothing is known about the statement after it.
    case failed
}

/// What a failed script step did to the transaction, read from where the
/// script stood before the failing step and whether the server reports
/// autocommit after the script. SQLite rolls the whole transaction back on
/// some errors, such as the `ROLLBACK` conflict clause, `SQLITE_FULL` or
/// `SQLITE_IOERR`
/// (https://www.sqlite.org/lang_transaction.html#response_to_errors_within_a_transaction),
/// so a transaction open before the step can be gone after it.
enum LibSQLTransactionOutcome: Equatable, Sendable {
    /// No transaction ended because of the failing step.
    case unchanged
    /// The failing step rolled back a transaction the script itself had
    /// opened. Client and server agree that no transaction is open, so the
    /// error only needs to say so.
    case scriptTransactionRolledBack
    /// The failing step rolled back the transaction that was open before the
    /// script and that the script never ended. Statements after it would run
    /// in autocommit while the user still expects the transaction, so the
    /// connection refuses them until `ROLLBACK`.
    case priorTransactionLost

    /// - Parameters:
    ///   - probeResults: element `k` is the probe before script statement
    ///     `k + 1`; there is no probe before the first statement.
    ///   - failedIndex: the first script statement that failed, if any.
    ///   - startedInTransaction: a transaction was open before the script.
    ///   - isAutocommitAfter: the server reports autocommit after the script.
    static func afterBatch(
        probeResults: [LibSQLProbeResult],
        failedIndex: Int?,
        startedInTransaction: Bool,
        isAutocommitAfter: Bool
    ) -> LibSQLTransactionOutcome {
        guard let failedIndex, isAutocommitAfter else { return .unchanged }
        let probesUpToFailure = (0..<failedIndex).map { index in
            index < probeResults.count ? probeResults[index] : .failed
        }
        // A failed probe leaves the state before the statement unknown; it is
        // read as "in a transaction", since a rollback notice that was not
        // needed costs less than a lost transaction nobody was told about.
        let inTransactionBefore = probesUpToFailure.last.map { $0 != .ran } ?? startedInTransaction
        guard inTransactionBefore else { return .unchanged }
        if startedInTransaction, !probesUpToFailure.contains(.ran) {
            return .priorTransactionLost
        }
        return .scriptTransactionRolledBack
    }
}

/// Follows a script's statements by their leading keywords to tell whether a
/// transaction is open after each one. Used only where the server cannot
/// say so itself: a server that refuses the `is_autocommit` batch condition,
/// or a response without a `get_autocommit` result. It cannot see a
/// statement that fails, a savepoint opened by an earlier script, or a
/// transaction ended inside a trigger, so the server's own answer is always
/// preferred.
struct LibSQLTransactionModel {
    private(set) var inTransaction: Bool
    /// Savepoint names, outermost first, opened in the statements seen.
    private var savepoints: [String] = []
    /// The outermost savepoint opened the transaction, so releasing it
    /// commits.
    private var savepointOpenedTransaction = false

    init(inTransaction: Bool) {
        self.inTransaction = inTransaction
    }

    /// Applies every statement, and returns what a probe before each
    /// statement after the first would have reported.
    mutating func simulatedProbeResults(for statements: [String]) -> [LibSQLProbeResult] {
        var probes: [LibSQLProbeResult] = []
        for (index, statement) in statements.enumerated() {
            if index > 0 { probes.append(inTransaction ? .skipped : .ran) }
            apply(statement)
        }
        return probes
    }

    /// Savepoint rules from https://www.sqlite.org/lang_savepoint.html: a
    /// `SAVEPOINT` outside a transaction opens one; `RELEASE` removes the
    /// named savepoint and every later one, and commits when that empties
    /// the stack of a transaction a savepoint opened; `ROLLBACK TO` keeps
    /// the transaction open; a `RELEASE` of an unknown name changes
    /// nothing. The `SAVEPOINT` keyword after `RELEASE` is optional and
    /// names match without regard to ASCII case, as the sqlite3 3.54.0 shell
    /// shows (`SAVEPOINT abc; RELEASE ABC` commits).
    mutating func apply(_ statement: String) {
        let tokens = Self.leadingTokens(of: statement, maxCount: 4)
        guard let first = tokens.first?.uppercased() else { return }
        switch first {
        case "BEGIN":
            if !inTransaction {
                inTransaction = true
                savepoints = []
                savepointOpenedTransaction = false
            }
        case "SAVEPOINT":
            guard tokens.count > 1 else { return }
            if !inTransaction {
                inTransaction = true
                savepoints = []
                savepointOpenedTransaction = true
            }
            savepoints.append(tokens[1])
        case "RELEASE":
            let rest = tokens.dropFirst()
            let name = rest.first?.uppercased() == "SAVEPOINT" ? rest.dropFirst().first : rest.first
            guard let name, let index = lastSavepoint(named: name) else { return }
            savepoints.removeSubrange(index...)
            if savepoints.isEmpty, savepointOpenedTransaction {
                inTransaction = false
                savepointOpenedTransaction = false
            }
        case "ROLLBACK":
            let upper = tokens.map { $0.uppercased() }
            if let to = upper.firstIndex(of: "TO") {
                let afterTo = Array(tokens[(to + 1)...])
                let name = afterTo.first?.uppercased() == "SAVEPOINT" ? afterTo.dropFirst().first : afterTo.first
                if let name, let index = lastSavepoint(named: name) {
                    savepoints.removeSubrange((index + 1)...)
                }
                return
            }
            endTransaction()
        case "COMMIT", "END":
            endTransaction()
        default:
            return
        }
    }

    private mutating func endTransaction() {
        inTransaction = false
        savepoints = []
        savepointOpenedTransaction = false
    }

    private func lastSavepoint(named name: String) -> Int? {
        savepoints.lastIndex { Self.asciiCaseInsensitiveEqual($0, name) }
    }

    private static func asciiCaseInsensitiveEqual(_ lhs: String, _ rhs: String) -> Bool {
        func folded(_ text: String) -> [UInt8] {
            text.utf8.map { $0 >= UInt8(ascii: "A") && $0 <= UInt8(ascii: "Z") ? $0 | 0x20 : $0 }
        }
        return folded(lhs) == folded(rhs)
    }

    /// The first words of a statement, skipping whitespace and comments, with
    /// a quoted identifier (`"…"`, `` `…` ``, `[…]` or `'…'`) read as one word
    /// without its quotes, so a quoted savepoint name is matched as SQLite
    /// matches it.
    static func leadingTokens(of sql: String, maxCount: Int) -> [String] {
        let bytes = Array(sql.utf8)
        var tokens: [String] = []
        var index = 0
        while index < bytes.count, tokens.count < maxCount {
            let byte = bytes[index]
            let next = index + 1 < bytes.count ? bytes[index + 1] : 0
            switch byte {
            case UInt8(ascii: " "), UInt8(ascii: "\t"), UInt8(ascii: "\n"), UInt8(ascii: "\r"):
                index += 1
            case UInt8(ascii: "-") where next == UInt8(ascii: "-"):
                while index < bytes.count, bytes[index] != UInt8(ascii: "\n") { index += 1 }
            case UInt8(ascii: "/") where next == UInt8(ascii: "*"):
                index += 2
                while index + 1 < bytes.count,
                      !(bytes[index] == UInt8(ascii: "*") && bytes[index + 1] == UInt8(ascii: "/")) {
                    index += 1
                }
                index = min(index + 2, bytes.count)
            case UInt8(ascii: "\""), UInt8(ascii: "`"), UInt8(ascii: "'"), UInt8(ascii: "["):
                let close = byte == UInt8(ascii: "[") ? UInt8(ascii: "]") : byte
                var word: [UInt8] = []
                index += 1
                while index < bytes.count {
                    if bytes[index] == close {
                        // A doubled quote stands for one quote character.
                        if close != UInt8(ascii: "]"), index + 1 < bytes.count, bytes[index + 1] == close {
                            word.append(close)
                            index += 2
                            continue
                        }
                        index += 1
                        break
                    }
                    word.append(bytes[index])
                    index += 1
                }
                tokens.append(String(decoding: word, as: UTF8.self))
            default:
                guard isWordByte(byte) else { return tokens }
                let start = index
                while index < bytes.count, isWordByte(bytes[index]) { index += 1 }
                tokens.append(String(decoding: bytes[start..<index], as: UTF8.self))
            }
        }
        return tokens
    }

    private static func isWordByte(_ byte: UInt8) -> Bool {
        byte >= 0x80 || byte == UInt8(ascii: "_") || byte == UInt8(ascii: "$")
            || (byte >= UInt8(ascii: "0") && byte <= UInt8(ascii: "9"))
            || (byte | 0x20 >= UInt8(ascii: "a") && byte | 0x20 <= UInt8(ascii: "z"))
    }
}
