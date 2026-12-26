import BerryDriverKit
import BerryDriverTestKit
import Foundation
import NIOConcurrencyHelpers
import NIOCore
import NIOPosix
import NIOSSH
import Testing

@testable import BerryTunnel

/// Connections opened through the in-process engine while the SSH
/// connection holds more bytes of an upload than it can send. A child
/// channel swift-nio-ssh creates at such a moment never becomes writable
/// (`SwiftNIOSSHBehaviourTests`), so `GlueHandler` would never read the
/// local connection, and nothing the client sends would reach the target.
///
/// The server stops reading, so an upload of the window its channel has
/// stays in the client: the sockets between the two take less than a
/// quarter of it (1.8 MB at most in measurements on macOS 27.3).
@Suite("A connection opened during an upload through the tunnel", .timeLimit(.minutes(3)))
struct SSHChannelOpenDuringUploadTests {
    /// The window `LoopbackSSHServer` gives a channel, 64 packets of 128 KiB
    /// (`Constants.channelWindowSizePacketMultiple` of swift-nio-ssh).
    static let uploadBytes = 8 << 20
    static let text = "from the second connection"

    @Test func itsBytesReachTheTargetOnceTheServerReadsAgain() async throws {
        let server = try await LoopbackSSHServer.start()
        defer { Task { await server.close() } }
        let (tunnel, channels) = try await openTunnel(to: server)
        let (upload, connection) = try await firstClient(of: tunnel, channels)

        await server.stopResponding()
        let uploaded = upload.write([UInt8](repeating: 0x30, count: Self.uploadBytes))
        try await waitUntil { try await isFull(connection) }
        try #require(try await isFull(connection))

        let second = try LocalClient(port: tunnel.localPort)
        try await second.write(Array(Self.text.utf8)).get()
        try second.shutDownWriting()
        try await waitUntil { try await waitingOpens(on: connection) == 1 }
        #expect(try await waitingOpens(on: connection) == 1)
        #expect(channels.all.count == 1)

        await server.resumeResponding()
        try await uploaded.get()
        try await waitUntil { server.receivedBytes == Self.uploadBytes + Self.text.utf8.count }
        #expect(server.receivedBytes == Self.uploadBytes + Self.text.utf8.count)
        #expect(server.received(Self.text))
        #expect(channels.all.map(\.openedWhileWritable) == [true, true])
        #expect(try await waitingOpens(on: connection) == 0)
        await tunnel.close()
    }

    /// An upload whose client always has more to send, to a server that
    /// takes it slower than it comes, keeps the connection full for as long
    /// as it runs. The second connection still opens while it runs, and the
    /// upload goes on after that.
    @Test func itOpensWhileTheUploadGoesOn() async throws {
        let server = try await LoopbackSSHServer.start()
        defer { Task { await server.close() } }
        let (tunnel, channels) = try await openTunnel(to: server)
        let (upload, connection) = try await firstClient(of: tunnel, channels)

        await server.stopResponding()
        let endless = upload.writeUntilClosed()
        try await waitUntil { try await isFull(connection) }
        try #require(try await isFull(connection))
        try await server.withSSHHandler { _, connection in
            connection.eventLoop.makeCompletedFuture {
                try connection.pipeline.syncOperations.addHandler(SlowReads(), position: .first)
            }
        }
        await server.resumeResponding()

        let second = try LocalClient(port: tunnel.localPort)
        try await second.write(Array(Self.text.utf8)).get()
        try second.shutDownWriting()
        // The target ended its output first, so the client's end closes the
        // channel once its bytes have gone out.
        try await waitUntil { channels.closed == 1 }
        #expect(server.received(Self.text))
        #expect(channels.all.map(\.openedWhileWritable) == [true, true])
        // More than the sockets between the client and the glue hold, so the
        // glue reads the upload again.
        let written = endless.withLockedValue { $0 }
        try await waitUntil { endless.withLockedValue { $0 } > written + Self.uploadBytes }
        #expect(endless.withLockedValue { $0 } > written + Self.uploadBytes)
        await tunnel.close()
    }

