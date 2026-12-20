import BerryDriverKit
import BerryDriverTestKit
import Crypto
import Foundation
import Testing

@testable import BerryTunnel

/// Bulk data through a tunnel to `ssh-rekey-echo`, behind the bastion
/// `ssh-rekey` of Tests/docker/compose.yml (`BERRYDB_TEST_SSH_REKEY`), which
/// starts a key exchange after every megabyte either way. Every connection
/// writes random bytes, reads as many back from the echo server, and
/// compares the byte count and SHA-256 of both directions. Each engine runs
/// with an ed25519 key, which both can sign with, and is named explicitly
/// instead of chosen by `SSHTransportPolicy`, so each case runs on the
/// engine it is named after.
///
/// The system ssh echoes every byte. The in-process engine ends its
/// connection at the first key exchange the server starts after the
/// sign-in (`InitialKeyExchangeOnly` says why), so its transfers end early
/// and at once, what came back must be exactly the start of what was sent,
/// and the tunnel ends with `SSHTunnelEnd.serverStartedKeyExchange`.
@Suite(
    "SSH tunnel across key exchanges the server starts", .enabled(if: TestServer.sshRekey != nil),
    .serialized, .timeLimit(.minutes(2)))
struct SSHRekeyDockerTests {
    static let echo = SSHForwardTarget(host: "ssh-rekey-echo", port: 7000)
    /// Two connections at once, so two channels share the SSH connection
    /// while the server rekeys, as they do under a driver's connection pool.
    static let connections = 2
    static let bytesPerConnection = 128 << 20

    enum Engine: String, CaseIterable, CustomStringConvertible {
        case inProcess
        case systemSSH

        var description: String { rawValue }

        func make(log: URL) -> any SSHTransportEngine {
            switch self {
            case .inProcess:
                NIOSSHEngine()
            case .systemSSH:
                SystemSSHEngine(
                    supervisor: SystemSSHEngineTests.supervisor, processLog: SystemSSHProcessLog(fileURL: log),
                    readinessTimeout: .seconds(30))
            }
        }
    }

    @Test(arguments: Engine.allCases)
    func everyByteComesBackInOrder(engine: Engine) async throws {
        let server = TestServer.sshRekey!
        let config = SSHKeyFixtures.config(server, key: .plain("OpenSSHKeys/ed25519/unencrypted"))
        let hop = try await SSHTunnel.hop(for: config, knownHosts: makeIsolatedKnownHosts())
        let log = URL(fileURLWithPath: NSTemporaryDirectory() + "ssh-processes-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: log) }
        let tunnel = try await SSHTunnel.open(
            hop: hop, targetHost: Self.echo.host, targetPort: Self.echo.port, engine: engine.make(log: log))
        let port = tunnel.localPort

        let started = ContinuousClock.now
        let results = await withTaskGroup(of: EchoTransfer.self) { group in
            for _ in 0..<Self.connections {
                group.addTask { await EchoTransfer.run(to: .port(port), bytes: Self.bytesPerConnection) }
            }
            var results: [EchoTransfer] = []
            for await result in group { results.append(result) }
            return results
        }
        let elapsed = ContinuousClock.now - started
        let stillConnected = tunnel.transport.isConnected
        let end = engine == .inProcess ? await tunnel.waitForEnd() : tunnel.end
        await tunnel.close()

        print("SSHRekeyDockerTests \(engine): \(results.count) x \(Self.bytesPerConnection) bytes each way in \(elapsed)")
        for result in results {
            print("SSHRekeyDockerTests \(engine): \(result)")
            #expect(result.firstDifference == nil, "\(engine): \(result)")
            switch engine {
            case .systemSSH:
                #expect(result.failure == nil, "\(engine): \(result)")
                #expect(result.sent == Self.bytesPerConnection, "\(engine): \(result)")
                #expect(result.received == result.sent, "\(engine): \(result)")
                #expect(result.receivedDigest == result.sentDigest, "\(engine): \(result)")
            case .inProcess:
                #expect(result.failure != nil, "\(engine): \(result)")
                #expect(!result.stalled, "\(engine): \(result)")
                #expect(result.received < result.sent, "\(engine): \(result)")
            }
        }
        if engine == .inProcess {
            #expect(elapsed < .seconds(EchoTransfer.stallTimeout))
            #expect(!stillConnected)
            #expect(end == .serverStartedKeyExchange)
        } else {
            #expect(end == nil)
        }
    }

    /// After a key exchange ended an in-process tunnel, opening the same
    /// route again gives a tunnel that works: less than the server's
    /// `RekeyLimit` comes back whole through it.
    @Test func aTunnelOpenedAfterTheEndWorks() async throws {
        let server = TestServer.sshRekey!
        let config = SSHKeyFixtures.config(server, key: .plain("OpenSSHKeys/ed25519/unencrypted"))
        let knownHosts = makeIsolatedKnownHosts()
        let hop = try await SSHTunnel.hop(for: config, knownHosts: knownHosts)
        let ended = try await SSHTunnel.open(
            hop: hop, targetHost: Self.echo.host, targetPort: Self.echo.port, engine: NIOSSHEngine())
        let cut = await EchoTransfer.run(to: .port(ended.localPort), bytes: EchoTransfer.pastRekeyLimit)
        #expect(cut.failure != nil && cut.firstDifference == nil, "\(cut)")
        #expect(await ended.waitForEnd() == .serverStartedKeyExchange)

        let next = try await SSHTunnel.open(
            hop: hop, targetHost: Self.echo.host, targetPort: Self.echo.port, engine: NIOSSHEngine())
        let whole = await EchoTransfer.run(to: .port(next.localPort), bytes: EchoTransfer.underRekeyLimit)
        #expect(next.end == nil)
        await next.close()
        await ended.close()
        #expect(whole.failure == nil, "\(whole)")
        #expect(whole.received == EchoTransfer.underRekeyLimit, "\(whole)")
        #expect(whole.receivedDigest == whole.sentDigest, "\(whole)")
    }
}

/// A route whose SSH host rekeys: `ssh-jump-edge` (`BERRYDB_TEST_SSH_JUMP`),
/// then `ssh-rekey`, which it reaches on `jump-edge-net`, then
/// `ssh-rekey-echo` behind it (Tests/docker/compose.yml). The SSH host is
/// signed in to over a channel of the jump host, so its sign-in runs
/// through `NIOSSHEngine.signIn(through:…)`, which has its own hook telling
/// `InitialKeyExchangeOnly` that the sign-in is over; without it the key
/// exchange would go ahead, and the transfer would stall or come back
/// changed instead of ending the tunnel with that reason.
@Suite(
    "SSH tunnel through a jump host across key exchanges the server starts",
    .enabled(if: TestServer.sshJump != nil && TestServer.sshRekey != nil),
    .serialized, .timeLimit(.minutes(2)))
struct SSHJumpRekeyDockerTests {
    static let rekey = (host: "ssh-rekey", port: 2222)

