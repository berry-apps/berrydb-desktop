import BerryCore
import BerryDataSourceKit
import BerryDriverKit
import BerryKeyValueKit
import BerryTunnel
import os

/// The connection of a session without a SQL gate. Every copy goes on with
/// the connection that replaces one lost with its SSH tunnel.
struct ReopenableConnection<Connection: Sendable>: Sendable {
    typealias Connect = @Sendable () async throws -> Connection

    private struct State: Sendable {
        var connection: Connection
        /// Counts the lost connections, so that a request knows whether it
        /// ended with one.
        var losses = 0
        /// Set from a loss until the new connection is there.
        var isSuspended = false
        /// Writes that were sent and have no answer yet.
        var writes = 0
    }

    private let state: OSAllocatedUnfairLock<State>
    private let tunnel: SSHTunnel?
    private let connect: Connect?

    init(_ connection: Connection, tunnel: SSHTunnel?, connect: Connect?) {
        state = OSAllocatedUnfairLock(initialState: State(connection: connection))
        self.tunnel = tunnel
        self.connect = connect
    }

    var current: Connection { state.withLock { $0.connection } }

    /// Which connection a request would go to, for what has a connection of
    /// its own through the same tunnel. Nil while there is none.
    var line: Int? {
        guard tunnel?.isConnected != false else { return nil }
        return state.withLock { $0.isSuspended ? nil : $0.losses }
    }

    /// Runs `body`, which sends one request. It is refused while there is no
    /// connection. One cut off by a loss is never sent again, and nobody
    /// knows what became of a write.
    func sending<Value: Sendable>(
        isWrite: Bool, isolation: isolated (any Actor)? = #isolation, _ body: (Connection) async throws -> Value
    ) async throws -> Value {
        try tunnel.requireConnected()
        let before = state.withLock { state in
            if isWrite, !state.isSuspended { state.writes += 1 }
            return state
        }
        if before.isSuspended { throw DriverError.notSent(.connectionDown) }
        defer { if isWrite { state.withLock { $0.writes -= 1 } } }
        do {
            return try await body(before.connection)
        } catch {
            // The driver can hear of the end before the tunnel does.
            let isLoss = tunnel != nil && Self.isLoss(error)
            let wasLost = isLoss || tunnel?.isConnected == false || state.withLock { $0.losses } != before.losses
            if error.isCancellation || !wasLost { throw error }
            throw isWrite ? DriverError.writeOutcomeUnknown : .interrupted
        }
    }

    private static func isLoss(_ error: any Error) -> Bool {
        switch error {
        case DriverError.connectionLost, DataSourceError.connectionLost: true
        case KeyValueConnectionError.lost: true
        default: false
        }
    }

    /// Waits until the writes that were sent have ended, or their connection
    /// has.
    func waitForWrites() async {
        while state.withLock({ $0.writes }) > 0, tunnel?.isConnected != false {
            guard (try? await Task.sleep(nanoseconds: 10_000_000)) != nil else { return }
        }
    }

    func suspend() {
        state.withLock {
            $0.losses += 1
            $0.isSuspended = true
        }
    }

    /// Connects again through the tunnel, which is back up. `prepare` brings
    /// the new connection to where the lost one was; `close` ends one that is
    /// not used.
    func reopen(
        prepare: (Connection) async throws -> Void = { _ in }, close: @escaping @Sendable (Connection) async -> Void
    ) async throws {
        guard let connect else { throw DriverError.notConnected }
        let fresh = try await connect()
        do {
            try await prepare(fresh)
            try Task.checkCancellation()
        } catch {
            await close(fresh)
            throw error
        }
        let old = state.withLock { state in
            defer {
                state.connection = fresh
                state.isSuspended = false
            }
            return state.connection
        }
        // A driver can wait for a goodbye that never arrives.
        Task { await close(old) }
    }
}

extension ReopenableConnection where Connection == any DataSourceConnection {
    func query(_ query: DataSourceQuery, isWrite: Bool = false) -> AsyncThrowingStream<DataSourceEvent, Error> {
        events(isWrite: isWrite) { $0.query(query) }
    }

    /// The stream that `make` gets from the connection. Through a tunnel, a
    /// lost connection is reported as `sending` does.
    func events<Event: Sendable>(
        isWrite: Bool = false,
        _ make: @escaping @Sendable (Connection) -> AsyncThrowingStream<Event, Error>
    ) -> AsyncThrowingStream<Event, Error> {
        if tunnel == nil, line != nil { return make(current) }
        return PacedStream.make { writer in
            let task = Task {
                do {
                    try await sending(isWrite: isWrite) { connection in
                        for try await event in make(connection) {
                            writer.yield(event)
                            await writer.room()
                        }
                    }
                    writer.finish()
                } catch {
                    writer.finish(throwing: error)
                }
            }
            writer.onTermination { _ in task.cancel() }
        }
    }
}
