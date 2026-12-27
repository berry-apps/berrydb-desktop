import BerryDriverKit
import Foundation
import NIOConcurrencyHelpers
import NIOCore
import NIOPosix

/// A Unix domain socket that leads straight to a server, for a connection
/// without SSH whose certificate must name the host the person typed.
///
/// SwiftNIO SSL also takes a certificate that lists the address the client's
/// socket is connected to (`ConnectionConfig.tunnelSocketPath`). A Unix
/// socket has no such address, so only the name counts. The bytes pass
/// through unchanged: TLS is between the driver and the server. Like the
/// socket of a tunnel, it takes connections of this process only.
///
/// There is one for each server, and it stays for as long as the app runs, so
/// that a pool and a reconnect find it. The name is looked up again for every
/// connection.
public final class DirectSocket: Sendable {
    private struct Server: Hashable, Sendable {
        var host: String
        var port: Int
    }

    private struct Failure: Sendable {
        var error: any Error
        var at: ContinuousClock.Instant
    }

    private static let opened = NIOLockedValueBox<[Server: DirectSocket]>([:])

    public let path: String
    private let server: Server
    private let directory: String
    private let listener: any Channel
    /// Why the last connection did not reach the server, nil since one did.
    private let failure: NIOLockedValueBox<Failure?>

    private init(
        server: Server, path: String, directory: String, listener: any Channel,
        failure: NIOLockedValueBox<Failure?>
    ) {
        self.path = path
        self.server = server
        self.directory = directory
        self.listener = listener
        self.failure = failure
    }

    /// The system can remove a file it finds unused in the temporary
    /// directory, and then there is nothing to connect to.
    private var isReachable: Bool { access(path, F_OK) == 0 }

    public static func to(host: String, port: Int) async throws -> DirectSocket {
        let server = Server(host: host, port: port)
        if let socket = opened.withLockedValue({ $0[server] }), socket.isReachable { return socket }
        let made = try await listen(for: server)
        let kept = opened.withLockedValue { sockets -> DirectSocket in
            // Another connection to the same server can have been faster.
            if let other = sockets[server], other.isReachable { return other }
            sockets[server] = made
            return made
        }
        if kept !== made {
            try? await made.listener.close()
            try? FileManager.default.removeItem(atPath: made.directory)
        }
        return kept
    }

    /// The error to show for a driver that began to connect at `start` and
    /// failed with `error`. Where the server was not reached, the driver only
    /// saw its connection end. A failure of an earlier attempt says nothing
    /// about this one, which may have ended before it dialed.
    public func reason(for error: any Error, since start: ContinuousClock.Instant) -> any Error {
        if error is CancellationError { return error }
        guard let failure = failure.withLockedValue({ $0 }), failure.at >= start else { return error }
        return Self.why(failure.error).error(host: server.host, port: server.port)
    }

    /// A name can have several addresses. The answer that says most about the
    /// server counts: a network without IPv6 has no way to one of them, which
    /// is not why the other did not answer.
    static func why(_ error: any Error) -> ServerNotReached {
        if case ChannelError.connectTimeout = error { return .noAnswer }
        guard let error = error as? NIOConnectionError else {
            return (error as? IOError).map { system($0) } ?? .other
        }
        let reasons = error.connectionErrors.map { why($0.error) }
        guard !reasons.isEmpty else { return .unknownName }
        let known: [ServerNotReached] = [.refused, .noAnswer, .noRoute]
        return known.first { reasons.contains($0) } ?? .other
    }

    private static func system(_ error: IOError) -> ServerNotReached {
        switch error.errnoCode {
        case ECONNREFUSED: .refused
        case ETIMEDOUT: .noAnswer
        case ENETUNREACH, EHOSTUNREACH, ENETDOWN, EHOSTDOWN, EADDRNOTAVAIL: .noRoute
        default: .other
        }
    }

    private static func listen(for server: Server) async throws -> DirectSocket {
        _ = removesDirectoriesAtExit
        let directory = try SSHTunnel.makeSocketDirectory(prefix: "bd-")
        let failure = NIOLockedValueBox<Failure?>(nil)
        do {
            let path = SSHTunnel.socketPath(in: directory)
            let (listener, address) = try await SSHTunnelListener.socket(at: path) { local in
                forward(local, to: server, failure: failure)
            }
            return DirectSocket(
                server: server, path: address, directory: directory, listener: listener, failure: failure)
        } catch {
            try? FileManager.default.removeItem(atPath: directory)
            throw DriverError.connectionFailed("The local socket to \(server.host) cannot be opened: \(error)")
        }
    }

    /// The glue is added once the server answers and not in an initializer:
    /// `connect(host:port:)` runs that for each address of the name it tries.
    /// The server's channel reads nothing before, so a greeting is not lost.
    private static func forward(
        _ local: any Channel, to server: Server, failure: NIOLockedValueBox<Failure?>
    ) -> EventLoopFuture<Void> {
        let (localGlue, remoteGlue) = GlueHandler.matchedPair()
        localGlue.label = "local"
        remoteGlue.label = "direct"
        do {
            try local.pipeline.syncOperations.addHandler(localGlue)
        } catch {
            return local.eventLoop.makeFailedFuture(error)
        }
        let connected: EventLoopFuture<any Channel> = ClientBootstrap(group: local.eventLoop)
            .channelOption(ChannelOptions.allowRemoteHalfClosure, value: true)
            .channelOption(ChannelOptions.autoRead, value: false)
            .connect(host: server.host, port: server.port)
        connected.flatMap { remote -> EventLoopFuture<Void> in
            remote.pipeline.addHandler(remoteGlue).map {
                // Fails only on a channel the glue has closed meanwhile.
                _ = remote.setOption(ChannelOptions.autoRead, value: true)
            }
        }.whenComplete { result in
            switch result {
            case .success:
                failure.withLockedValue { $0 = nil }
            case .failure(let error):
                // Before the close, which is all the driver sees.
                failure.withLockedValue { $0 = Failure(error: error, at: .now) }
                local.close(promise: nil)
            }
        }
        return local.eventLoop.makeSucceededVoidFuture()
    }

    private static let removesDirectoriesAtExit: Bool = atexit {
        DirectSocket.removeDirectories()
    } == 0

    private static func removeDirectories() {
        let directories = opened.withLockedValue { $0.values.map(\.directory) }
        for directory in directories { try? FileManager.default.removeItem(atPath: directory) }
    }
}
