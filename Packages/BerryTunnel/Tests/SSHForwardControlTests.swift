import BerryDriverKit
import BerrySSHSupervisorCore
import Darwin
import Foundation
import NIOConcurrencyHelpers
import NIOCore
import Testing

@testable import BerryTunnel

/// What the app answers when ssh asks about a forward, and with which ssh it
/// relies on being asked. The questions are those of OpenSSH 10.6p1.
@Suite("Forwards the app agrees to")
struct SSHForwardControlTests {
    private static let expected = "Open local forward ./f1:-2 -> db.internal:5432 on "

    private func bytes(_ text: String) -> [UInt8] { Array(text.utf8) }

    @Test func theExpectedForwardIsAllowedOnce() throws {
        let approver = try SSHForwardApprover()
        defer { approver.closeSharedEnd() }
        let question = bytes(Self.expected + "bastion.example?")
        #expect(!approver.allows(question))
        approver.expect(Self.expected)
        #expect(approver.allows(question))
        #expect(!approver.allows(question))
        approver.expect(Self.expected)
        #expect(!approver.withdraw())
        #expect(!approver.allows(question))
        approver.expect(Self.expected)
        #expect(approver.allows(question))
        #expect(approver.withdraw())
        #expect(!approver.withdraw())
    }

    /// A process in place of ssh that has the forward of its first target and
    /// a control socket nobody can use, `isTaken` by a program that is not
    /// ssh or missing.
    private struct Stand {
        let script: SupervisorProcessTests.Script
        let transport: SystemSSHTransport
        let first = SSHForwardTarget(host: "one.internal", port: 1)
        let second = SSHForwardTarget(host: "two.internal", port: 2)
        private let listeners: [Int32]

        init(isTaken: Bool, answerLimit: Duration = .seconds(60)) throws {
            script = try SupervisorProcessTests.Script("exec /bin/cat >/dev/null")
            let files = SystemSSHFiles(directory: script.directory.path)
            let paths = [files.forwardSocket] + (isTaken ? [files.controlSocket] : [])
            listeners = try paths.map(Self.listen)
            let process = try script.start()
            let approver = try SSHForwardApprover()
            approver.closeSharedEnd()
            let ssh = try SSHAgentPeerCheck(requirement: SSHAgentPeerCheck.systemSSH)
            let peerCheck = ssh.admitting(processGroup: process.pid)
            let control = SSHForwardControl(
                socketPath: files.controlSocket, peerCheck: peerCheck, approver: approver)
            transport = SystemSSHTransport(
                process: process, peerCheck: peerCheck, target: first, files: files,
                control: control, answerLimit: answerLimit)
        }

        private static func listen(at path: String) throws -> Int32 {
            let listener = socket(AF_UNIX, SOCK_STREAM, 0)
            var address = sockaddr_un()
            address.sun_family = sa_family_t(AF_UNIX)
            withUnsafeMutableBytes(of: &address.sun_path) { $0.copyBytes(from: Array(path.utf8)) }
            let bound = withUnsafePointer(to: &address) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    bind(listener, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
                }
            }
            try #require(bound == 0 && Darwin.listen(listener, 8) == 0)
            return listener
        }

