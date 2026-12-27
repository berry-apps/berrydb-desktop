import BerryDriverKit
import BerryDriverTestKit
import Foundation
import NIOConcurrencyHelpers
import NIOCore
import Testing

@testable import BerryTunnel

/// Stands in for the in-process engine and ends each connect with `error`.
private final class EndingEngine: SSHTransportEngine {
    private let error: any Error
    /// Put to the person before the end.
    private let question: SSHServerQuestion?
    private let count = NIOLockedValueBox(0)

    init(_ error: any Error, after question: SSHServerQuestion? = nil) {
        self.error = error
        self.question = question
    }

    var connects: Int { count.withLockedValue { $0 } }

    func connect(
        through jumps: [SSHHop], to hop: SSHHop, forwardingTo target: SSHForwardTarget
    ) async throws -> any SSHTransport {
        count.withLockedValue { $0 += 1 }
        if let question { _ = try await hop.ask?(question) }
        throw error
    }
}

/// Which engine a route starts on, and what follows when the system ssh
/// reports a server that wants more than a key.
@Suite("Choice of the SSH engine", .timeLimit(.minutes(5)))
struct SSHEngineChoiceTests {
    private static let supervisor = URL(fileURLWithPath: "/usr/bin/true")
    private let target = SSHForwardTarget(host: "db.internal", port: 5432)
    private let diagnoses = SSHSignInDiagnoses()

    private func hop(
        _ host: String, _ credential: SSHCredential, username: String = "ops", password: String? = nil,
        asks: Bool = false, knownHosts: KnownHostsStore = makeIsolatedKnownHosts()
    ) -> SSHHop {
        let silent: SSHServerAsker = { _ in [] }
        return SSHHop(
            host: host, port: 22, username: username, credential: credential, knownHosts: knownHosts,
            password: password, ask: asks ? silent : nil)
    }

    private func rsaKey() throws -> SSHCredential { .privateKey(try FakeSSHAgent.fixture("rsa")) }
    private func curveKey() throws -> SSHCredential { .privateKey(try FakeSSHAgent.fixture("ed25519")) }

    private func startsOnSystemSSH(_ route: [SSHHop], supervisor: URL? = Self.supervisor) -> Bool {
        let engine = SSHTransportPolicy.engine(
            for: route[route.count - 1], jumps: Array(route.dropLast()), target: target, supervisor: supervisor,
            diagnoses: diagnoses)
        return engine is SystemSSHEngine
    }

    private func denied(_ methods: [String], server: Int = 0) -> SystemSSHEngine.DeniedExit {
        SystemSSHEngine.DeniedExit(
            error: DriverError.connectionFailed("SSH: ops@edge: Permission denied"), server: server, methods: methods)
    }

    private func system(_ inProcess: (any SSHTransportEngine)?) -> SystemSSHEngine {
        var engine = SystemSSHEngine(supervisor: Self.supervisor)
        engine.signInDiagnoses = diagnoses
        engine.inProcess = inProcess
        return engine
    }

    /// The error the sign-in ends with when the system ssh reported `denied`.
    private func end(
        _ denied: SystemSSHEngine.DeniedExit, _ route: [SSHHop], _ inProcess: (any SSHTransportEngine)?
    ) async -> (any Error)? {
        do {
            await (try await system(inProcess).goOn(after: denied, route: route, target: target)).close()
            return nil
        } catch {
            return error
        }
    }

    // MARK: Where a route starts

    /// Only this process sends a password, whatever keys the other servers
    /// of the route have.
    @Test func aServerWithoutAKeyKeepsTheRouteInThisProcess() throws {
        let rsa = hop("inner", try rsaKey())
        #expect(startsOnSystemSSH([rsa]))
        #expect(startsOnSystemSSH([hop("edge", try curveKey()), rsa]))
        #expect(!startsOnSystemSSH([hop("edge", .password("secret")), rsa]))
        #expect(!startsOnSystemSSH([rsa, hop("db", .nothing, asks: true)]))
        #expect(!startsOnSystemSSH([rsa], supervisor: nil))
    }

    @Test func aRouteThatWantedMoreThanKeysStartsInThisProcess() throws {
        let edge = hop("edge", try rsaKey()), inner = hop("inner", try rsaKey())
        diagnoses.recordMoreThanKeys(route: [edge, inner], server: 0)
        #expect(!startsOnSystemSSH([edge]))
        #expect(!startsOnSystemSSH([edge, inner]))
        // Another way to the same server, and another user on it.
        #expect(startsOnSystemSSH([inner]))
        #expect(startsOnSystemSSH([inner, edge]))
        #expect(startsOnSystemSSH([hop("edge", try rsaKey(), username: "root")]))
    }