    @Test func aKeyExchangeOfTheSSHHostEndsTheTunnelAndTheNextOpenWorks() async throws {
        let edge = TestServer.sshJump!
        let key = SSHKeyFixtures.clientPath("OpenSSHKeys/ed25519/unencrypted")
        let config = SSHConfig(
            host: Self.rekey.host, port: Self.rekey.port, username: "berry", privateKeyPath: key,
            jumpHosts: [SSHJumpHost(host: edge.host, port: edge.port, username: edge.username, privateKeyPath: key)])
        let knownHosts = makeIsolatedKnownHosts()
        let jumps = try await SSHTunnel.jumps(for: config, knownHosts: knownHosts, progress: nil)
        let hop = try await SSHTunnel.hop(for: config, knownHosts: knownHosts)
        let echo = SSHRekeyDockerTests.echo

        let ended = try await SSHTunnel.open(
            jumps: jumps, hop: hop, targetHost: echo.host, targetPort: echo.port, engine: NIOSSHEngine())
        let started = ContinuousClock.now
        let cut = await EchoTransfer.run(to: .port(ended.localPort), bytes: EchoTransfer.pastRekeyLimit)
        let end = await ended.waitForEnd()
        let elapsed = ContinuousClock.now - started
        print("SSHJumpRekeyDockerTests: \(cut), ended \(String(describing: end)) after \(elapsed)")
        #expect(end == .serverStartedKeyExchange)
        #expect(cut.failure != nil && !cut.stalled, "\(cut)")
        #expect(cut.firstDifference == nil, "\(cut)")
        #expect(cut.received < cut.sent, "\(cut)")

        let next = try await SSHTunnel.open(
            jumps: jumps, hop: hop, targetHost: echo.host, targetPort: echo.port, engine: NIOSSHEngine())
        let whole = await EchoTransfer.run(to: .port(next.localPort), bytes: EchoTransfer.underRekeyLimit)
        #expect(next.end == nil)
        await next.close()
        await ended.close()
        #expect(whole.failure == nil, "\(whole)")
        #expect(whole.receivedDigest == whole.sentDigest, "\(whole)")
    }
}

extension SSHTunnel {
    /// The tunnel's end, or nil when it has not ended within `limit`.
    func waitForEnd(within limit: Duration = .seconds(5)) async -> SSHTunnelEnd? {
        let deadline = ContinuousClock.now + limit
        while ContinuousClock.now < deadline {
            if let end { return end }
            try? await Task.sleep(for: .milliseconds(20))
        }
        return end
    }
}

/// One connection to the tunnel's local port or socket: a writer thread
/// sends `bytes` bytes while the calling thread reads the echo until as
/// many have come back. Both run on blocking sockets with a 15-second
/// timeout on each read and write, so a transfer that stops moving ends the
/// test with the counts reached instead of hanging.
///
/// With `halfClose`, the writer shuts its writing side down after the last
/// byte, and the reader reads on until the end of input, which the echo
/// server sends once it has echoed everything and read that end. Without
/// it, the writer never ends its output and the reader stops at `bytes`.
///
/// The bytes at each offset are fixed (`EchoPayload`), so the reader finds
/// the first offset where the echo differs. A transfer whose bytes all
/// match up to where it stops lost its tail; one that differs at some
/// offset lost bytes in the middle.
struct EchoTransfer: Sendable, CustomStringConvertible {
    var sent = 0
    var received = 0
    var sentDigest = ""
    var receivedDigest = ""
    /// The first offset at which the echo differs from what was sent.
    var firstDifference: Int?
    var failure: String?
    var stalled = false
    /// The reader saw the end of input.
    var endOfInput = false

