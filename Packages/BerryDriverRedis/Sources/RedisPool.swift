import BerryKeyValueKit
import Foundation
import Logging
import Synchronization
import Valkey

/// The connections to one numbered database. `run` is the only way to use
/// one of them.
///
/// The client sends SELECT on every connection it opens and drops the reply
/// (valkey-swift 1.4.0 and 1.7.0, ValkeyChannelHandler.swift). A server that
/// refuses it, as one does while a script is over its time limit (`select.json`
/// of Valkey 9.0.0 has no flag `ALLOW_BUSY`), leaves the connection on
/// database 0 without a word, and the connection goes back into the pool. So
/// `run` asks each connection once more and waits for the answer. Remove this
/// once a release fails the connection instead.
@available(macOS 15, *)
final class RedisPool: Sendable {
    private struct Known {
        weak var connection: ValkeyConnection?
    }

    private let client: ValkeyClient
    private let running: Task<Void, Never>
    private let database: Int
    /// The connections that said yes to SELECT. A `ValkeyConnection` has one
    /// socket for all its life, and nothing sends SELECT on it later, so what
    /// one said once stays true. One opened after a loss is another object.
    private let confirmed = Mutex<[Known]>([])

    private init(client: ValkeyClient, running: Task<Void, Never>, database: Int) {
        self.client = client
        self.running = running
        self.database = database
    }

    /// - Parameters:
    ///   - single: `configuration` for a connection beside the pool.
    ///   - handshake: Asked when the server ends that one.
    ///   - connectTimeout: How long the server may take for its first answer.
    static func open(
        _ address: ValkeyServerAddress, _ configuration: ValkeyClientConfiguration, single: ValkeyConnectionConfiguration,
        handshake: RedisHandshake? = nil, within connectTimeout: Duration
    ) async throws -> RedisPool {
        let client = ValkeyClient(address, configuration: configuration, logger: Logger(label: "berrydb.redis"))
        let running = Task { await client.run() }
        let pool = RedisPool(client: client, running: running, database: configuration.databaseNumber)
        // The pool retries a failed connection in the background, so on its
        // own this ping fails only once the pool's circuit breaker trips:
        // 60 seconds after the first failure by default in valkey-swift
        // 1.4.0, about 70 seconds in practice. Bounding the first ping
        // reports an unreachable server within `connectTimeout` instead,
        // without shortening the breaker that an open session relies on to
        // ride out a brief outage.
        do {
            try await pool.ping(within: connectTimeout) {
                await Self.refusal(at: address, single, handshake, within: connectTimeout)
            }
            // Says at once when the server refuses the number.
            try await pool.run { _ in }
        } catch {
            pool.stop()
            throw readable(error)
        }
        return pool
    }

    func stop() { running.cancel() }

    /// Lends a connection that is on the database for as long as `action`
    /// takes. When the server refuses the database, `action` does not run and
    /// the server's reason is thrown.
    ///
    /// Database 0 is where the server puts every new connection, and the
    /// client sends no SELECT for it, so there is nothing to ask. A login
    /// without the right to SELECT can use it.
    func run<Value: Sendable>(_ action: @Sendable (Lease) async throws -> Value) async throws -> Value {
        do {
            return try await client.withConnection { connection -> Value in
                let lease = Lease(connection: connection)
                if database != 0, !isConfirmed(connection) {
                    _ = try await lease.send(["SELECT", KeyValueBytes(String(database))])
                    confirm(connection)
                }
                return try await action(lease)
            }
        } catch {
            throw readable(error)
        }
    }

    /// An error is an answer as well.
    func isReachable() async -> Bool {
        do {
            try await ping()
            return true
        } catch {
            return Self.serverError(error) != nil
        }
    }

    /// Not `ping()` or `execute` of the client: both answer a REDIRECT
    /// themselves (valkey-swift 1.4.0, ValkeyClient.swift), and here
    /// `RedisConnection` decides what follows one. Use them once a release
    /// lets the caller decide.
    private func ping() async throws {
        try await client.withConnection { connection in
            _ = try await connection.execute(RedisCommand(["PING"]))
        }
    }

    /// The server's own words, nil for an error of the client.
    private static func serverError(_ error: any Error) -> String? {
        guard let error = error as? ValkeyClientError, error.errorCode == .commandError else { return nil }
        return error.message ?? ""
    }

    /// Waits while the server loads its data or runs a script.
    private func waitForAnswer() async throws {
        while true {
            do {
                return try await ping()
            } catch {
                let reason = Self.serverError(error) ?? ""
                guard reason.hasPrefix("LOADING") || reason.hasPrefix("BUSY") else { throw error }
                try await Task.sleep(for: .milliseconds(500))
            }
        }
    }

