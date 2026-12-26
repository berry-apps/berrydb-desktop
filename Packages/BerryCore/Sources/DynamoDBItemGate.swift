import BerryDriverKit
import Foundation

/// The one path from the app to the item API of DynamoDB. A write is
/// classified, approved by `ProtectionGate` under the policy SQL statements
/// use, and sent only against a `WriteAuthorization` that covers its text,
/// which is its whole body. Every request enters the history like a statement.
public enum DynamoDBItemGate {
    public static func operation(of request: DynamoDBItemRequest) -> ClassifiedOperation {
        let effect: WriteEffect = switch request.operation {
        case .query, .scan, .getItem: .read
        case .putItem: .dataWrite(request.onlyAdds ? .insert : .replace, hasTopLevelWhere: false)
        // Both name one item by its whole key.
        case .updateItem: .dataWrite(.update, hasTopLevelWhere: true)
        case .deleteItem: .dataWrite(.delete, hasTopLevelWhere: true)
        }
        return ClassifiedOperation(effect: effect, display: request.text)
    }

    /// One approval for all of `requests`. Nil when refused.
    public static func authorize(
        _ requests: [DynamoDBItemRequest], on session: Session, presenter: (any WritePrompter)? = QueryService.writePrompter
    ) async -> WriteAuthorization? {
        await ProtectionGate.authorize(
            .classified(requests.map { operation(of: $0) }, target: WriteTarget(session: session)),
            policy: QueryService.policy(for: session), presenter: presenter
        )
    }

    /// Sends `request` once. Cancelling the calling task ends a read. A write
    /// that was sent runs on: ending its request would leave open whether the
    /// server carried it out.
    public static func send(
        _ request: DynamoDBItemRequest, on session: Session, authorization: WriteAuthorization? = nil,
        recordHistory: Bool = true
    ) async throws -> DynamoDBItemResponse {
        // The tunnel can be back up by the time an error arrives.
        let tied = session.tieRun()
        defer { tied.end() }
        guard let connection = session.connection as? any DynamoDBItemRequesting else {
            throw DriverError.unsupported("This connection has no item API")
        }
        guard session.canSend else { throw DriverError.notSent(.connectionDown) }
        if request.operation.writes { try spend(authorization, on: request, session: session) }
        try Task.checkCancellation()

        let startedAt = Date()
        let clock = ContinuousClock()
        let began = clock.now
        func record(_ status: ExecutedStatement.Status, rowCount: Int? = nil, error: (any Error)? = nil) {
            guard recordHistory, session.recordHistory else { return }
            QueryService.historySink?.record(ExecutedStatement(
                profileID: session.profileID, sql: request.text, startedAt: startedAt, duration: clock.now - began,
                status: status, rowCount: rowCount, errorMessage: error?.localizedDescription, sessionID: session.id
            ))
        }
        do {
            let response: DynamoDBItemResponse
            if request.operation.writes {
                response = try await Task { try await connection.send(request) }.value
            } else {
                response = try await connection.send(request)
            }
            record(.success, rowCount: request.operation.writes ? nil : response.count ?? response.items.count)
            return response
        } catch let caught {
            var ended: any Error = caught
            if let failure = caught as? DriverError {
                ended = session.tunnel.interruption(of: failure, isWrite: request.operation.writes, wasLost: tied.isLost)
            }
            // The task of a write is never cancelled, so a request that was
            // ended all the same can have arrived.
            let isOpenWrite = request.operation.writes && ended.isCancellation
            let error: any Error = isOpenWrite ? DriverError.writeOutcomeUnknown : ended
            if error.isCancellation { record(.cancelled) } else { record(.init(endedBy: error), error: error) }
            throw error
        }
    }

    public static func tableDetails(of table: String, on session: Session) async throws -> DynamoDBTableDetails {
        guard let connection = session.connection as? any DynamoDBItemRequesting else {
            throw DriverError.unsupported("This connection has no item API")
        }
        return try await connection.tableDetails(of: table)
    }

    private static func spend(
        _ authorization: WriteAuthorization?, on request: DynamoDBItemRequest, session: Session
    ) throws {
        let classified = operation(of: request)
        let policy = QueryService.policy(for: session)
        if policy.protection.isReadOnly, let refusal = ReadOnlyMode.refusal(of: [classified]) {
            throw DriverError.refusedReadOnly(refusal)
        }
        guard let authorization, authorization.covers(classified, sessionID: session.id, policy: policy) else {
            throw DriverError.cancelled
        }
    }
}
