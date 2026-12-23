import BerryCore
import BerryDriverKit
import Foundation

/// Reads the catalog for the diagrams of a workspace, one read at a time, on
/// a connection that nothing else uses.
///
/// A read that is cancelled or takes too long is given up at once, whether or
/// not the server stops: the driver for SQL Server cannot cancel a statement,
/// and the one for MySQL does not cancel an introspector's. The connection is
/// then dropped, so the next read opens another instead of waiting behind the
/// abandoned statement.
actor DiagramReader {
    enum Failure: Error, Equatable {
        case tookTooLong(Duration)
        /// The server refused to change to the database of the tables. Azure
        /// SQL Database does for every one but its own
        /// (https://learn.microsoft.com/en-us/sql/t-sql/language-elements/use-transact-sql).
        case databaseRefused(String, reason: String)
    }

    private let connections: MetadataConnections
    private let limit: Duration
    /// An actor takes other calls while one of its own waits, so the turn is
    /// kept here. Without it, a second diagram could change the database
    /// between the first one's `USE` and its reads.
    private var isReading = false
    private var waiting: [(id: UUID, turn: CheckedContinuation<Void, any Error>)] = []

    /// - Parameter limit: the most one read may take. Only PostgreSQL, MySQL
    ///   and MariaDB bound a catalog statement on their own.
    init(connections: MetadataConnections, limit: Duration = MetadataConnections.statementTimeout) {
        self.connections = connections
        self.limit = limit
    }

    /// What `body` reads with an introspector of `database`, which is nil
    /// where a table's own reference says which database it is in.
    func read<T: Sendable>(
        for session: Session, database: String?, _ body: @escaping @Sendable (any Introspector) async throws -> T
    ) async throws -> T {
        try await takeTurn()
        do {
            let value = try await readInTurn(for: session, database: database, body)
            passTurn()
            return value
        } catch {
            // Also after an error of the server: it may be the last thing a
            // lost connection says, and connecting again costs little.
            await connections.abandon(sessionID: session.id)
            passTurn()
            throw error
        }
    }

    private func readInTurn<T: Sendable>(
        for session: Session, database: String?, _ body: @escaping @Sendable (any Introspector) async throws -> T
    ) async throws -> T {
        let connections = connections
        let connection = try await Self.answer(within: limit) { try await connections.connection(for: session) }
        do {
            return try await Self.answer(within: limit) {
                let introspector = try await Self.introspector(of: connection, in: database)
                // PostgreSQL bounds its statements only inside such a scope.
                guard let scoping = introspector as? any CatalogReadScoping else { return try await body(introspector) }
                return try await scoping.withCatalogReads { try await body(introspector) }
            }
        } catch let error where Self.isGivenUp(error) {
            connection.cancelCurrentQuery()
            throw error
        }
    }

    private static func isGivenUp(_ error: any Error) -> Bool {
        if case Failure.tookTooLong = error { return true }
        return error is CancellationError
    }

    private static func introspector(of connection: any DriverConnection, in database: String?) async throws -> any Introspector {
        guard let database, let switching = connection as? any DatabaseSwitching, !switching.objectNamesCarryDatabase else {
            return connection.introspector
        }
        do {
            try await switching.setDatabase(database)
        } catch DriverError.queryFailed(let message, _) {
            throw Failure.databaseRefused(database, reason: message)
        }
        return switching.introspector(in: database)
    }

    // MARK: Turns

    private func takeTurn() async throws {
        try Task.checkCancellation()
        guard isReading else {
            isReading = true
            return
        }
        let id = UUID()
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { waiting.append((id, $0)) }
        } onCancel: {
            Task { await self.leaveQueue(id) }
        }
    }

    private func leaveQueue(_ id: UUID) {
        guard let index = waiting.firstIndex(where: { $0.id == id }) else { return }
        waiting.remove(at: index).turn.resume(throwing: CancellationError())
    }

    private func passTurn() {
        if waiting.isEmpty {
            isReading = false
        } else {
            waiting.removeFirst().turn.resume()
        }
    }

    // MARK: Giving up

    /// What `work` answers, unless the limit passes or the caller is cancelled
    /// before. `work` runs in a task of its own and may go on after that; a
    /// task group would wait for it.
    private static func answer<T: Sendable>(
        within limit: Duration, _ work: @escaping @Sendable () async throws -> T
    ) async throws -> T {
        let answer = FirstAnswer<T>()
        let working = Task {
            do { answer.give(.success(try await work())) } catch { answer.give(.failure(error)) }
        }
        let timer = Task {
            // Task.sleep(nanoseconds:) and not Task.sleep(for:), which can
            // crash in a release build
            // (https://github.com/swiftlang/swift/issues/86204).
            try await Task.sleep(nanoseconds: limit.nanoseconds)
            answer.give(.failure(Failure.tookTooLong(limit)))
        }
        defer {
            working.cancel()
            timer.cancel()
        }
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { answer.wait(with: $0) }
        } onCancel: {
            answer.give(.failure(CancellationError()))
        }
    }
}

extension Duration {
    var nanoseconds: UInt64 {
        let (seconds, attoseconds) = components
        return UInt64(seconds) * 1_000_000_000 + UInt64(attoseconds / 1_000_000_000)
    }
}

/// Resumes its continuation with the first answer it is given.
private final class FirstAnswer<T: Sendable>: @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: CheckedContinuation<T, any Error>?
    private var answer: Result<T, any Error>?

    func wait(with continuation: CheckedContinuation<T, any Error>) {
        let known = lock.withLock {
            if answer == nil { self.continuation = continuation }
            return answer
        }
        if let known { continuation.resume(with: known) }
    }

    func give(_ result: Result<T, any Error>) {
        let waiting = lock.withLock { () -> CheckedContinuation<T, any Error>? in
            guard answer == nil else { return nil }
            answer = result
            defer { continuation = nil }
            return continuation
        }
        waiting?.resume(with: result)
    }
}