    private func isConfirmed(_ connection: ValkeyConnection) -> Bool {
        confirmed.withLock { known in known.contains { $0.connection === connection } }
    }

    private func confirm(_ connection: ValkeyConnection) {
        confirmed.withLock { known in
            known.removeAll { $0.connection == nil }
            known.append(Known(connection: connection))
        }
    }

    // MARK: Opening

    private struct ConnectTimeout: LocalizedError {
        let limit: Duration
        var errorDescription: String? {
            "No response from the Redis server within \(limit.components.seconds) seconds."
        }
    }

    /// Why the server does not let the client sign on, in its own words, or
    /// why there is no TLS with it. Nil when it does, or does not answer.
    private static func refusal(
        at address: ValkeyServerAddress, _ configuration: ValkeyConnectionConfiguration, _ handshake: RedisHandshake?,
        within connectTimeout: Duration
    ) async -> (any Error)? {
        do {
            try await RedisChannel.open(address, configuration, within: connectTimeout).close()
            return nil
        } catch let reason as KeyValueServerError {
            // Servers without HELLO repeat its arguments, and the password is
            // one of them.
            return RedisConnection.isUnknownCommand(reason.message) ? RedisConnection.ServerTooOld() : reason
        } catch KeyValueConnectionError.lost {
            return await handshake?.failure()
        } catch {
            return nil
        }
    }

    /// Stops the client before leaving the task group on a timeout: the group
    /// waits for the ping child, and a lease request that is still queued in
    /// the pool is failed when the client stops.
    ///
    /// The pool tries again when the server refuses to sign it on, as with a
    /// wrong password, and does not say so (valkey-swift 1.4.0, and 1.7.0 in
    /// PoolStateMachine.swift). So a server that has not answered after a
    /// second is asked for its `refusal`. Remove that once a release hands the
    /// server's answer to whoever waits for a connection.
    private func ping(within limit: Duration, orThrow refusal: @escaping @Sendable () async -> (any Error)?) async throws {
        try await withThrowingTaskGroup(of: Void.self) { group in
            group.addTask { try await self.waitForAnswer() }
            group.addTask {
                try await Task.sleep(for: .seconds(1))
                if let reason = await refusal() { throw reason }
                try await Task.sleep(for: limit)
            }
            group.addTask {
                try await Task.sleep(for: limit)
                throw ConnectTimeout(limit: limit)
            }
            do {
                try await group.next()
                group.cancelAll()
            } catch {
                stop()
                group.cancelAll()
                throw error
            }
        }
    }
}

@available(macOS 15, *)
extension RedisPool {
    /// A connection while it is lent to an action. Only `RedisPool` makes one,
    /// so nothing is sent on a connection that `run` has not looked at.
    struct Lease: Sendable {
        private let connection: ValkeyConnection

        fileprivate init(connection: ValkeyConnection) { self.connection = connection }

        /// Throws the server's error in place of a reply.
        func send(_ command: [KeyValueBytes]) async throws -> KeyValueReply {
            do {
                return KeyValueReply(try await connection.execute(RedisCommand(command)))
            } catch {
                throw readable(error)
            }
        }

        /// The replies to `commands`, sent together, in one round trip.
        func results(of commands: [[KeyValueBytes]]) async -> [Result<KeyValueReply, any Error>] {
            let pipeline: [any ValkeyCommand] = commands.map { RedisCommand($0) }
            return await connection.execute(pipeline).map { result in
                result.map { KeyValueReply($0) }.mapError { readable($0) }
            }
        }

        /// As `results`; the first error among them is thrown.
        func send(_ commands: [[KeyValueBytes]]) async throws -> [KeyValueReply] {
            try await results(of: commands).map { try $0.get() }
        }

        /// Runs `commands` between MULTI and EXEC. Nil when a watched key
        /// changed and nothing was done.
        func transaction(_ commands: [[KeyValueBytes]]) async throws -> [KeyValueReply]? {
            let changes: [any ValkeyCommand] = commands.map { RedisCommand($0) }
            do {
                var replies: [KeyValueReply] = []
                for result in try await connection.transaction(changes) { replies.append(KeyValueReply(try result.get())) }
                return replies
            } catch ValkeyTransactionError.transactionAborted {
                return nil
            } catch ValkeyTransactionError.transactionErrors(let queued, let failure) {
                // The refused command says more than EXEC, which only answers
                // that an earlier one failed.
                for case .failure(let refused) in queued { throw readable(refused) }
                throw readable(failure)
            } catch {
                throw readable(error)
            }
        }
    }
}
