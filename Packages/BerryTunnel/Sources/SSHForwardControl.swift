import BerryDriverKit
import BerrySSHSupervisorCore
import Darwin
import Foundation
import NIOConcurrencyHelpers

/// Has the ssh the app runs open a forward to one more target, and close it
/// again, over the connection it has signed in to: `ControlMaster ask` in
/// ssh_config(5), with the messages of version 4 in PROTOCOL.mux of OpenSSH
/// (https://github.com/openssh/openssh-portable/blob/master/PROTOCOL.mux).
///
/// Any process of this user can connect to ssh's control socket. ssh
/// therefore asks before it opens anything for whoever is there: a forward,
/// a session, a proxy to the whole connection. Its askpass program passes the
/// question about a local forward on to `SSHForwardApprover`, over a socket
/// that has no name, and refuses every other. So nothing but the forwards of
/// this object is ever opened.
struct SSHForwardControl: Sendable {
    private enum Message {
        static let hello = 0x0000_0001
        static let version = 4
        static let openForward = 0x1000_0006
        static let closeForward = 0x1000_0007
        static let ok: UInt32 = 0x8000_0001
        static let localForward = 1
        /// In place of a port, says that the address is a socket's path
        /// (`PORT_STREAMLOCAL` in OpenSSH).
        static let socketPort = -2
    }

    /// The releases whose mux.c asks about each request that opens something.
    /// Up to 10.2 it did not ask about a proxy (release-10.3), and a release
    /// is added here once its mux.c was read.
    private static let releasesThatAsk: Set<Substring> = ["10.3", "10.4", "10.5", "10.6"]

    /// Whether the ssh that calls itself `version` (`ssh -V`) is one of them.
    static func asksAboutEverything(version: String) -> Bool {
        let name = "OpenSSH_"
        guard version.hasPrefix(name) else { return false }
        return releasesThatAsk.contains(version.dropFirst(name.count).prefix { $0.isNumber || $0 == "." })
    }

    /// The same for the ssh of this Mac, which is asked once.
    static let isAvailable = asksAboutEverything(version: SSHAlgorithmSupport.version())

    /// ssh shows at most this much of a name in its question
    /// (`format_forward()` in mux.c). A name of this length reads there like a
    /// longer one that begins with it, so only shorter ones are asked for.
    private static let shownNameLength = 200
    /// ssh answers from its main loop without asking the server.
    private static let answerLimit = Duration.seconds(10)

    let socketPath: String
    /// Admits ssh alone: the name can be taken by another process before ssh
    /// makes its socket, which then goes on without one.
    let peerCheck: SSHAgentPeerCheck
    let approver: SSHForwardApprover
    /// One request at a time, since the approver waits for one question.
    private let queue = DispatchQueue(label: "berrydb-ssh-control")

    init(socketPath: String, peerCheck: SSHAgentPeerCheck, approver: SSHForwardApprover) {
        self.socketPath = socketPath
        self.peerCheck = peerCheck
        self.approver = approver
    }

    /// `open` failed, and ssh did not confirm either that the forward the app
    /// had agreed to is closed.
    struct LeftOpen: Error {
        let error: any Error
    }

    /// Has ssh listen on `socket`, a path relative to its working folder, for
    /// connections to `target`. ssh listens when this returns, and does not
    /// when it throws anything but `LeftOpen`.
    func open(_ socket: String, to target: SSHForwardTarget) async throws {
        _ = try SystemSSHConfig.forwardTarget(target)
        guard target.host.utf8.count < Self.shownNameLength else {
            throw DriverError.connectionFailed("SSH: the name \(target.host) is too long for a shared connection")
        }
        let question = "\(Askpass.forwardQuestion)\(socket):\(Message.socketPort) -> \(target.host):\(target.port) on "
        let (reply, wasAllowed) = await onQueue { () -> (Result<[UInt8], any Error>, Bool) in
            let reply = Result { try answer(to: Message.openForward, socket, target, asking: question) }
            return (reply, approver.withdraw())
        }
        do {
            try Self.check(reply, target)
        } catch {
            // Without the app's yes there is nothing to close, and what kept
            // this request from ssh would keep the next one from it too.
            if wasAllowed, await !close(socket, to: target) { throw LeftOpen(error: error) }
            throw error
        }
    }

    private static func check(_ reply: Result<[UInt8], any Error>, _ target: SSHForwardTarget) throws {
        let bytes: [UInt8]
        do {
            bytes = try reply.get()
        } catch let error as DriverError {
            throw error
        } catch {
            throw DriverError.connectionFailed("SSH: ssh did not answer when asked to forward to another database")
        }
        var reader = AgentReader(bytes)
        guard reader.uint32() == Message.ok else {
            _ = reader.uint32()
            throw DriverError.connectionFailed(
                "SSH: ssh could not forward to \(target.host):\(target.port): \(reader.name() ?? "no reason given")")
        }
    }

    /// Has ssh stop listening on `socket`. False when ssh did not answer. Its
    /// answer that it knows no such forward is as good as any.
    func close(_ socket: String, to target: SSHForwardTarget) async -> Bool {
        await onQueue { (try? answer(to: Message.closeForward, socket, target)) != nil }
    }