    /// The connection to a server behind a jump host is a channel of the
    /// jump host's connection, which is not writable while its own window is
    /// used up. Two uploads, a window each, use up the one window they share.
    @Test func itsBytesReachTheTargetThroughAJumpHostToo() async throws {
        let inner = try await LoopbackSSHServer.start()
        let edge = try await LoopbackSSHServer.start(routes: ["inner.internal:22": inner.port])
        defer { Task { await edge.close(); await inner.close() } }
        let knownHosts = makeIsolatedKnownHosts()
        let channels = OpenedChannels()
        let tunnel = try await SSHTunnel.open(
            jumps: [hop(port: edge.port, knownHosts: knownHosts)],
            hop: hop(host: "inner.internal", port: 22, knownHosts: knownHosts),
            targetHost: target.host, targetPort: target.port, engine: RecordingEngine(channels: channels))
        let (upload, connection) = try await firstClient(of: tunnel, channels)
        let otherUpload = try LocalClient(port: tunnel.localPort)
        try await waitUntil { channels.all.count == 2 && channels.all[1].channel.isActive }

        await inner.stopResponding()
        let bytes = [UInt8](repeating: 0x30, count: Self.uploadBytes)
        let uploads = [upload.write(bytes), otherUpload.write(bytes)]
        try await waitUntil { try await staysFull(connection) }
        try #require(!connection.isWritable)

        let last = try LocalClient(port: tunnel.localPort)
        try await last.write(Array(Self.text.utf8)).get()
        try last.shutDownWriting()
        try await waitUntil { try await waitingOpens(on: connection) == 1 }
        #expect(try await waitingOpens(on: connection) == 1)

        await inner.resumeResponding()
        for uploaded in uploads { try await uploaded.get() }
        try await waitUntil { inner.receivedBytes == 2 * Self.uploadBytes + Self.text.utf8.count }
        #expect(inner.receivedBytes == 2 * Self.uploadBytes + Self.text.utf8.count)
        #expect(channels.all.map(\.openedWhileWritable) == [true, true, true])
        await tunnel.close()
    }

    @Test func itIsClosedWhenTheSSHConnectionEndsFirst() async throws {
        let server = try await LoopbackSSHServer.start()
        let (tunnel, channels) = try await openTunnel(to: server)
        let (upload, connection) = try await firstClient(of: tunnel, channels)
        await server.stopResponding()
        _ = upload.write([UInt8](repeating: 0x30, count: Self.uploadBytes))
        try await waitUntil { try await isFull(connection) }
        try #require(try await isFull(connection))
        let second = try LocalClient(port: tunnel.localPort)
        try await waitUntil { try await waitingOpens(on: connection) == 1 }
        #expect(try await waitingOpens(on: connection) == 1)

        // The tunnel signs in again by itself, and a try that failed replaces
        // the reason, so the status is read from the stream of all of them.
        let statuses = tunnel.statuses()
        await server.close()
        try await second.end().get()
        #expect(channels.all.count == 1)
        let dropped = await statuses.first { !$0.isConnected }
        #expect(dropped?.problem == .ended(.connectionClosed))
        await tunnel.close()
    }

