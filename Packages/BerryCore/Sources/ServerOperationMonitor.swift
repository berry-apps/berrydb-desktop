import BerryDriverKit
import Foundation

/// The counterpart of `ServerActivityMonitor` for a server without
/// sessions to list: reads the operations that run and stops one, on a
/// connection of its own, so neither waits behind the person's query.
///
/// The connection is opened for the first list and closed with `close()`.
public actor ServerOperationMonitor {
    public typealias Open = @Sendable () async throws -> any OperationMonitoring

    private let sessionID: UUID
    private let profileID: UUID?
    private let ownSessions: OwnServerSessions
    private let open: Open
    private var opening: Task<any OperationMonitoring, any Error>?
    private var isClosed = false

    /// `sessionID` and `profileID` are those the person's own connection is
    /// registered with in `ownSessions`.
    public init(sessionID: UUID, profileID: UUID?, ownSessions: OwnServerSessions = .shared, open: @escaping Open) {
        self.sessionID = sessionID
        self.profileID = profileID
        self.ownSessions = ownSessions
        self.open = open
    }

    public func listing(following earlier: ServerActivityListing? = nil) async throws -> ServerActivityListing {
        let connection = try await connected()
        let known = earlier?.connectionID == connection.id ? earlier?.access : nil
        let own = await ownSessions.roles(sessionID: sessionID, profileID: profileID)
        do {
            let snapshot = try await connection.operations(ownConnections: own, knownAccess: known)
            return ServerActivityListing(sessions: snapshot.sessions, access: snapshot.access, connectionID: connection.id)
        } catch {
            if await !connection.ping() { await discard(connection) }
            throw error
        }
    }

    /// Stops the operation `target`, which `listing` showed, see
    /// `ServerActivityMonitor.send`. `policy` is asked again right before the
    /// request is sent: the confirmation can stay open for long.
    public func stop(
        _ target: SessionSnapshot, listedIn listing: ServerActivityListing, at place: WriteTarget,
        policy: @Sendable () -> ProtectionPolicy, presenter: (any WritePrompter)? = QueryService.writePrompter
    ) async throws -> SessionActionOutcome {
        try ServerActivityMonitor.check(target)
        let command = try await connected().stopCommand(for: target.id)
        guard let authorization = try await ServerActivityMonitor.approval(
            for: .cancelStatement, on: target, by: command, listedIn: listing, policy: policy(), at: place, presenter: presenter,
            connectionID: { try await self.connected().id }, relist: { try await self.listing(following: listing) }
        ) else { return .declined }
        defer { authorization.finish() }
        let connection = try await connected()
        guard connection.id == listing.connectionID else { throw SessionActionError.sessionChanged }
        let operation = ClassifiedOperation(effect: .sessionControl, display: command, typedName: target.id.text)
        guard authorization.covers(operation, sessionID: place.sessionID, policy: policy()) else { return .declined }
        do {
            try await connection.stopOperation(target.id)
        } catch let error as DriverError {
            // Only a refusal says that the request had no effect.
            guard case .queryFailed = error else { throw SessionActionError.outcomeUnknown }
            throw error
        } catch {
            throw SessionActionError.outcomeUnknown
        }
        return .sent
    }

    public func close() async {
        isClosed = true
        let last = opening
        opening = nil
        if let connection = try? await last?.value { await connection.close() }
    }

    private func connected() async throws -> any OperationMonitoring {
        guard !isClosed else { throw DriverError.notConnected }
        if let opening { return try await opening.value }
        let task = Task { [open, ownSessions, sessionID, profileID] in
            let connection = try await open()
            await ownSessions.register(connection, role: .monitor, sessionID: sessionID, profileID: profileID)
            return connection
        }
        opening = task
        do {
            return try await task.value
        } catch {
            if opening == task { opening = nil }
            throw error
        }
    }

    private func discard(_ connection: any OperationMonitoring) async {
        guard let opening, let current = try? await opening.value, current.id == connection.id else { return }
        self.opening = nil
        await connection.close()
    }
}
