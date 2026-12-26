import BerryDriverKit
import BerrySSHSupervisorCore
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
                askpassPresented: askpass.map { Askpass.PresentedKey(type: "ED25519", fingerprint: $0) }),
        ])
    }

    /// Only a server that could not be reached or left early is tried again
    /// without anybody asking. Text a server chose, such as a banner, next
    /// to one of those lines does not make a refusal pass for one.
    @Test func onlyAnUnreachableServerIsWorthAnotherTry() {
        let passing = [
            "ssh: connect to host 127.0.0.1 port 1: Connection refused\n",
            "ssh: Could not resolve hostname db.invalid: nodename nor servname provided, or not known\n",
            "kex_exchange_identification: read: Connection reset by peer\nConnection reset by 127.0.0.1 port 22\n",
        ]
        for stderr in passing { #expect(SystemSSHError.canPass(stderr: stderr), "\(stderr)") }
        let final = [
            "", Self.changedKey, "Host key verification failed.\n",
            "berry@10.0.0.2: Permission denied (publickey).\n",
            "berry@10.0.0.2: Permission denied (publickey).\nConnection closed by UNKNOWN port 65535\n",
        ]
        for stderr in final { #expect(!SystemSSHError.canPass(stderr: stderr), "\(stderr)") }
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
        #expect(map("berrydb-ssh-supervisor: could not bind the agent socket: Address already in use\n",
                    status: 70 << 8).detailText == "SSH: could not bind the agent socket: Address already in use")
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
        askpass: String? = nil, asks: Bool = false, signedIn: Bool = false
    ) -> SystemSSHError.Server {
        SystemSSHError.Server(
            alias: "hop\(index)", host: host, port: port, username: username, label: label, stored: stored,
            askpassPresented: askpass.map { Askpass.PresentedKey(type: "ED25519", fingerprint: $0) },
            asksAboutHostKey: asks, signedIn: signedIn)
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

    /// ssh writes its errors through `strnvis()` (`VIS_SAFE | VIS_OCTAL`
    /// in log.c), so a backslash comes out doubled and each byte outside
    /// printable ASCII as three octal digits. Recorded with OpenSSH 10.6p1
    /// against a local sshd for `User "CORP\\alice dé"`.
    @Test func aServerIsNamedByTheUserNameAsSSHPrintsIt() {
        let route = [
            Self.server(0, host: "edge.example", port: 22, username: "hop", label: "jump host 1 (edge.example:22)"),
            Self.server(
                1, host: "127.0.0.1", port: 22999, username: "CORP\\alice dé", label: "SSH host (127.0.0.1:22999)"),
        ]
        let line = "CORP\\\\alice d\\303\\251@127.0.0.1: Permission denied (publickey)."
        #expect(throughRoute(line + "\n", route: route).detailText == "SSH, SSH host (127.0.0.1:22999): \(line)")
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
    }

    /// Three servers, each either pinned in full (nil) or asked about, with
    /// the fingerprint the askpass program saw when ssh reached it, and
    /// whether its ssh left the mark of having signed in.
    private static func threeServers(
        _ reports: [String??], signedIn: [Bool] = [false, false, false]
    ) -> [SystemSSHError.Server] {
        let labels = ["jump host 1 (edge.example:22)", "jump host 2 (inner:22)", "SSH host (10.0.0.2:2200)"]
        return labels.enumerated().map { index, label in
            server(
                index, host: "h\(index)", port: 22, username: "berry", label: label,
                askpass: reports[index] ?? nil, asks: reports[index] != nil, signedIn: signedIn[index])
        }
    }

    /// The jump host that could not forward is the last server reached:
    /// ssh asked about every server up to it and none after.
    @Test func theJumpHostThatCouldNotForwardIsTheLastServerTheAskpassProgramSaw() {
        let first = "SSH, jump host 1 (edge.example:22): could not open a connection to jump host 2 (inner:22)"
        let second = "SSH, jump host 2 (inner:22): could not open a connection to SSH host (10.0.0.2:2200)"
        let reached: String?? = .some(Self.presented)
        let notReached: String?? = .some(nil)
        let pinned: String?? = nil
        for (reports, expected) in [
            ([reached, notReached, notReached], first),
            ([reached, reached, notReached], second),
            ([pinned, notReached, notReached], first),
            ([pinned, reached, notReached], second),
            ([pinned, reached, pinned], second),
            ([reached, notReached, pinned], first),
        ] {
            #expect(
                throughRoute("stdio forwarding failed\n", route: Self.threeServers(reports)).detailText == expected,
                "reports \(reports)")
        }
    }

    /// The jump host that could not forward is the last one whose ssh
    /// signed in, whether or not ssh asked about its host key.
    @Test func theJumpHostThatCouldNotForwardIsTheLastOneSignedIn() {
        let first = "SSH, jump host 1 (edge.example:22): could not open a connection to jump host 2 (inner:22)"
        let second = "SSH, jump host 2 (inner:22): could not open a connection to SSH host (10.0.0.2:2200)"
        let notReached: String?? = .some(nil)
        let pinned: String?? = nil
        for (reports, signedIn, expected) in [
            ([pinned, pinned, pinned], [true, false, false], first),
            ([pinned, pinned, pinned], [true, true, false], second),
            ([pinned, pinned, notReached], [true, true, false], second),
            ([pinned, notReached, notReached], [true, false, false], first),
        ] {
            #expect(
                throughRoute("stdio forwarding failed\n", route: Self.threeServers(reports, signedIn: signedIn))
                    .detailText == expected,
                "reports \(reports), signed in \(signedIn)")
        }
    }

    /// Without a mark of having signed in, a jump host pinned in full
    /// leaves no trace of whether ssh reached it, so every jump host that
    /// may have failed is listed.
    @Test func jumpHostsThatMayHaveFailedToForwardAreListed() {
        let both = "SSH: one of these jump hosts could not open a connection to the server after it: "
            + "jump host 1 (edge.example:22), jump host 2 (inner:22)"
        let notReached: String?? = .some(nil)
        let pinned: String?? = nil
        for reports in [[pinned, pinned, pinned], [pinned, pinned, notReached]] {
            #expect(
                throughRoute("stdio forwarding failed\n", route: Self.threeServers(reports)).detailText == both,
                "reports \(reports)")
        }
        // A report from a server after one ssh did not reach cannot come
        // from one route; it narrows nothing down.
        let contradictory: [String??] = [notReached, .some(Self.presented), notReached]
        #expect(throughRoute("stdio forwarding failed\n", route: Self.threeServers(contradictory)).detailText == both)
        // Nor does a mark from the SSH host, which ssh never reaches when a
        // jump host could not forward.
        let marked = Self.threeServers([pinned, pinned, pinned], signedIn: [true, true, true])
        #expect(throughRoute("stdio forwarding failed\n", route: marked).detailText == both)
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