    /// The channel opens all the same once it can, passes on what is left to
    /// pass on, and closes; the tunnel goes on for others.
    @Test func aClientThatLeavesMeanwhileKeepsNothingOpen() async throws {
        let server = try await LoopbackSSHServer.start()
        defer { Task { await server.close() } }
        let (tunnel, channels) = try await openTunnel(to: server)
        let (upload, connection) = try await firstClient(of: tunnel, channels)
        await server.stopResponding()
        let uploaded = upload.write([UInt8](repeating: 0x30, count: Self.uploadBytes))
        try await waitUntil { try await isFull(connection) }
        try #require(try await isFull(connection))
        let second = try LocalClient(port: tunnel.localPort)
        try await waitUntil { try await waitingOpens(on: connection) == 1 }
        #expect(try await waitingOpens(on: connection) == 1)
        second.leave()

        await server.resumeResponding()
        try await uploaded.get()
        try await waitUntil { channels.closed == 1 }
        #expect(channels.closed == 1)
        #expect(channels.all.count == 2)
        #expect(tunnel.transport.isConnected)

        let third = try LocalClient(port: tunnel.localPort)
        try await third.write(Array(Self.text.utf8)).get()
        try await waitUntil { server.receivedBytes == Self.uploadBytes + Self.text.utf8.count }
        #expect(server.received(Self.text))
        await tunnel.close()
    }

    /// A key exchange holds back the CHANNEL_OPEN, not the creation of the
    /// channel, and what an upload writes meanwhile waits in
    /// `NIOSSHHandler` with it. The channel is therefore created writable,
    /// and stays so when the end of the key exchange sends all of it at once.
    @Test func aChannelOpenedDuringAKeyExchangeIsWritableAfterIt() async throws {
        let server = try await LoopbackSSHServer.start()
        defer { Task { await server.close() } }
        let transport = try await AgreeingEngine(NIOSSHEngine()).connect(to: hop(port: server.port), forwardingTo: target)
        let channels = OpenedChannels()
        try await transport.openChannel(to: target) { channel in
            channels.record(channel)
            return channel.eventLoop.makeSucceededVoidFuture()
        }
        let uploading = try #require(channels.all.first).channel

        let exchange = try await server.startKeyExchangeHoldingTheReply()
        try await exchange.clientAnswered.get()
        // The client's KEXINIT has left it, so its writes are held back now.
        uploading.writeAndFlush(ByteBuffer(repeating: 0x30, count: Self.uploadBytes), promise: nil)
        let opening = Task {
            try await transport.openChannel(to: target) { channel in
                channels.record(channel)
                return channel.eventLoop.makeSucceededVoidFuture()
            }
        }
        try await waitUntil { channels.all.count == 2 }
        let second = try #require(channels.all.dropFirst().first)
        #expect(second.openedWhileWritable)
        #expect(!second.channel.isActive)

        try await exchange.release()
        try await opening.value
        #expect(second.channel.isWritable)
        try await second.channel.writeAndFlush(ByteBuffer(string: Self.text)).get()
        try await waitUntil { server.receivedBytes == Self.uploadBytes + Self.text.utf8.count }
        #expect(server.received(Self.text))
        await transport.close()
    }

    private func openTunnel(to server: LoopbackSSHServer) async throws -> (SSHTunnel, OpenedChannels) {
        let channels = OpenedChannels()
        let tunnel = try await SSHTunnel.open(
            hop: hop(port: server.port), targetHost: target.host, targetPort: target.port,
            engine: RecordingEngine(channels: channels))
        return (tunnel, channels)
    }

    /// The first client of `tunnel`, once its channel is open, and the SSH
    /// connection the channel runs over.
    private func firstClient(
        of tunnel: SSHTunnel, _ channels: OpenedChannels
    ) async throws -> (LocalClient, Channel) {
        let client = try LocalClient(port: tunnel.localPort)
        try await waitUntil { channels.all.first?.channel.isActive == true }
        return (client, try #require(channels.all.first?.channel.parent))
    }
}

extension LoopbackSSHServer {
    /// A failed expectation prints the values in it, so the tests compare
    /// these instead of the megabytes of an upload.
    fileprivate var receivedBytes: Int { receivedData.utf8.count }

