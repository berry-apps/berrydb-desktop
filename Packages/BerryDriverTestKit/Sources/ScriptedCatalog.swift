import BerryDriverKit

/// Answers each statement with the rows, or the error, of the first entry
/// whose text it contains, and with no rows where there is none. It keeps what
/// it was asked. The statements with a text of `late` have no answer within
/// any limit.
public actor ScriptedCatalog: ActivityQuerying {
    public private(set) var statements: [String] = []
    private let answers: [(String, ActivityRows)]
    private let failures: [(String, any Error)]
    private let late: [String]

    public init(_ answers: [(String, ActivityRows)] = [], failing failures: [(String, any Error)] = [], late: [String] = []) {
        self.answers = answers
        self.failures = failures
        self.late = late
    }

    public func rows(_ statement: String) async throws -> ActivityRows {
        statements.append(statement)
        if let failure = failures.first(where: { statement.contains($0.0) }) { throw failure.1 }
        return answers.first { statement.contains($0.0) }?.1 ?? ActivityRows(columns: [], rows: [])
    }

    public func rows(_ statement: String, within limit: Duration) async throws -> ActivityRows? {
        guard !late.contains(where: { statement.contains($0) }) else {
            statements.append(statement)
            return nil
        }
        return try await rows(statement)
    }
}
