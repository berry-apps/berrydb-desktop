import BerryDriverKit
import Testing

@testable import BerryTunnel

/// ssh's standard error as OpenSSH 10.6p1 writes it with `LogLevel ERROR`,
/// recorded against a local sshd.
@Suite("System ssh errors")
struct SystemSSHErrorTests {
    static let presented = "SHA256:jwcUTA9m97/PENHTx2+U3sLGO5dA1wQ6JsadKMFsYz4"
    static let stored = "SHA256:3ElirzsmfOTDvg4Zlnwa5NvYlVCWE6srOd1em9eawXE"

    static let changedKey = """
        @@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@
        @    WARNING: REMOTE HOST IDENTIFICATION HAS CHANGED!     @
        @@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@
        IT IS POSSIBLE THAT SOMEONE IS DOING SOMETHING NASTY!
        Someone could be eavesdropping on you right now (man-in-the-middle attack)!
        It is also possible that a host key has just been changed.
        The fingerprint for the RSA key sent by the remote host is
        \(presented).
        Please contact your system administrator.
        Add correct host key in /tmp/bs-1/known_hosts to get rid of this message.
        Offending ED25519 key in /tmp/bs-1/known_hosts:1
        Host key for hop0 has changed and you have requested strict checking.
        Host key verification failed.

        """

    /// A route of one server, the SSH host.
    private func map(_ stderr: String, status: Int32 = 255 << 8, stored: String? = stored, askpass: String? = nil)
        -> DriverError
    {
        SystemSSHError.driverError(status: status, stderr: stderr, route: [
            SystemSSHError.Server(
                alias: "hop0", host: "bastion.example", port: 2222, username: "berry", label: nil, stored: stored,
                askpassPresented: askpass),
        ])
    }

    @Test func aChangedKeyNamesBothFingerprints() {
        guard case .sshHostKeyChanged(let host, let port, let stored, let presented) = map(Self.changedKey) else {
            Issue.record("got \(map(Self.changedKey))")
            return
        }
        #expect(host == "bastion.example" && port == 2222)
        #expect(stored == Self.stored && presented == Self.presented)
    }

    /// A host pinned by fingerprint: ssh asked, the askpass program
    /// answered with the pin, ssh asked again and was told no. ssh prints
    /// no fingerprint; the askpass program recorded the one it was shown.
    @Test func aRefusedFingerprintPinUsesWhatTheAskpassProgramSaw() {
        guard case .sshHostKeyChanged(_, _, let stored, let presented) = map(
            "Host key verification failed.\n", askpass: Self.presented)
        else {
            Issue.record("not reported as a changed key")
            return
        }
        #expect(stored == Self.stored && presented == Self.presented)
    }

    @Test func aFailedCheckWithoutTwoDifferentFingerprintsIsAConnectionFailure() {
        for error in [
            map("Host key verification failed.\n"),
            map(Self.changedKey, stored: nil),
            map("Host key verification failed.\n", askpass: Self.stored),
        ] {
            guard case .connectionFailed(let message) = error else {
                Issue.record("got \(error)")
                continue
            }
            #expect(message == "SSH: host key verification failed for bastion.example:2222")
        }
    }

    /// Only the line after ssh's own sentence counts: a fingerprint
    /// anywhere else is not taken as the presented key.
    @Test func aFingerprintElsewhereIsNotTakenForThePresentedKey() {
        let stderr = "\(Self.presented)\nThe fingerprint for the RSA key sent by the remote host is\nnot one.\n"
            + "Host key verification failed.\n"
        guard case .connectionFailed = map(stderr) else {
            Issue.record("got \(map(stderr))")
            return
        }
    }