        func close() async {
            await transport.close()
            for listener in listeners { Darwin.close(listener) }
        }
    }

    /// Until the server must have answered or ssh has ended, a database that
    /// is not open yet does not wait on the connection. The open one stays.
    @Test(arguments: [(Duration.seconds(3600), true), (.zero, false)])
    func afterAWakeNoTargetIsAddedForAWhile(answerLimit: Duration, isRefused: Bool) async throws {
        let stand = try Stand(isTaken: false, answerLimit: answerLimit)
        stand.transport.probe()
        do {
            try await stand.transport.prepare(for: stand.second)
            Issue.record("added without a control socket")
        } catch {
            #expect("\(error)".contains("since the wake") == isRefused)
        }
        try await stand.transport.prepare(for: stand.first)
        #expect(stand.transport.isConnected)
        await stand.close()
    }

    @Test func theStandardKeepalivesFindADeadServerWithinAMinute() {
        #expect(SSHKeepAlive.standard.answerLimit == .seconds(60))
    }

    /// ssh shows 200 bytes of a name, so one of 200 can be the beginning of
    /// another.
    @Test(arguments: [(199, false), (200, true), (201, true)])
    func aNameThatSSHMightCutIsNotAskedFor(length: Int, isRefused: Bool) async throws {
        let stand = try Stand(isTaken: false)
        let long = SSHForwardTarget(host: String(repeating: "h", count: length), port: 5432)
        do {
            try await stand.transport.prepare(for: long)
            Issue.record("added without a control socket")
        } catch {
            #expect("\(error)".contains("is too long for a shared connection") == isRefused)
        }
        #expect(stand.transport.isConnected)
        await stand.close()
    }

    /// The database that is open stays so when another one cannot be opened,
    /// because ssh's control socket is gone or somebody else listens there.
    @Test(arguments: [false, true])
    func aTargetThatCannotBeAddedLeavesTheFirstAlone(isTaken: Bool) async throws {
        let stand = try Stand(isTaken: isTaken)
        for _ in 0..<2 {
            await #expect(throws: DriverError.self) { try await stand.transport.prepare(for: stand.second) }
        }
        let first = stand.first
        await stand.transport.closeWays { $0 == first }
        #expect(stand.transport.isConnected)
        try await stand.transport.prepare(for: stand.first)
        #expect(stand.transport.isConnected)
        await stand.close()
    }

    /// The socket of the forward is this test's here, as if another program
    /// had put one in the place of ssh's.
    @Test func nothingIsSentToASocketThatIsNotSSHs() async throws {
        let stand = try Stand(isTaken: false)
        let started = NIOLockedValueBox(false)
        do {
            try await stand.transport.openChannel(to: stand.first) { channel in
                started.withLockedValue { $0 = true }
                return channel.eventLoop.makeSucceededVoidFuture()
            }
            Issue.record("connected to a socket that is not ssh's")
        } catch {
            #expect("\(error)".contains("another program answers in place of ssh"))
        }
        #expect(!started.withLockedValue { $0 })
        await stand.close()
    }

    @Test func aConnectionAfterSSHHasEndedSaysSo() async throws {
        let stand = try Stand(isTaken: false)
        await stand.close()
        do {
            try await stand.transport.openChannel(to: stand.first) { $0.eventLoop.makeSucceededVoidFuture() }
            Issue.record("connected without ssh")
        } catch {
            #expect("\(error)".contains("the connection to the server has ended"))
        }
    }

    /// The last two name a longer host, which begins like the expected one.
    private static let others: [String] = [
        "Open local forward ./f1:-2 -> db.internal:5433 on bastion?",
        "Open local forward ./f2:-2 -> db.internal:5432 on bastion?",
        "Open local forward 127.0.0.1:9 -> db.internal:5432 on bastion?",
        "Open remote forward ./f1:-2 -> db.internal:5432 on bastion?",
        "Allow multiplex proxy connection?", "", expected, "\(expected)?",
        "\(expected)x:22 on bastion?", "\(expected)bastion? x:22 on bastion?",
    ]

    @Test(arguments: SSHForwardControlTests.others)
    func anyOtherQuestionIsRefusedAndTheExpectedOneStillAllowed(question: String) throws {
        let approver = try SSHForwardApprover()
        defer { approver.closeSharedEnd() }
        approver.expect(Self.expected)
        #expect(!approver.allows(bytes(question)))
        #expect(approver.allows(bytes(Self.expected + "bastion?")))
    }

    @Test func theAnswerCarriesTheNumberOfTheQuestion() throws {
        let approver = try SSHForwardApprover()
        defer { approver.closeSharedEnd() }
        var limit = timeval(tv_sec: 10, tv_usec: 0)
        setsockopt(
            approver.sharedEnd, SOL_SOCKET, SO_RCVTIMEO, &limit, socklen_t(MemoryLayout<timeval>.size))
        let question = bytes(Self.expected + "bastion?")
        approver.expect(Self.expected)
        for (first, isAllowed) in [(UInt8(1), UInt8(1)), (9, 0)] {
            let number = Array(first..<first + 8)
            let sent = SSHWire.string(number + question)
            #expect(write(approver.sharedEnd, sent, sent.count) == sent.count)
            var reply = [UInt8](repeating: 2, count: Askpass.answerLength)
            #expect(recv(approver.sharedEnd, &reply, reply.count, MSG_WAITALL) == reply.count)
            #expect(reply == number + [isAllowed])
        }
    }

    @Test(arguments: [
        ("OpenSSH_10.6p1, LibreSSL 3.3.6", true), ("OpenSSH_10.3p1, LibreSSL 3.3.6", true),
        ("OpenSSH_10.2p1, LibreSSL 3.3.6", false), ("OpenSSH_9.8p1, LibreSSL 3.3.6", false),
        ("OpenSSH_10.30p1", false), ("OpenSSH_10.7p1", false), ("OpenSSH_11.0p1", false),
        ("OpenSSH_10", false), ("ssh 10.6", false), ("", false),
    ])
    func onlyAReleaseThatAsksAboutEverythingIsShared(version: String, isShared: Bool) {
        #expect(SSHForwardControl.asksAboutEverything(version: version) == isShared)
    }
}
