import BerryDriverKit
import Foundation
import Testing

@testable import BerryTunnel

@Suite("Order of the sign-in methods")
struct SSHSignInOrderTests {
    private typealias Reply = (listed: SSHServerMethods, acceptedPart: Bool)

    private struct Outcome {
        var steps: [SSHSignInOrder.Step] = []
        /// What had been refused as each step was taken.
        var refusals: [[SSHServerQuestion.Refusal]] = []
        var error: (any Error)?
    }

    /// Runs the order against the `replies` of a server, the first of which
    /// answers the first step. A person answers each question.
    private func outcome(
        key: Bool = false, password: Bool = false, canAsk: Bool = true, isAnswered: Bool = true, isShown: Bool = false,
        hasAsked: Bool = false, _ replies: [Reply]
    ) -> Outcome {
        var order = SSHSignInOrder(server: "ops@edge:22", hasKey: key, hasPassword: password, canAsk: canAsk)
        var outcome = Outcome()
        let start: [Reply] = [([], false)]
        for reply in start + replies {
            do {
                let step = try order.next(reply.listed, acceptedPart: reply.acceptedPart, hasAsked: hasAsked)
                outcome.steps.append(step)
                outcome.refusals.append(order.refusals)
                if step == .questions, isAnswered { order.personAnswered() }
                if step == .questions, isShown { order.serverShowed() }
            } catch {
                outcome.error = error
                break
            }
        }
        return outcome
    }

    @Test func eachSavedCredentialIsSentOnceAndThenTheQuestionsCome() {
        let refused: Reply = ([.key, .password, .questions], false)
        let result = outcome(key: true, password: true, [refused, refused, refused])
        #expect(result.steps == [.key, .password, .questions, .questions])
        #expect(result.refusals == [[], [.key], [.key, .password], [.answers]])
    }

    @Test func aPartialSuccessLeadsOnAndIsNoRefusal() {
        let result = outcome(key: true, password: true, [(.password, true), (.questions, true)])
        #expect(result.steps == [.key, .password, .questions])
        #expect(result.refusals == [[], [], []])
    }

    /// The first credential is sent before the server has named its methods.
    @Test func aMethodTheServerDoesNotHaveIsNotCalledRefused() {
        let password = outcome(password: true, [(.questions, false)])
        #expect(password.refusals == [[], [.passwordNotTaken]])
        let alone = outcome(password: true, canAsk: false, [(.questions, false)])
        #expect((alone.error as? SSHQuestionError)?.reason == .nobodyThere)
        let key = outcome(key: true, [(.questions, false)])
        #expect(key.refusals == [[], []])
    }

    @Test func aRefusedKeyIsNotForgottenBehindARefusedPassword() throws {
        let refused: Reply = ([.key, .password], false)
        let result = outcome(key: true, password: true, [refused, refused])
        let error = try #require(result.error as? SSHSignInRefused)
        #expect(error.message(username: "ops").contains("neither the private key nor the password"))
        let hop = SSHHop(
            host: "edge", port: 22, username: "ops", credential: .password(""), knownHosts: makeIsolatedKnownHosts())
        let needed = try #require(NIOSSHEngine.connectError(error, hop: hop) as? SSHSecretNeeded)
        #expect(needed.wasWrong && needed.followsKey)
    }

    /// With nothing saved the server says first what it takes.
    @Test func withoutACredentialTheServerIsAskedForItsMethods() {
        let questions = outcome([([.key, .questions], false)])
        #expect(questions.steps == [.list, .questions])

        let password = outcome([([.password, .questions], false)])
        #expect(password.steps == [.list])
        let needed = password.error as? SSHSecretNeeded
        #expect(needed?.wasWrong == false)
        #expect(needed?.server == "ops@edge:22")
    }

    /// A route that has cost the person a code does not start anew for a
    /// password. A refused key that somebody named is an error as before.
    @Test func onceSomethingWasAskedAPasswordIsAskedForInPlace() {
        let takesPassword: Reply = (.password, false)
        let missing = outcome(hasAsked: true, [takesPassword, takesPassword])
        #expect(missing.steps == [.list, .typedPassword, .typedPassword])
        let wrong = outcome(password: true, hasAsked: true, [takesPassword])
        #expect(wrong.steps == [.password, .typedPassword])
        let named = outcome(key: true, hasAsked: true, [([.key, .password], false)])
        #expect(named.steps == [.key])
        #expect(named.error is SSHSignInRefused)
    }

    @Test func withoutAPersonTheQuestionsAreNotRequested() {
        let result = outcome(key: true, canAsk: false, [(.questions, true)])
        #expect(result.steps == [.key])
        #expect(result.error as? SSHQuestionError == SSHQuestionError(.nobodyThere, server: "ops@edge:22"))
    }