    var description: String {
        var text = "sent \(sent) bytes (\(sentDigest.prefix(16))), received \(received) bytes "
            + "(\(receivedDigest.prefix(16)))"
        if endOfInput { text += ", then the end of input" }
        if let firstDifference { text += ", first difference at offset \(firstDifference)" }
        if let failure { text += ", \(failure)" }
        return text
    }

    static let stallTimeout = 15
    /// Well past the `RekeyLimit 1M` of `ssh-rekey`, so the server starts a
    /// key exchange during the transfer.
    static let pastRekeyLimit = 8 << 20
    /// Well under it in each direction, which sshd counts apart, with the
    /// sign-in and the packet overhead added, so the server starts none.
    static let underRekeyLimit = 64 << 10

    enum Endpoint: Sendable, CustomStringConvertible {
        case port(Int)
        case socket(String)

        var description: String {
            switch self {
            case .port(let port): "port \(port)"
            case .socket(let path): "socket \(path)"
            }
        }
    }

    static func run(to endpoint: Endpoint, bytes: Int, halfClose: Bool = false) async -> EchoTransfer {
        await withCheckedContinuation { continuation in
            DispatchQueue.global().async {
                continuation.resume(returning: runBlocking(to: endpoint, bytes: bytes, halfClose: halfClose))
            }
        }
    }

    private final class WriterResult: @unchecked Sendable {
        var sent = 0
        var digest = ""
        var failure: String?
        var stalled = false
    }