    @Test func otherwiseTheLastLineIsTheReason() {
        #expect(map("berry@127.0.0.1: Permission denied (publickey).\n").detailText
            == "SSH: berry@127.0.0.1: Permission denied (publickey).")
        #expect(map("Error loading key \"(stdin)\": invalid format\nberrydb-ssh-supervisor: ssh-add could not load the key\n",
                    status: 70 << 8).detailText == "SSH: ssh-add could not load the key")
        #expect(map("", status: 255 << 8).detailText == "SSH: ssh exited with status 255")
        #expect(map("", status: 9).detailText == "SSH: ssh exited with signal 9")
    }

    // MARK: Through jump hosts

    private static let route = [
        server(0, host: "edge.example", port: 22, username: "hop", label: "jump host 1 (edge.example:22)"),
        server(1, host: "10.0.0.2", port: 2200, username: "berry", label: "SSH host (10.0.0.2:2200)"),
    ]

    private static func server(
        _ index: Int, host: String, port: Int, username: String, label: String, stored: String? = nil,
        askpass: String? = nil
    ) -> SystemSSHError.Server {
        SystemSSHError.Server(
            alias: "hop\(index)", host: host, port: port, username: username, label: label, stored: stored,
            askpassPresented: askpass)
    }

    private func throughRoute(_ stderr: String, route: [SystemSSHError.Server] = route) -> DriverError {
        SystemSSHError.driverError(status: 255 << 8, stderr: stderr, route: route)
    }

    /// The ssh of the jump host prints the same warning under the jump
    /// host's alias; the alias says which server's key changed.
    @Test(arguments: [0, 1])
    func aChangedKeyIsReportedForTheServerItsWarningNames(index: Int) {
        var route = Self.route
        route[index] = Self.server(
            index, host: route[index].host, port: route[index].port, username: route[index].username,
            label: route[index].label!, stored: Self.stored)
        let stderr = Self.changedKey.replacingOccurrences(of: "Host key for hop0", with: "Host key for hop\(index)")
        let error = throughRoute(stderr, route: route)
        guard case .sshHostKeyChanged(let host, let port, let stored, let presented) = error else {
            Issue.record("got \(error)")
            return
        }
        #expect(host == route[index].host && port == route[index].port)
        #expect(stored == Self.stored && presented == Self.presented)
    }

    @Test func aRefusedFingerprintPinIsFoundByWhatTheAskpassProgramSawForThatServer() {
        let route = [
            Self.server(0, host: "edge.example", port: 22, username: "hop", label: "jump host 1 (edge.example:22)",
                        stored: Self.stored, askpass: Self.stored),
            Self.server(1, host: "10.0.0.2", port: 2200, username: "berry", label: "SSH host (10.0.0.2:2200)",
                        stored: Self.stored, askpass: Self.presented),
        ]
        let error = throughRoute("Host key verification failed.\n", route: route)
        guard case .sshHostKeyChanged(_, let port, _, let presented) = error else {
            Issue.record("not reported as a changed key")
            return
        }
        #expect(port == 2200 && presented == Self.presented)
    }

    @Test func aServerNamedInSSHsLastLineIsNamedInTheError() {
        #expect(throughRoute("berry@10.0.0.2: Permission denied (publickey).\n").detailText
            == "SSH, SSH host (10.0.0.2:2200): berry@10.0.0.2: Permission denied (publickey).")
        #expect(throughRoute("ssh: connect to host edge.example port 22: Connection refused\n").detailText
            == "SSH, jump host 1 (edge.example:22): ssh: connect to host edge.example port 22: Connection refused")
        let unresolved = "ssh: Could not resolve hostname edge.example: nodename nor servname provided\n"
        #expect(throughRoute(unresolved).detailText
            == "SSH, jump host 1 (edge.example:22): ssh: Could not resolve hostname edge.example: "
            + "nodename nor servname provided")
    }

    /// Two servers with the same user and host name, told apart only by
    /// port, which ssh's sign-in error leaves out.
    @Test func aLineThatFitsMoreThanOneServerNamesNone() {
        let route = [
            Self.server(0, host: "10.0.0.2", port: 22, username: "berry", label: "jump host 1 (10.0.0.2:22)"),
            Self.server(1, host: "10.0.0.2", port: 2200, username: "berry", label: "SSH host (10.0.0.2:2200)"),
        ]
        #expect(throughRoute("berry@10.0.0.2: Permission denied (publickey).\n", route: route).detailText
            == "SSH: berry@10.0.0.2: Permission denied (publickey).")
    }

    @Test func aJumpHostThatCouldNotForwardIsNamedWhenItIsTheOnlyOne() {
        #expect(throughRoute("stdio forwarding failed\n").detailText
            == "SSH, jump host 1 (edge.example:22): could not open a connection to SSH host (10.0.0.2:2200)")
        let longer = [
            Self.route[0],
            Self.server(1, host: "inner", port: 22, username: "hop", label: "jump host 2 (inner:22)"),
            Self.server(2, host: "10.0.0.2", port: 2200, username: "berry", label: "SSH host (10.0.0.2:2200)"),
        ]
        #expect(throughRoute("stdio forwarding failed\n", route: longer).detailText
            == "SSH: a jump host could not open a connection to the next server")
    }

    @Test func thePresentedFingerprintIsReadFromTheWarning() {
        #expect(SystemSSHError.presentedFingerprint(in: Self.changedKey) == Self.presented)
        #expect(SystemSSHError.presentedFingerprint(in: "Host key verification failed.\n") == nil)
    }
}

private extension DriverError {
    var detailText: String? {
        if case .connectionFailed(let message) = self { return message }
        return nil
    }
}
