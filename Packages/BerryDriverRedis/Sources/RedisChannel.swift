import BerryKeyValueKit
import Foundation
import Logging
import NIOSSL
import Valkey

/// A connection of its own beside the pool of `RedisConnection`.
///
/// valkey-swift 1.4.0 lends a connection only for the length of a closure, so
/// a task stays in that closure until `close`.
@available(macOS 15, *)
final class RedisChannel: KeyValueChannel {
    private let connection: ValkeyConnection
    private let end: AsyncStream<Void>.Continuation
    private let throughTunnel: Bool

    private init(connection: ValkeyConnection, end: AsyncStream<Void>.Continuation, throughTunnel: Bool) {
        self.connection = connection
        self.end = end
        self.throughTunnel = throughTunnel
    }

    deinit { close() }

    static func open(
        _ address: ValkeyServerAddress, _ configuration: ValkeyConnectionConfiguration, within limit: Duration,
        throughTunnel: Bool = false
    ) async throws -> RedisChannel {
        let (ended, end) = AsyncStream<Void>.makeStream()
        let (opened, open) = AsyncThrowingStream<ValkeyConnection, any Error>.makeStream()
        let holding = Task {
            do {
                try await ValkeyConnection.withConnection(
                    address: address, configuration: configuration, logger: Logger(label: "berrydb.redis")
                ) { connection in
                    open.yield(connection)
                    open.finish()
                    for await _ in ended {}
                }
            } catch {
                open.finish(throwing: readable(error))
            }
        }
        let timeout = Task {
            try await Task.sleep(for: limit)
            holding.cancel()
            open.finish(throwing: KeyValueConnectionError.noAnswer)
        }
        defer { timeout.cancel() }
        do {
            var connections = opened.makeAsyncIterator()
            guard let connection = try await connections.next() else { throw CancellationError() }
            let channel = RedisChannel(connection: connection, end: end, throughTunnel: throughTunnel)
            // The client ignores a refused number and stays on database 0
            // (valkey-swift 1.4.0 and 1.7.0, ValkeyChannelHandler.swift).
            // Remove this once a release fails the connection instead.
            if configuration.databaseNumber != 0 {
                let reply = try await channel.send(["SELECT", KeyValueBytes(String(configuration.databaseNumber))], waits: false)
                if case .error(let message) = reply { throw KeyValueServerError(message: message) }
            }
            return channel
        } catch {
            end.finish()
            holding.cancel()
            throw error
        }
    }

    func send(_ arguments: [KeyValueBytes], waits: Bool) async throws -> KeyValueReply {
        let reply = try await answer(to: arguments, waits: waits)
        guard case .error(let message) = reply, RedisPrimary.isReplicaRefusal(message) else { return reply }
        // A transaction is lost with a refused command, so one more question
        // changes nothing for it.
        let role = try? await answer(to: ["ROLE"], waits: false)
        return .error(RedisPrimary.text(for: message, role: role, throughTunnel: throughTunnel))
    }

    private func answer(to arguments: [KeyValueBytes], waits: Bool) async throws -> KeyValueReply {
        do {
            return KeyValueReply(try await connection.execute(RedisCommand(arguments, isBlocking: waits)))
        } catch {
            switch readable(error) {
            case let refusal as KeyValueServerError: return .error(refusal.message)
            // The client closes the connection of a command that is cancelled.
            case is CancellationError: throw KeyValueConnectionError.lost
            case let other: throw other
            }
        }
    }

    func close() {
        end.finish()
        connection.close()
    }
}
