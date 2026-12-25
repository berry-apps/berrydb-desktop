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
    public private(set) var isConnectionLost = false
    /// Whether the server found the statement itself wrong. It did not when
    /// it stopped it, and only its own errors have fields: a lost connection
    /// and what the app or a library refuses have none.
    public var isAboutStatement: Bool { fields?.isStop == false }

    public init(message: String) { self.message = message }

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

    public init(_ error: any Error) {
        switch error as? DriverError {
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
            isConnectionLost = true
        case .notConnected?:
            message = error.localizedDescription
            isConnectionLost = true
        default:
            message = error.localizedDescription
        }
    }
}