    private static func runBlocking(to endpoint: Endpoint, bytes: Int, halfClose: Bool) -> EchoTransfer {
        var transfer = EchoTransfer()
        let family: Int32
        switch endpoint {
        case .port: family = AF_INET
        case .socket: family = AF_UNIX
        }
        let fd = socket(family, SOCK_STREAM, 0)
        guard fd >= 0 else {
            transfer.failure = "socket: errno \(errno)"
            return transfer
        }
        defer { close(fd) }
        var timeout = timeval(tv_sec: stallTimeout, tv_usec: 0)
        setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))
        setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))
        var noSigPipe: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &noSigPipe, socklen_t(MemoryLayout<Int32>.size))
        guard connectSocket(fd, to: endpoint) == 0 else {
            transfer.failure = "connect to \(endpoint): errno \(errno)"
            return transfer
        }

        let payload = EchoPayload()
        let writer = WriterResult()
        let written = DispatchGroup()
        written.enter()
        Thread.detachNewThread {
            defer { written.leave() }
            var hash = SHA256()
            var index = 0
            while writer.sent < bytes {
                let chunk = payload.chunk(index)
                let count = min(chunk.count, bytes - writer.sent)
                hash.update(data: chunk[0..<count])
                var offset = 0
                while offset < count {
                    let result = chunk.withUnsafeBytes { write(fd, $0.baseAddress! + offset, count - offset) }
                    if result > 0 {
                        offset += result
                        writer.sent += result
                    } else if result < 0, errno == EINTR {
                        continue
                    } else {
                        writer.stalled = errno == EAGAIN
                        writer.failure = "write after \(writer.sent) bytes: errno \(errno)"
                        writer.digest = hash.finalize().hex
                        return
                    }
                }
                index += 1
            }
            writer.digest = hash.finalize().hex
            if halfClose, shutdown(fd, SHUT_WR) != 0 {
                writer.failure = "shutdown after \(writer.sent) bytes: errno \(errno)"
            }
        }

        var hash = SHA256()
        var buffer = [UInt8](repeating: 0, count: EchoPayload.chunkSize)
        var readFailure: String?
        var expected = payload.chunk(0)
        var expectedIndex = 0
        while halfClose || transfer.received < bytes {
            // Never past the end of the expected chunk, so each read is
            // compared against one chunk. Bytes past `bytes` are counted only.
            let within = transfer.received % EchoPayload.chunkSize
            let wanted = transfer.received < bytes
                ? min(EchoPayload.chunkSize - within, bytes - transfer.received) : EchoPayload.chunkSize
            let result = buffer.withUnsafeMutableBytes { read(fd, $0.baseAddress!, wanted) }
            if result > 0, transfer.received >= bytes {
                hash.update(data: buffer[0..<result])
                transfer.received += result
            } else if result > 0 {
                hash.update(data: buffer[0..<result])
                let index = transfer.received / EchoPayload.chunkSize
                if index != expectedIndex {
                    expected = payload.chunk(index)
                    expectedIndex = index
                }
                let same = buffer.withUnsafeBytes { got in
                    expected.withUnsafeBytes { memcmp(got.baseAddress!, $0.baseAddress! + within, result) == 0 }
                }
                if !same, transfer.firstDifference == nil,
                    let at = (0..<result).first(where: { buffer[$0] != expected[within + $0] })
                {
                    transfer.firstDifference = transfer.received + at
                }
                transfer.received += result
            } else if result == 0 {
                transfer.endOfInput = true
                if transfer.received < bytes {
                    readFailure = "end of input after \(transfer.received) bytes"
                }
                break
            } else if errno == EINTR {
                continue
            } else {
                transfer.stalled = errno == EAGAIN
                readFailure = "read after \(transfer.received) bytes: errno \(errno)"
                break
            }
        }
        if readFailure != nil {
            // Unblocks a writer waiting on a stalled tunnel.
            shutdown(fd, SHUT_RDWR)
        }
        written.wait()
        transfer.receivedDigest = hash.finalize().hex
        transfer.sent = writer.sent
        transfer.sentDigest = writer.digest
        transfer.stalled = transfer.stalled || writer.stalled
        let failures = [writer.failure, readFailure].compactMap { $0 }
        transfer.failure = failures.isEmpty ? nil : failures.joined(separator: "; ")
        return transfer
    }
}

/// Connects `fd` to the tunnel's local port or socket; returns what
/// connect(2) returns.
private func connectSocket(_ fd: Int32, to endpoint: EchoTransfer.Endpoint) -> Int32 {
    switch endpoint {
    case .port(let port):
        var address = sockaddr_in()
        address.sin_family = sa_family_t(AF_INET)
        address.sin_port = in_port_t(UInt16(port)).bigEndian
        address.sin_addr.s_addr = inet_addr("127.0.0.1")
        return withUnsafePointer(to: &address) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                connect(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
    case .socket(let path):
        var address = sockaddr_un()
        address.sun_family = sa_family_t(AF_UNIX)
        let capacity = MemoryLayout.size(ofValue: address.sun_path)
        guard path.utf8.count < capacity else {
            errno = ENAMETOOLONG
            return -1
        }
        withUnsafeMutableBytes(of: &address.sun_path) { destination in
            destination.copyBytes(from: path.utf8)
        }
        return withUnsafePointer(to: &address) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                connect(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
    }
}

/// The bytes of a transfer, 64 KiB chunks of AES-GCM keystream under a key
/// of its own, the nonce holding the chunk's index: fast to make again at
/// any offset, and no two chunks alike, so bytes that went missing or came
/// twice show up at the first offset they move.
struct EchoPayload: Sendable {
    static let chunkSize = 64 << 10
    private static let zeros = [UInt8](repeating: 0, count: chunkSize)
    private let key = SymmetricKey(size: .bits128)

    func chunk(_ index: Int) -> [UInt8] {
        var nonce = [UInt8](repeating: 0, count: 12)
        withUnsafeBytes(of: UInt64(index).bigEndian) { nonce.replaceSubrange(4..<12, with: $0) }
        let sealed = try! AES.GCM.seal(Self.zeros, using: key, nonce: try! AES.GCM.Nonce(data: nonce))
        return [UInt8](sealed.ciphertext)
    }
}

extension SHA256.Digest {
    fileprivate var hex: String { map { String(format: "%02x", $0) }.joined() }
}
