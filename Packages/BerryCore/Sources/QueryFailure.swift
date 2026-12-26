import BerryDriverKit

/// Why a statement failed, in the parts a result shows one by one. History,
/// the assistant and MCP get the error's own text instead, which leaves out
/// the parts that can hold values of rows.
public struct QueryFailure: Sendable, Equatable {
    /// The server's own words, without the app's "Query failed" before them.
    public private(set) var message: String
    public private(set) var code: String?
    /// Nil when the server did not answer, or its driver keeps only the
    /// message.
    public private(set) var fields: ServerErrorFields?
    /// The person has to connect again.
    public private(set) var isConnectionLost = false
    /// What failed is the connection, also where that comes back by itself.
    /// Nothing about the statement could be explained or fixed.
    public private(set) var isAboutConnection = false
    /// Whether the server found the statement itself wrong. It did not when
    /// it stopped it or other work was in the way, and only its own errors
    /// have fields: a lost connection and what the app or a library refuses
    /// have none.
    public var isAboutStatement: Bool {
        guard let fields, !fields.isStop else { return false }
        return ![code, fields.sqlState].compactMap(\.self).contains { code in
            Self.conflicts.contains(code) || code.hasPrefix("SQLITE_BUSY") || code.hasPrefix("SQLITE_LOCKED")
        }
    }
    /// PostgreSQL's transaction that an earlier error ended and its deadlock,
    /// a serialization conflict, which is also the SQLSTATE of a deadlock on
    /// MySQL, and the deadlock of SQL Server. On MySQL 1205 is a lock wait
    /// that ran out; no other engine has a code 1205.
    private static let conflicts: Set = ["25P02", "40P01", "40001", "1205"]

    private static let interrupted: String? = {
        if case .connectionLost(let detail) = DriverError.interrupted { return detail }
        return nil
    }()

    public init(message: String, isConnectionLost: Bool = false) {
        self.message = message
        self.isConnectionLost = isConnectionLost
        isAboutConnection = isConnectionLost
    }

    /// Without the passwords of `statement`, and without those in statements
    /// a function of the server ran for it, which any part can quote.
    package func masked(in statement: String, driver: DriverID?) -> QueryFailure {
        let parts = [\ServerErrorFields.detail, \.hint, \.context, \.internalQuery]
        var statements = [statement]
        for text in [message] + parts.compactMap({ fields?[keyPath: $0] }) {
            // In quotes a statement reads as one long name.
            statements += [text, text.replacingOccurrences(of: "\"", with: " ")]
        }
        func mask(_ text: String) -> String { SQLSecretRedactor.redact(message: text, of: statements, driver: driver) }
        var masked = self
        masked.message = mask(message)
        for field in parts {
            masked.fields?[keyPath: field] = fields?[keyPath: field].map(mask)
        }
        return masked
    }

    /// Without the values the statement was sent with, for a reader who is
    /// not to see them.
    package func masked(_ values: [TypedParameter]) -> QueryFailure {
        guard !values.isEmpty else { return self }
        var masked = self
        masked.message = StatementParameters.masked(message, values: values)
        for field in [\ServerErrorFields.detail, \.hint, \.context, \.internalQuery] {
            masked.fields?[keyPath: field] = fields?[keyPath: field].map { StatementParameters.masked($0, values: values) }
        }
        return masked
    }

    public init(_ error: any Error) {
        switch error as? DriverError {
        case let answered? where answered.isAnsweredWithUnknownOutcome:
            message = answered.localizedDescription
        case .queryFailed(let message, let code, let fields)?:
            self.message = message
            let code = fields?.code ?? code.map(String.init)
            // What SQLite calls every error that has no name of its own, so
            // it adds nothing to the message, also for a search.
            self.code = code == "SQLITE_ERROR" ? nil : code
            // DynamoDB's driver puts the name before the message.
            if let name = fields?.code, message.hasPrefix(name + ": ") { self.message.removeFirst(name.count + 2) }
            self.fields = fields
        case .connectionLost(let detail)?, .connectionFailed(let detail)?:
            message = detail
            // These two say what became of the statement, and nobody has to
            // connect again: they went through an SSH connection, which comes
            // back without the person, or to an engine that is asked over
            // HTTP.
            let isUnknown = (error as? DriverError)?.isWriteOutcomeUnknown == true
            isConnectionLost = detail != Self.interrupted && !isUnknown
            isAboutConnection = true
        case .notConnected?:
            message = error.localizedDescription
            isConnectionLost = true
            isAboutConnection = true
        case .notSent?:
            message = error.localizedDescription
            isAboutConnection = true
        default:
            message = error.localizedDescription
        }
    }
}