    /// Another key can be all the server wants, and an RSA one can need a
    /// SHA-1 signature, which only the system ssh makes.
    @Test func anotherKeyForTheSameServerStartsOnTheSystemSSH() throws {
        let fake = try FakeSSHAgent.holding([try FakeSSHAgent.fixture("ed25519")])
        let agent = hop("edge", .identity(try fake.identity()))
        diagnoses.recordMoreThanKeys(route: [agent], server: 0)
        #expect(!startsOnSystemSSH([agent]))
        #expect(startsOnSystemSSH([hop("edge", try rsaKey())]))
        // The key of a server behind it does not matter.
        #expect(!startsOnSystemSSH([agent, hop("inner", try rsaKey())]))
    }

    // MARK: Going on

    /// A server that lists keys has refused this one. Without a password to
    /// send or somebody to ask, another try would only be refused again.
    @Test func aRefusedKeyIsTriedAgainOnlyWhereSomethingElseCanFollow() throws {
        func goesOn(_ methods: [String], password: String? = nil, asks: Bool = false) throws -> Bool {
            denied(methods).canGoOn(to: hop("edge", try rsaKey(), password: password, asks: asks))
        }
        #expect(try !goesOn(["publickey"], password: "secret", asks: true))
        #expect(try !goesOn(["publickey", "password", "keyboard-interactive"]))
        #expect(try !goesOn(["publickey", "keyboard-interactive"], password: "secret"))
        #expect(try goesOn(["publickey", "password"], password: "secret"))
        #expect(try goesOn(["publickey", "keyboard-interactive"], asks: true))
        // It accepted the key.
        #expect(try goesOn(["password"]))
        #expect(try goesOn(["keyboard-interactive"]))
        #expect(try !goesOn(["hostbased"], password: "secret", asks: true))
    }

    @Test func aKeyOfAnAgentAndACodeSignInAndAreRemembered() async throws {
        let key = try FakeSSHAgent.fixture("ed25519")
        let fake = try FakeSSHAgent.holding([key])
        let code = LoopbackQuestions.Round(prompts: [("Code: ", false)], answers: ["246810"])
        let questions = LoopbackQuestions(after: .key(try NIOSSHEngine.signingKey(key).publicKey), [code])
        let server = try await LoopbackSSHServer.start(questions: questions)
        let hop = SSHHop(
            host: "127.0.0.1", port: server.port, username: LoopbackQuestions.username,
            credential: .identity(try fake.identity()), knownHosts: makeIsolatedKnownHosts(),
            ask: { _ in ["246810"] })
        let inProcess = AgreeingEngine(NIOSSHEngine(fallback: SystemSSHWasTried()))
        #expect(startsOnSystemSSH([hop]))
        let error = await end(denied(["keyboard-interactive"]), [hop], inProcess)
        #expect(error == nil)
        #expect(!startsOnSystemSSH([hop]))
        await server.close()
    }

    /// The question between two connections, or a code that was wrong, shows
    /// that the server wants more. A network that broke shows nothing.
    @Test func onlyWhatShowsASecondStepIsRemembered() async throws {
        let edge = hop("edge", try rsaKey(), asks: true)
        let nothing: [any Error] = [
            SSHUnreachable(error: DriverError.connectionFailed("SSH: timed out")), CancellationError(),
            DriverError.connectionFailed("SSH: refused"),
        ]
        for error in nothing {
            let engine = EndingEngine(error)
            let ended = await end(denied(["keyboard-interactive"]), [edge], engine)
            #expect(engine.connects == 1)
            #expect(String(reflecting: ended) == String(reflecting: Optional(error)))
            #expect(startsOnSystemSSH([edge]))
        }
        let needed = SSHSecretNeeded.missingPassword(server: edge.address)
        let ended = await end(denied(["password"]), [edge], EndingEngine(needed))
        #expect(ended is SSHSecretNeeded)
        #expect(!startsOnSystemSSH([edge]))
    }

    /// A person who closes the question has seen it. A message shows nothing
    /// about what the server wants.
    @Test func aQuestionThePersonGivesUpIsRemembered() async throws {
        let edge = hop("edge", try rsaKey(), asks: true)
        for kind in [SSHServerQuestion.Kind.message, .questions] {
            let question = SSHServerQuestion(server: edge.address, kind: kind)
            let engine = EndingEngine(CancellationError(), after: question)
            #expect(await end(denied(["keyboard-interactive"]), [edge], engine) is CancellationError)
            #expect(startsOnSystemSSH([edge]) == (kind == .message))
        }
    }