    /// Such an end must not be taken for a network that was lost.
    @Test func aServerThatClosesAfterKeyAndPasswordIsNotTriedAgainByItself() throws {
        var hop = SSHHop(
            host: "edge", port: 22, username: "ops", credential: .password("old"), knownHosts: makeIsolatedKnownHosts())
        #expect(SSHServerSignIn(hop).reason(for: SignInConnectionClosed()) is SignInConnectionClosed)
        guard case .decoded(let key) = try SSHPrivateKey.prepare(
            fileContents: try OpenSSHKeyFixtures.unencrypted("ed25519"), passphrase: nil)
        else { throw SSHKeyError.malformed }
        hop.credential = .privateKey(key)
        hop.password = "old"
        let signIn = SSHServerSignIn(hop)
        #expect(try signIn.next([], acceptedPart: false) == .key)
        #expect(signIn.reason(for: SignInConnectionClosed()) is SignInConnectionClosed)
        #expect(try signIn.next([.key, .password], acceptedPart: false) == .password)
        #expect(signIn.reason(for: SignInConnectionClosed()) is DriverError)
    }

    @Test func anExpiredPasswordIsToBeChangedInATerminal() {
        let hop = SSHHop(
            host: "edge", port: 22, username: "ops", credential: .password("old"), knownHosts: makeIsolatedKnownHosts())
        let error = NIOSSHEngine.passwordExpired(hop)
        guard case .sshPasswordExpired(let server) = error else {
            Issue.record("got \(error)")
            return
        }
        #expect(server == "ops@edge:22")
        let text = error.localizedDescription
        #expect(text.contains("ops@edge:22") && text.contains("Terminal"))
        #expect(!text.contains("old"))
    }

    /// SwiftNIO SSH keeps the delegate for as long as the tunnel is open.
    @Test func theKeyAndThePasswordGoAsTheSignInEnds() throws {
        guard case .decoded(let key) = try SSHPrivateKey.prepare(
            fileContents: try OpenSSHKeyFixtures.unencrypted("ed25519"), passphrase: nil)
        else { throw SSHKeyError.malformed }
        var hop = SSHHop(
            host: "edge", port: 22, username: "ops", credential: .privateKey(key), knownHosts: makeIsolatedKnownHosts())
        hop.password = "test-only-password"
        let signIn = SSHServerSignIn(hop)
        let delegate = NIOSSHSignInDelegate(hop, offer: try NIOSSHEngine.offer(for: hop.credential)(signIn), signIn: signIn)
        #expect(delegate.holdsSecrets)
        signIn.end()
        #expect(!delegate.holdsSecrets)
    }

    /// A server that lists questions and asks none is not asked again.
    @Test func aRefusalWithoutAQuestionEndsTheSignIn() {
        let refused: Reply = ([.password, .questions], false)
        let result = outcome(password: true, isAnswered: false, [refused, refused])
        #expect(result.steps == [.password, .questions])
        #expect((result.error as? SSHSignInRefused)?.method == .password)
    }

    /// Such as a request to a phone that is declined or runs out. It is not
    /// sent again, and the error names neither a missing nor a wrong key.
    @Test func aStepThatIsNotConfirmedIsNamedAfterWhatWasAccepted() {
        func reason(_ outcome: Outcome) -> SSHQuestionError.Reason? { (outcome.error as? SSHQuestionError)?.reason }
        let key = outcome(key: true, isAnswered: false, [(.questions, true), (.questions, false)])
        #expect(key.steps == [.key, .questions])
        #expect(reason(key) == .notConfirmed(after: .key))
        #expect(key.error?.localizedDescription.contains("accepted the private key") == true)

        let both: SSHServerMethods = [.key, .password, .questions]
        let password = outcome(
            key: true, password: true, isAnswered: false, [(both, false), (.questions, true), (.questions, false)])
        #expect(password.steps == [.key, .password, .questions])
        #expect(reason(password) == .notConfirmed(after: .password))

        let alone = outcome(isAnswered: false, isShown: true, [(.questions, false), (.questions, false)])
        #expect(alone.steps == [.list, .questions])
        #expect(reason(alone) == .notConfirmed(after: nil))
        let nothing = outcome(isAnswered: false, [(.questions, false), (.questions, false)])
        #expect(nothing.error is DriverError)
    }
}

@Suite("Text of an SSH server")
struct SSHServerQuestionTextTests {
    @Test func controlCharactersAreVisibleAndLinesStay() {
        let shown = SSHServerQuestion.shown("Open\r\nhttps://sso.example/a\u{1B}[2J\n", limit: 200)
        #expect(shown.hasPrefix("Open\nhttps://sso.example/a"))
        #expect(!shown.unicodeScalars.contains("\u{1B}"))
        #expect(shown.count > "Open\nhttps://sso.example/a[2J".count)
    }

    @Test func aLongTextIsCut() {
        let shown = SSHServerQuestion.shown(String(repeating: "a", count: 500), limit: 100)
        #expect(shown == String(repeating: "a", count: 100) + "…")
        let legal = String(repeating: "a", count: 500) + "\nhttps://sso.example/a"
        let end = SSHServerQuestion.shown(legal, limit: 100, keepsEnd: true)
        #expect(end.hasPrefix("…a") && end.hasSuffix("\nhttps://sso.example/a"))
    }
}