    fileprivate func received(_ text: String) -> Bool { receivedData.contains(text) }
}

/// Whether `connection` holds more bytes than the sockets can still take from
/// it, so that it stays full until the server reads again. `isWritable` alone
/// is also false for a moment while an upload that still flows is written.
private func isFull(_ connection: Channel) async throws -> Bool {
    let held = try await connection.getOption(ChannelOptions.bufferedWritableBytes).get()
    return held > SSHChannelOpenDuringUploadTests.uploadBytes / 4 && !connection.isWritable
}

/// Whether `connection`, a channel of a jump host's connection, is without
/// room for two seconds. It has no count of what it holds, and `isWritable` is
/// also false for a moment while the uploads still flow: a connection opened
/// then would not have to wait.
private func staysFull(_ connection: Channel) async throws -> Bool {
    for _ in 0..<100 {
        if connection.isWritable { return false }
        try await Task.sleep(for: .milliseconds(20))
    }
    return !connection.isWritable
}

/// The channels waiting to be opened on `connection`.
private func waitingOpens(on connection: Channel) async throws -> Int {
    try await connection.eventLoop.submit {
        try connection.pipeline.syncOperations.handler(type: SSHChannelOpenGate.self).waitingOpens
    }.get()
}

/// Beneath a server connection's SSH handler: passes on one read of the
/// connection every 5 ms, so the server takes an upload slower than a local
/// client makes it.
private final class SlowReads: ChannelOutboundHandler {
    typealias OutboundIn = Any
    private var readScheduled = false

    func read(context: ChannelHandlerContext) {
        guard !readScheduled else { return }
        readScheduled = true
        context.eventLoop.assumeIsolated().scheduleTask(in: .milliseconds(5)) { [self] in
            readScheduled = false
            context.read()
        }
    }
}

/// The forwarded channels an engine opened, in order, each with whether the
/// SSH connection was writable as the channel was created.
private final class OpenedChannels: Sendable {
    struct Opened: Sendable {
        let channel: Channel
        let openedWhileWritable: Bool
    }

    private let box = NIOLockedValueBox([Opened]())
    private let closedCount = NIOLockedValueBox(0)

    var all: [Opened] { box.withLockedValue { $0 } }

    /// How many of them have closed.
    var closed: Int { closedCount.withLockedValue { $0 } }

    func record(_ channel: Channel) {
        let opened = Opened(channel: channel, openedWhileWritable: channel.parent?.isWritable ?? false)
        box.withLockedValue { $0.append(opened) }
        channel.closeFuture.whenComplete { [closedCount] _ in closedCount.withLockedValue { $0 += 1 } }
    }
}

/// The in-process engine, recording the channels it opens.
private struct RecordingEngine: SSHTransportEngine {
    let channels: OpenedChannels

    func connect(
        through jumps: [SSHHop], to hop: SSHHop, forwardingTo target: SSHForwardTarget
    ) async throws -> any SSHTransport {
        Transport(
            base: try await AgreeingEngine(NIOSSHEngine()).connect(through: jumps, to: hop, forwardingTo: target),
            channels: channels)
    }

    private final class Transport: SSHTransport {
        let base: any SSHTransport
        let channels: OpenedChannels

        init(base: any SSHTransport, channels: OpenedChannels) {
            self.base = base
            self.channels = channels
        }

        func openChannel(
            to target: SSHForwardTarget, initializer: @escaping @Sendable (Channel) -> EventLoopFuture<Void>
        ) async throws {
            let channels = channels
            try await base.openChannel(to: target) { channel in
                channels.record(channel)
                return initializer(channel)
            }
        }

        var isConnected: Bool { base.isConnected }
        var onlyTarget: SSHForwardTarget? { base.onlyTarget }
        func probe() { base.probe() }

        func onDisconnect(_ handler: @escaping @Sendable () -> Void) {
            base.onDisconnect(handler)
        }

        var endReason: SSHTunnelEnd { base.endReason }

        func close() async {
            await base.close()
        }
    }
}

/// A blocking client of the tunnel's port. Its reads and writes run on
/// threads of their own, so one the tunnel does not serve yet blocks no test
/// task, and fail after 60 seconds, so one it never serves ends the test
/// instead of hanging it.
private final class LocalClient: Sendable {
    private let fd: Int32
    private let left = NIOLockedValueBox(false)

