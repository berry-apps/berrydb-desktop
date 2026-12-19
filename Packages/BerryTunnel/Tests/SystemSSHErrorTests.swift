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

    private func map(_ stderr: String, status: Int32 = 255 << 8, stored: String? = stored, askpass: String? = nil)
        -> DriverError
    {
        SystemSSHError.driverError(
            status: status, stderr: stderr, host: "bastion.example", port: 2222, stored: stored,
            askpassPresented: askpass)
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