    /// The person types the password for a key that was only tried because of
    /// its name, and the next sign-in can send it.
    @Test func aPasswordAskedForInPlaceOfAKeyIsRemembered() async throws {
        let edge = hop("edge", try rsaKey())
        let needed = SSHSecretNeeded.missingPassword(server: edge.address)
        let engine = EndingEngine(CancellationError())
        let exit = SystemSSHEngine.DeniedExit(error: needed, server: 0, methods: ["publickey", "password"])
        #expect(await end(exit, [edge], engine) is SSHSecretNeeded)
        #expect(engine.connects == 0)
        #expect(!startsOnSystemSSH([edge]))
    }

    /// ssh has just found the known key at this server, so the person is not
    /// asked to trust another one.
    @Test func anotherHostKeyOfAServerSSHKnewIsNotAChangedOne() async throws {
        let route = [hop("edge", try rsaKey(), asks: true), hop("inner", try rsaKey())]
        let changed = DriverError.sshHostKeyChanged(host: "edge", port: 22, stored: "SHA256:a", presented: "SHA256:b")
        let ended = await end(denied(["keyboard-interactive"]), route, EndingEngine(changed))
        guard case DriverError.connectionFailed(let message)? = ended else {
            Issue.record("got \(String(describing: ended))")
            return
        }
        #expect(message.hasPrefix("SSH: ops@edge: Permission denied. "))
        #expect(message.contains("edge:22 showed it another host key"))
        #expect(startsOnSystemSSH(route))

        // The one behind it was not reached before.
        let new = DriverError.sshHostKeyUnknown(
            host: "inner", port: 22, keyType: "ED25519", fingerprint: "SHA256:c", listed: nil)
        let asked = await end(denied(["keyboard-interactive"]), route, EndingEngine(new))
        guard case DriverError.sshHostKeyUnknown(let host, _, _, _, _)? = asked else {
            Issue.record("got \(String(describing: asked))")
            return
        }
        #expect(host == "inner")
        #expect(!startsOnSystemSSH(route))
    }

    /// The in-process engine would be shown another key and call it a changed
    /// one, so it is not started, whichever server of the route it is.
    @Test func aServerPinnedByItsRSAHostKeyStaysWithTheSystemSSH() async throws {
        let knownHosts = makeIsolatedKnownHosts()
        let hostKey = Data(try FakeSSHAgent.fixture("rsa").publicKeyBlob)
        knownHosts.record(host: "inner", port: 22, key: try #require(SSHHostPublicKey(wireBlob: hostKey)))
        let edge = hop("edge", try rsaKey(), asks: true)
        let route = [edge, hop("inner", try rsaKey(), knownHosts: knownHosts)]
        diagnoses.recordMoreThanKeys(route: route, server: 0)
        #expect(!startsOnSystemSSH([edge]))
        #expect(startsOnSystemSSH(route))
        let engine = EndingEngine(CancellationError())
        for methods in [["keyboard-interactive"], ["password"]] {
            let text = await end(denied(methods), route, engine)?.localizedDescription ?? ""
            #expect(text.contains("Permission denied. "))
            #expect(text.contains("SSH host (inner:22) is trusted with its RSA host key"))
        }
        #expect(engine.connects == 0)
    }

    @Test func aServerWithoutACommonAlgorithmSaysWhyNothingFollows() async throws {
        var edge = hop("edge", try rsaKey(), password: "secret", asks: true)
        edge.sharesNoAlgorithm = true
        // With the in-process engine tried here, and before.
        for engine in [SystemSSHWasTried(), nil] {
            func text(_ methods: [String]) async -> String {
                await end(denied(methods), [edge], engine)?.localizedDescription ?? ""
            }
            for methods in [["publickey", "keyboard-interactive"], ["publickey", "password"]] {
                let named = await text(methods)
                #expect(named.contains("one-time code"))
                #expect(named.contains("edge:22 offers no algorithm the built-in SSH supports"))
            }
            #expect(await text(["publickey"]).contains("one-time code") == false)
        }
        // Nor is a password asked for that could not be sent.
        let needed = SSHSecretNeeded.missingPassword(server: edge.address)
        let exit = SystemSSHEngine.DeniedExit(error: needed, server: 0, methods: ["publickey", "password"])
        let ended = await end(exit, [edge], EndingEngine(CancellationError()))
        #expect(!(ended is SSHSecretNeeded))
        #expect(ended?.localizedDescription.contains("offers no algorithm") == true)
        #expect(startsOnSystemSSH([edge]))
    }
}
