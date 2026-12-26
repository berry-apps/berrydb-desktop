import BerryDriverKit
import BerryDriverTestKit
import Foundation
import NIOPosix
import Testing

@testable import BerryTunnel

/// Byte-level probe that isolates the tunnel from any driver: sends a
/// Postgres SSLRequest through the forwarded port and expects the 1-byte
/// 'S'/'N' answer. Uses blocking POSIX sockets with SO_RCVTIMEO so a broken
/// tunnel fails fast instead of hanging the suite.
@Suite("SSH tunnel byte probe", .enabled(if: TestServer.ssh != nil))
struct TunnelProbeTests {
    @Test func rawRoundTripThroughTunnel() async throws {
        let server = TestServer.ssh!
        let tunnel = try await SSHTunnel.open(
            SSHConfig(host: server.host, port: server.port,
                      username: server.username, password: server.password, acceptsNewHostKeys: true),
            targetHost: "postgres16",
            targetPort: 5432,
            knownHosts: makeIsolatedKnownHosts()
        )
        defer { Task { await tunnel.close() } }

        let fd = socket(AF_INET, SOCK_STREAM, 0)
        #expect(fd >= 0)
        defer { close(fd) }

        // A tunnel that closed its side fails the write with EPIPE instead
        // of raising SIGPIPE in the test process. Set before connect, since
        // setsockopt(2) refuses it with EINVAL once the connection has
        // been reset (observed on macOS 27.3).
        var on: Int32 = 1
        #expect(setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &on, socklen_t(MemoryLayout<Int32>.size)) == 0)
        var timeout = timeval(tv_sec: 120, tv_usec: 0)
        setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))
        setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))

        var addr = sockaddr_in()
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = in_port_t(UInt16(tunnel.localPort)).bigEndian
        addr.sin_addr.s_addr = inet_addr("127.0.0.1")
        let connected = withUnsafePointer(to: &addr) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                connect(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        #expect(connected == 0, "TCP connect to tunnel local port failed: errno \(errno)")

        // Postgres SSLRequest: length 8, code 80877103.
        let sslRequest: [UInt8] = [0x00, 0x00, 0x00, 0x08, 0x04, 0xD2, 0x16, 0x2F]
        let written = sslRequest.withUnsafeBufferPointer { write(fd, $0.baseAddress, $0.count) }
        #expect(written == 8, "write through tunnel failed: errno \(errno)")

        var answer: UInt8 = 0
        let received = read(fd, &answer, 1)
        #expect(received == 1, "no answer through tunnel (errno \(errno)) — bytes not flowing")
        #expect(answer == UInt8(ascii: "S") || answer == UInt8(ascii: "N"),
                "unexpected SSLRequest answer: \(answer)")
    }
}

/// A tunnel from the `sshd` bastion to its own sshd, so it needs no other
/// server: the greeting comes back through the local port and through the
/// local socket, after keepalives have gone out and been answered.
@Suite("SSH tunnel to the bastion itself", .enabled(if: TestServer.ssh != nil), .timeLimit(.minutes(1)))
struct TunnelToTheBastionTests {
    /// The SSH connection runs on an event loop group of its own. A loop of
    /// the shared singleton group runs every task that is due before it
    /// reads its sockets again (`SelectableEventLoop.runOneLoopTick` in
    /// SwiftNIO 2), so tasks that other tests keep queueing there can run
    /// the keepalive's checks while OpenSSH's replies wait unread. With 20 ms
    /// tasks queued one after another on every shared loop for 2.5 s, the
    /// engine closed this connection in 3 of 3 runs while `maxMissed` was 2;
    /// one 2.5 s task on every loop left it up in 3 of 3.
    @Test func greetingArrivesThroughThePortAndTheSocketAfterKeepalives() async throws {
        let server = TestServer.ssh!
        let config = SSHConfig(host: server.host, port: server.port, username: server.username, password: server.password, acceptsNewHostKeys: true)
        var hop = try await SSHTunnel.hop(for: config, knownHosts: makeIsolatedKnownHosts())
        hop.keepAlive = SSHKeepAlive(interval: .milliseconds(200), maxMissed: 15)
        let group = MultiThreadedEventLoopGroup(numberOfThreads: 1)
        let tunnel: SSHTunnel
        do {
            tunnel = try await SSHTunnel.open(
                hop: hop, targetHost: "127.0.0.1", targetPort: 2222,
                engine: AgreeingEngine(NIOSSHEngine(eventLoopGroup: group)))
        } catch {
            try? await group.shutdownGracefully()
            throw error
        }
        // The group shuts down only after the tunnel has closed its channels.
        defer {
            Task {
                await tunnel.close()
                try? await group.shutdownGracefully()
            }
        }

        // Nothing else uses the connection for 5 s. A server that answers none
        // of the probes has lost it by then, 16 intervals (3.2 s) after the
        // connect. The count is high because a busy machine can hold replies
        // back for longer than two or three intervals.
        try await Task.sleep(for: .seconds(5))
        #expect(tunnel.transport.isConnected)

        let throughPort = try await readGreeting(port: tunnel.localPort)
        #expect(throughPort.hasPrefix("SSH-2.0-OpenSSH_"), "read through the port: \(throughPort)")
        let throughSocket = try readSocketGreeting(atPath: tunnel.localSocketPath)
        #expect(throughSocket.hasPrefix("SSH-2.0-OpenSSH_"), "read through the socket: \(throughSocket)")
        #expect(tunnel.transport.isConnected)
        await tunnel.close()
    }

    /// The first line read from the Unix domain socket at `path`.
    private func readSocketGreeting(atPath path: String) throws -> String {
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        defer { close(fd) }
        var timeout = timeval(tv_sec: 120, tv_usec: 0)
        setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))
        var address = sockaddr_un()
        address.sun_family = sa_family_t(AF_UNIX)
        withUnsafeMutableBytes(of: &address.sun_path) { buffer in
            path.utf8CString.withUnsafeBytes { buffer.copyBytes(from: $0.prefix(buffer.count - 1)) }
        }
        let connected = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                connect(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        guard connected == 0 else { throw DriverError.connectionFailed("connect to the socket: errno \(errno)") }
        var line: [UInt8] = []
        var byte: UInt8 = 0
        while line.count < 255, read(fd, &byte, 1) == 1, byte != UInt8(ascii: "\n") {
            line.append(byte)
        }
        return String(decoding: line, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
    }
}