    init(port: Int) throws {
        fd = socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { throw DriverError.connectionFailed("socket errno \(errno)") }
        var on: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &on, socklen_t(MemoryLayout<Int32>.size))
        var timeout = timeval(tv_sec: 60, tv_usec: 0)
        setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))
        setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))
        var address = sockaddr_in()
        address.sin_family = sa_family_t(AF_INET)
        address.sin_port = in_port_t(UInt16(port)).bigEndian
        address.sin_addr.s_addr = inet_addr("127.0.0.1")
        let connected = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                connect(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard connected == 0 else {
            close(fd)
            throw DriverError.connectionFailed("connect errno \(errno)")
        }
    }

    deinit {
        leave()
    }

    /// Closes the connection.
    func leave() {
        left.withLockedValue { left in
            if !left { close(fd) }
            left = true
        }
    }

    func write(_ bytes: [UInt8]) -> EventLoopFuture<Void> {
        let done = MultiThreadedEventLoopGroup.singleton.next().makePromise(of: Void.self)
        Thread.detachNewThread { [self] in
            done.completeWith(Result { try writeAll(bytes) })
        }
        return done.futureResult
    }

    /// Writes until the tunnel closes the connection, and returns the count
    /// of the bytes written so far.
    func writeUntilClosed() -> NIOLockedValueBox<Int> {
        let written = NIOLockedValueBox(0)
        Thread.detachNewThread { [self] in
            let chunk = [UInt8](repeating: 0x30, count: 64 << 10)
            while (try? writeAll(chunk)) != nil {
                written.withLockedValue { $0 += chunk.count }
            }
        }
        return written
    }

    private func writeAll(_ bytes: [UInt8]) throws {
        var sent = 0
        while sent < bytes.count {
            let count = bytes[sent...].withUnsafeBytes { Darwin.write(fd, $0.baseAddress, $0.count) }
            guard count > 0 else {
                throw DriverError.connectionFailed("write errno \(errno) after \(sent) bytes")
            }
            sent += count
        }
    }

    /// Completes once the tunnel has closed the connection, with an end of
    /// input or a reset.
    func end() -> EventLoopFuture<Void> {
        let done = MultiThreadedEventLoopGroup.singleton.next().makePromise(of: Void.self)
        Thread.detachNewThread { [self] in
            var buffer = [UInt8](repeating: 0, count: 1024)
            var count = 0
            repeat { count = Darwin.read(fd, &buffer, buffer.count) } while count > 0
            if count < 0, errno == EAGAIN {
                done.fail(DriverError.connectionFailed("the tunnel kept the connection open"))
            } else {
                done.succeed(())
            }
        }
        return done.futureResult
    }

    func shutDownWriting() throws {
        guard shutdown(fd, SHUT_WR) == 0 else {
            throw DriverError.connectionFailed("shutdown errno \(errno)")
        }
    }
}

private let target = SSHForwardTarget(host: "db.internal", port: 5432)

private func hop(
    host: String = "127.0.0.1", port: Int, knownHosts: KnownHostsStore = makeIsolatedKnownHosts()
) -> SSHHop {
    SSHHop(
        host: host, port: port, username: LoopbackSSHServer.username,
        credential: .password(LoopbackSSHServer.password), knownHosts: knownHosts)
}

/// Polls `condition` until it holds or `timeout` has passed. The timeout
/// only ends a wait that would otherwise never end: on a 3-vCPU CI runner,
/// with the whole suite in one process, the work a condition waits for can
/// itself wait 40 s or more for a thread of the cooperative pool.
private func waitUntil(timeout: Duration = .seconds(150), _ condition: () async throws -> Bool) async throws {
    let deadline = ContinuousClock.now + timeout
    while try await !condition(), ContinuousClock.now < deadline {
        try await Task.sleep(for: .milliseconds(20))
    }
}
