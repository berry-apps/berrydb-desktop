import BerryDriverKit

/// Why a statement failed, in the parts a result shows one by one. History,
/// the assistant and MCP get the error's own text instead, which leaves out
/// the parts that can hold values of rows.
public struct QueryFailure: Sendable, Equatable {
    /// The server's own words, without the app's "Query failed" before them.
    public let message: String
    public private(set) var code: String?
    /// Nil when the server did not answer, or its driver keeps only the
    /// message.
    public private(set) var fields: ServerErrorFields?
    public private(set) var isConnectionLost = false

    public init(message: String) { self.message = message }

    public init(_ error: any Error) {
        switch error as? DriverError {
        case .queryFailed(let message, let code, let fields)?:
            self.message = message
            self.code = fields?.code ?? code.map(String.init)
            self.fields = fields
        case .connectionLost?, .connectionFailed?, .notConnected?:
            message = error.localizedDescription
            isConnectionLost = true
        default:
            message = error.localizedDescription
        }
    }
}