    private func onQueue<Value: Sendable>(_ work: @escaping @Sendable () -> Value) async -> Value {
        await withCheckedContinuation { (continuation: CheckedContinuation<Value, Never>) in
            queue.async { continuation.resume(returning: work()) }
        }
    }

    /// What ssh answers to `message`. The app agrees to `question` from the
    /// moment the message is sent.
    private func answer(
        to message: Int, _ socket: String, _ target: SSHForwardTarget, asking question: String? = nil
    ) throws -> [UInt8] {
        let descriptor = try SSHUserAgent.connection(to: socketPath)
        defer { Darwin.close(descriptor) }
        try peerCheck.requireSSH(at: descriptor)
        var frames = SSHAgentFrames()
        // ssh adds names of extensions after its version.
        let hello = SSHWire.uint32(Message.hello) + SSHWire.uint32(Message.version)
        _ = try SSHUserAgent.answer(
            on: descriptor, to: hello, frames: &frames, limit: Self.answerLimit,
            isAnswer: { $0.starts(with: hello) })
        let id = SSHWire.uint32(1)
        var request = SSHWire.uint32(message)
        request += id
        request += SSHWire.uint32(Message.localForward)
        request += SSHWire.string(Array(socket.utf8))
        request += SSHWire.uint32(Message.socketPort)
        request += SSHWire.string(Array(target.host.utf8))
        request += SSHWire.uint32(target.port)
        if let question { approver.expect(question) }
        return try SSHUserAgent.answer(
            on: descriptor, to: request, frames: &frames, limit: Self.answerLimit,
            isAnswer: { $0.dropFirst(4).starts(with: id) })
    }
}

/// Answers for the app when ssh asks whether it may open a forward: yes to
/// the one the app is asking for at the moment, once, and no to any other.
///
/// The question comes over a pair of connected sockets, one end of which ssh
/// was started with, so no other process can answer it or be answered.
final class SSHForwardApprover: Sendable {
    /// The end for ssh, which `closeSharedEnd` closes here once ssh has it.
    let sharedEnd: Int32
    private let state = NIOLockedValueBox<(expected: [UInt8]?, wasAllowed: Bool)>((nil, false))

    init() throws {
        var ends: [Int32] = [-1, -1]
        guard socketpair(AF_UNIX, SOCK_STREAM, 0, &ends) == 0 else {
            throw DriverError.connectionFailed("SSH: socketpair failed: \(String(cString: strerror(errno)))")
        }
        for end in ends { _ = fcntl(end, F_SETFD, FD_CLOEXEC) }
        var on: Int32 = 1
        setsockopt(ends[0], SOL_SOCKET, SO_NOSIGPIPE, &on, socklen_t(MemoryLayout<Int32>.size))
        sharedEnd = ends[1]
        let own = ends[0]
        // A thread of its own: ssh forwards nothing while it waits for the
        // answer. It ends with the last process that holds the other end.
        let thread = Thread { [self] in
            serve(own)
            Darwin.close(own)
        }
        thread.name = "berrydb-ssh-forwards"
        thread.start()
    }

    /// Called once, whether ssh has started or not.
    func closeSharedEnd() { Darwin.close(sharedEnd) }

    /// Allows the next question that begins with `question` and then names
    /// only the server, until `withdraw`.
    func expect(_ question: String) {
        state.withLockedValue { $0 = (Array(question.utf8), false) }
    }

    /// Allows nothing from here on. True when the question had come and was
    /// allowed.
    func withdraw() -> Bool {
        state.withLockedValue { state in
            defer { state = (nil, false) }
            return state.wasAllowed
        }
    }

    /// Whether `question` is the expected one. What follows its beginning is
    /// the server's name and a question mark. With a space in it, it is the
    /// rest of a longer target's name.
    func allows(_ question: [UInt8]) -> Bool {
        state.withLockedValue { state in
            guard let start = state.expected, question.starts(with: start) else { return false }
            let server = question.dropFirst(start.count)
            guard server.count > 1, server.last == UInt8(ascii: "?"), !server.contains(UInt8(ascii: " ")) else {
                return false
            }
            state = (nil, true)
            return true
        }
    }

    private func serve(_ descriptor: Int32) {
        var frames = SSHAgentFrames()
        var buffer = [UInt8](repeating: 0, count: 4096)
        while true {
            let count = Darwin.read(descriptor, &buffer, buffer.count)
            if count < 0, errno == EINTR { continue }
            guard count > 0 else { return }
            frames.append(Array(buffer[0..<count]))
            do {
                while let message = try frames.next() {
                    let number = message.prefix(Askpass.questionNumberLength)
                    guard number.count == Askpass.questionNumberLength else { return }
                    let isAllowed = allows(Array(message.dropFirst(number.count)))
                    let reply: [UInt8] = Array(number) + [isAllowed ? 1 : 0]
                    guard Darwin.write(descriptor, reply, reply.count) == reply.count else { return }
                }
            } catch {
                return
            }
        }
    }
}
