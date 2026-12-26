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
    private let listBound: Duration
    private var opening: Task<any OperationMonitoring, any Error>?
    /// The connection `opening` gave, once a caller got it.
    private var connectionID: UUID?
    private var isClosed = false

    /// `sessionID` and `profileID` are those the person's own connection is
    /// registered with in `ownSessions`.
    public init(sessionID: UUID, profileID: UUID?, ownSessions: OwnServerSessions = .shared, open: @escaping Open) {
        self.init(
            sessionID: sessionID, profileID: profileID, ownSessions: ownSessions, listBound: ServerActivityMonitor.listBound, open: open
        )
    }

    /// `listBound` as in `ServerActivityMonitor`.
    init(sessionID: UUID, profileID: UUID?, ownSessions: OwnServerSessions, listBound: Duration, open: @escaping Open) {
        self.sessionID = sessionID
        self.profileID = profileID
        self.ownSessions = ownSessions
        self.listBound = listBound
        self.open = open
    }

    public func listing(following earlier: ServerActivityListing? = nil) async throws -> ServerActivityListing {
        let connection = try await connected()
        guard let listing = try await boundedResult(within: listBound, of: {
            try await self.read(from: connection, following: earlier)
        }) else {
            forget(connection)
            // Closing can wait for what never comes as well.
            Task { await connection.close() }
            throw ServerActivityMonitor.noAnswer(within: listBound)
        }
        return listing
    }

    private func read(
        from connection: any OperationMonitoring, following earlier: ServerActivityListing?
    ) async throws -> ServerActivityListing {
        let known = earlier?.connectionID == connection.id ? earlier?.access : nil
        let own = await ownSessions.roles(sessionID: sessionID, profileID: profileID)
        do {
            let snapshot = try await connection.operations(ownConnections: own, knownAccess: known)
            return ServerActivityListing(sessions: snapshot.sessions, access: snapshot.access, connectionID: connection.id)
        } catch {
            if await !connection.ping() {
                forget(connection)
                await connection.close()
            }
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

    /// The connection was lost with its SSH tunnel, and the next list opens
    /// another. The lost one closes in the background.
    public func abandon() {
        let lost = opening
        opening = nil
        connectionID = nil
        Task { if let connection = try? await lost?.value { await connection.close() } }
    }

    public func close() async {
        isClosed = true
        let last = opening
        opening = nil
        if let connection = try? await last?.value { await connection.close() }
    }

    /// Waits for the opening as long as for a list. One that takes longer is
    /// given up, and its connection is closed if it still comes.
    private func connected() async throws -> any OperationMonitoring {
        guard !isClosed else { throw DriverError.notConnected }
        let task: Task<any OperationMonitoring, any Error>
        if let opening {
            task = opening
        } else {
            task = Task { [open, ownSessions, sessionID, profileID] in
                let connection = try await open()
                await ownSessions.register(connection, role: .monitor, sessionID: sessionID, profileID: profileID)
                return connection
            }
            opening = task
            connectionID = nil
        }
        do {
            guard let connection = try await boundedResult(within: listBound, of: { try await task.value }) else {
                // Whoever waited for it as well finds it given up already.
                if opening == task { Task { if let late = try? await task.value { await late.close() } } }
                throw ServerActivityMonitor.noAnswer(within: listBound)
            }
            if opening == task { connectionID = connection.id }
            return connection
        } catch {
            if opening == task { opening = nil }
            throw error
        }
    }

    /// The next list opens another connection, unless it has one by now.
    private func forget(_ connection: any OperationMonitoring) {
        guard connectionID == connection.id else { return }
        opening = nil
        connectionID = nil
    }
}
