import BerryDriverKit
import BerryDriverTestKit
import Foundation
import NIOConcurrencyHelpers
import NIOCore
import NIOEmbedded
import NIOSSH
import Testing

@testable import BerryTunnel

/// Answers what servers ask, and keeps the questions.
private final class Person: Sendable {
    private let asked = NIOLockedValueBox([SSHServerQuestion]())
    private let answer: SSHServerAsker

    init(_ answer: @escaping SSHServerAsker) { self.answer = answer }

    /// Reads the question and never answers it.
    static func thinking() -> Person {
        Person { question in
            guard !question.prompts.isEmpty else { return [] }
            try await Task.sleep(for: .seconds(3_600))
            return []
        }
    }

    var questions: [SSHServerQuestion] { asked.withLockedValue { $0 } }

    var typed: SSHTypedSecrets {
        var typed = SSHTypedSecrets()
        typed.ask = { [self] question in
            asked.withLockedValue { $0.append(question) }
            return try await answer(question)
        }
        return typed
    }
}

/// The error an open ended with, nil for a tunnel.
private func failure(_ open: () async throws -> SSHTunnel) async -> (any Error)? {
    do {
        await (try await open()).close()
        return nil
    } catch {
        return error
    }
}

private func wait(for tunnel: SSHTunnel, _ accepts: (SSHTunnelStatus.Phase) -> Bool) async {
    for await status in tunnel.statuses() where accepts(status.phase) { return }
}

@Suite("Questions of an SSH server at sign-in", .timeLimit(.minutes(5)))
struct SSHServerQuestionTests {
    private let knownHosts = makeIsolatedKnownHosts()
    private static let code = LoopbackQuestions.Round(prompts: [("Verification code: ", false)], answers: ["246810"])

    private func config(
        port: Int, host: String = "127.0.0.1", password: String? = nil, keyPath: String? = nil,
        jumpHosts: [SSHJumpHost] = []
    ) -> SSHConfig {
        SSHConfig(
            host: host, port: port, username: LoopbackQuestions.username, password: password, privateKeyPath: keyPath,
            jumpHosts: jumpHosts, acceptsNewHostKeys: true)
    }

    private func open(
        _ ssh: SSHConfig, isAttended: Bool = true, typed: SSHTypedSecrets = SSHTypedSecrets()
    ) async throws -> SSHTunnel {
        try await SSHTunnel.open(
            ssh, targetHost: "db.internal", targetPort: 5432, knownHosts: knownHosts, isAttended: isAttended,
            typed: typed)
    }

    @Test func aSavedPasswordAndACodeSignIn() async throws {
        let questions = LoopbackQuestions(after: .password, [Self.code])
        let server = try await LoopbackSSHServer.start(questions: questions)
        let person = Person { _ in ["246810"] }
        let tunnel = try await open(config(port: server.port, password: LoopbackSSHServer.password), typed: person.typed)
        #expect(tunnel.isConnected)
        let question = try #require(person.questions.first)
        #expect(question.server == "asked@127.0.0.1:\(server.port)")
        #expect(question.prompts == [.init(text: "Verification code: ", echoes: false)])
        #expect(question.refusals.isEmpty)
        #expect(person.questions.count == 1 && questions.credentials == 1)
        await tunnel.close()
        await server.close()
    }

    @Test func aKeyAndACodeSignIn() async throws {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("berry-key-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: file) }
        try OpenSSHKeyFixtures.unencrypted("ed25519").write(to: file)
        let prepared = try SSHPrivateKey.prepare(
            fileContents: try OpenSSHKeyFixtures.unencrypted("ed25519"), passphrase: nil)
        guard case .decoded(let key) = prepared else { throw SSHKeyError.malformed }
        let questions = LoopbackQuestions(after: .key(try NIOSSHEngine.signingKey(key).publicKey), [Self.code])
        let server = try await LoopbackSSHServer.start(questions: questions)
        let person = Person { _ in ["246810"] }
        let tunnel = try await open(config(port: server.port, keyPath: file.path), typed: person.typed)
        #expect(tunnel.isConnected)
        await tunnel.close()
        await server.close()
    }

    /// The agent signs, then the person answers.
    @Test func aKeyOfAnAgentAndACodeSignIn() async throws {
        let key = try FakeSSHAgent.fixture("ed25519")
        let fake = try FakeSSHAgent.holding([key])
        let questions = LoopbackQuestions(after: .key(try NIOSSHEngine.signingKey(key).publicKey), [Self.code])
        let server = try await LoopbackSSHServer.start(questions: questions)
        let person = Person { _ in ["246810"] }
        let held = try fake.agent.keys()
        let ssh = SSHConfig(
            host: "127.0.0.1", port: server.port, username: LoopbackQuestions.username, acceptsNewHostKeys: true,
            agentKey: try #require(held.first).fingerprint, agentSocket: fake.path)
        let tunnel = try await open(ssh, typed: person.typed)
        #expect(tunnel.isConnected)
        #expect(person.questions.count == 1 && questions.credentials == 1)
        await tunnel.close()
        await server.close()
    }

    /// Each question names the server that asks it.
    @Test func aJumpHostAndTheHostBehindItAskInTurn() async throws {
        let inner = try await LoopbackSSHServer.start(questions: LoopbackQuestions([Self.code]))
        let edge = try await LoopbackSSHServer.start(
            routes: ["inner.test:22": inner.port], questions: LoopbackQuestions([Self.code]))
        let jump = SSHJumpHost(host: "127.0.0.1", port: edge.port, username: LoopbackQuestions.username)
        let person = Person { _ in ["246810"] }
        let tunnel = try await open(config(port: 22, host: "inner.test", jumpHosts: [jump]), typed: person.typed)
        #expect(tunnel.isConnected)
        let servers = person.questions.map(\.server)
        #expect(servers.first == "asked@127.0.0.1:\(edge.port)")
        #expect(servers.last == "asked@inner.test:22")
        await tunnel.close()
        await edge.close()
        await inner.close()
    }

    /// The password of the server behind it is asked for on the connection
    /// that is open, also after a wrong one, so the code is needed once.
    @Test func aPasswordBehindAJumpHostWithACodeCostsNoSecondCode() async throws {
        let inner = try await LoopbackSSHServer.start()
        let codes = LoopbackQuestions([Self.code])
        let edge = try await LoopbackSSHServer.start(routes: ["inner.test:22": inner.port], questions: codes)
        for (host, port, server) in [("127.0.0.1", edge.port, edge), ("inner.test", 22, inner)] {
            let fingerprint = try #require(KnownHostsStore.fingerprint(of: server.hostKey.publicKey))
            knownHosts.trust(host: host, port: port, fingerprint: fingerprint)
        }
        let person = Person { question in
            guard question.kind == .password else { return ["246810"] }
            return [question.refusals.isEmpty ? "wrong" : LoopbackSSHServer.password]
        }
        let jump = SSHJumpHost(host: "127.0.0.1", port: edge.port, username: LoopbackQuestions.username)
        let ssh = SSHConfig(host: "inner.test", port: 22, username: LoopbackSSHServer.username, jumpHosts: [jump])
        let tunnel = try await open(ssh, typed: person.typed)
        #expect(tunnel.isConnected)
        #expect(codes.attempts == 1 && inner.signInRequests == 2)
        #expect(person.questions.map(\.kind) == [.questions, .password, .password])
        #expect(person.questions.last?.server == "tester@inner.test:22")
        await tunnel.close()
        await edge.close()
        await inner.close()
    }

    /// A round without prompts is answered at once, and its text is shown.
    @Test func severalRoundsComeOneAfterTheOther() async throws {
        let questions = LoopbackQuestions([
            .init(name: "Sign-in", prompts: [("Password: ", false), ("Token: ", true)], answers: ["one", "two"]),
            .init(instruction: "Approve the request on your phone"),
            Self.code,
        ])
        let server = try await LoopbackSSHServer.start(questions: questions)
        let person = Person { question in
            switch question.prompts.count {
            case 0: []
            case 1: ["246810"]
            default: ["one", "two"]
            }
        }
        let tunnel = try await open(config(port: server.port), typed: person.typed)
        #expect(tunnel.isConnected)
        #expect(questions.answers == [["one", "two"], ["246810"]])
        let first = try #require(person.questions.first), last = try #require(person.questions.last)
        #expect(first.name == "Sign-in")
        #expect(first.prompts.map(\.echoes) == [false, true])
        #expect(last.banner.contains("Approve the request on your phone"))
        await tunnel.close()
        await server.close()
    }

    /// Texts are answered without the person, so SwiftNIO SSH ends the
    /// attempt after 100 of them.
    @Test func aServerThatOnlySendsTextsIsLeft() async throws {
        let text = LoopbackQuestions.Round(instruction: "Please wait")
        let questions = LoopbackQuestions(Array(repeating: text, count: 150))
        let server = try await LoopbackSSHServer.start(questions: questions)
        let person = Person { _ in [] }
        let error = await failure { try await open(config(port: server.port), typed: person.typed) }
        #expect(error?.localizedDescription.contains("more than 100 requests") == true)
        #expect(person.questions.count <= 100 && questions.attempts == 1)
        await server.close()
    }

    @Test func aWrongCodeIsAskedForAgainAndSaysSo() async throws {
        let questions = LoopbackQuestions(after: .password, [Self.code])
        let server = try await LoopbackSSHServer.start(questions: questions)
        let person = Person { $0.refusals == [.answers] ? ["246810"] : ["000000"] }
        let tunnel = try await open(config(port: server.port, password: LoopbackSSHServer.password), typed: person.typed)
        #expect(tunnel.isConnected)
        #expect(person.questions.map(\.refusals) == [[], [.answers]])
        // The password is not sent a second time.
        #expect(questions.credentials == 1 && questions.attempts == 2)
        await tunnel.close()
        await server.close()
    }

    /// The server gets the empty reply to its text and refuses it.
    @Test func aDeclinedApprovalSaysWhatWasAccepted() async throws {
        let approval = LoopbackQuestions.Round(instruction: "Approve the request on your phone", answers: ["approved"])
        let questions = LoopbackQuestions(after: .password, [approval])
        let server = try await LoopbackSSHServer.start(questions: questions)
        let person = Person { _ in [] }
        let ssh = config(port: server.port, password: LoopbackSSHServer.password)
        let error = await failure { try await open(ssh, typed: person.typed) }
        #expect(error as? SSHQuestionError == SSHQuestionError(
            .notConfirmed(after: .password), server: "asked@127.0.0.1:\(server.port)"))
        #expect(questions.attempts == 1)
        await server.close()
    }

    @Test func aServerThatClosesWhileItAsksIsNamedWithoutTheAnswer() async throws {
        let server = try await LoopbackSSHServer.start(questions: LoopbackQuestions([Self.code]))
        let person = Person { question in
            guard question.refusals.isEmpty else { throw CancellationError() }
            await server.dropConnections()
            try await Task.sleep(for: .seconds(3_600))
            return ["hunter2"]
        }
        let error = await failure { try await open(config(port: server.port), typed: person.typed) }
        #expect(error as? SSHQuestionError == SSHQuestionError(
            .closedByServer, server: "asked@127.0.0.1:\(server.port)"))
        #expect(error?.localizedDescription.contains("closed by the server") == true)
        #expect(error?.localizedDescription.contains("hunter2") == false)
        await server.close()
    }

    /// Whether the person gives up in the question or stops the attempt, and
    /// also where the server that asks is behind a jump host, no connection
    /// stays open.
    @Test(arguments: [true, false])
    func givingUpClosesEveryConnection(inTheQuestion: Bool) async throws {
        let inner = try await LoopbackSSHServer.start(questions: LoopbackQuestions([Self.code]))
        let edge = try await LoopbackSSHServer.start(routes: ["inner.test:22": inner.port])
        let jump = SSHJumpHost(
            host: "127.0.0.1", port: edge.port, username: LoopbackSSHServer.username,
            password: LoopbackSSHServer.password)
        let ssh = config(port: 22, host: "inner.test", jumpHosts: [jump])
        let person: Person
        if inTheQuestion {
            person = Person { _ in throw CancellationError() }
        } else {
            person = Person.thinking()
        }
        let attempt = Task { await failure { try await open(ssh, typed: person.typed) } }
        try await until { !person.questions.isEmpty }
        if !inTheQuestion { attempt.cancel() }
        let error = await attempt.value
        #expect(error is CancellationError, "got \(String(describing: error))")
        try await until { edge.openConnections == 0 && inner.openConnections == 0 }
        #expect(edge.openConnections == 0 && inner.openConnections == 0)
        await edge.close()
        await inner.close()
    }

    /// A drop leaves the server alone until the person asks for the
    /// connection, who is then asked again.
    @Test func afterADropNothingIsSentUntilThePersonReconnects() async throws {
        let server = try await LoopbackSSHServer.start(questions: LoopbackQuestions([Self.code]))
        let person = Person { _ in ["246810"] }
        let tunnel = try await open(config(port: server.port), typed: person.typed)
        await server.close()
        let questions = LoopbackQuestions([Self.code])
        let back = try await LoopbackSSHServer.start(hostKey: server.hostKey, port: server.port, questions: questions)
        await wait(for: tunnel) { $0 == .stopped(.refused) }
        #expect((tunnel.lastError as? SSHQuestionError)?.reason == .nobodyThere)
        #expect(questions.attempts == 0 && questions.credentials == 0)
        #expect(person.questions.count == 1)

        tunnel.tryNow(with: person.typed)
        await wait(for: tunnel) { $0 == .connected }
        #expect(person.questions.count == 2)
        await tunnel.close()
        await back.close()
    }

    @Test func workWithoutAWindowFailsAndTheServerIsNotAsked() async throws {
        let questions = LoopbackQuestions(after: .password, [Self.code])
        let server = try await LoopbackSSHServer.start(questions: questions)
        let ssh = config(port: server.port, password: LoopbackSSHServer.password)
        let fingerprint = try #require(KnownHostsStore.fingerprint(of: server.hostKey.publicKey))
        knownHosts.trust(host: "127.0.0.1", port: server.port, fingerprint: fingerprint)
        for _ in 0..<2 {
            let error = await failure { try await open(ssh, isAttended: false) }
            #expect((error as? SSHQuestionError)?.reason == .nobodyThere, "got \(String(describing: error))")
            #expect(error?.localizedDescription.contains("open the connection in a window") == true)
        }
        // Once it is known, the server is not contacted for it any more.
        #expect(questions.credentials == 1 && questions.attempts == 0)
        await server.close()
    }

    /// Work without a window that comes while a person is being asked does
    /// not wait for them, and does not take the question away.
    @Test func workWithoutAWindowDoesNotWaitForTheAnswerInAnother() async throws {
        let server = try await LoopbackSSHServer.start(questions: LoopbackQuestions([Self.code]))
        let isAnswered = NIOLockedValueBox(false)
        let person = Person { _ in
            try await until { isAnswered.withLockedValue { $0 } }
            return ["246810"]
        }
        let ssh = config(port: server.port)
        let typed = person.typed
        let window = Task { try await open(ssh, typed: typed) }
        try await until { !person.questions.isEmpty }
        let error = await failure { try await open(ssh, isAttended: false) }
        #expect((error as? SSHQuestionError)?.reason == .nobodyThere, "got \(String(describing: error))")
        isAnswered.withLockedValue { $0 = true }
        let tunnel = try await window.value
        #expect(tunnel.isConnected)
        await tunnel.close()
        await server.close()
    }

    /// Many servers send a legal text, and some are slow after it.
    @Test func aMessageDoesNotKeepWorkWithoutAPersonAway() async throws {
        let questions = SSHQuestionsAsked(servers: SSHPersonNeeded([]))
        let ask = try #require(SSHSignInRequest(typed: Person { _ in [] }.typed).noting(questions).typed.ask)
        let route = ["ops@edge:22"]
        for kind in [SSHServerQuestion.Kind.message, .password] {
            _ = try await ask(SSHServerQuestion(server: route[0], banner: "Authorised use only", kind: kind))
            #expect(questions.server == (kind == .password ? route[0] : nil))
            try questions.begin(route, canAsk: false)
        }
        _ = try await ask(SSHServerQuestion(server: route[0], instruction: "Approve on your phone"))
        #expect(throws: SSHQuestionError.self) { try questions.begin(route, canAsk: false) }
    }

    /// The second window waits for the first one's sign-in and is asked only
    /// when the person gives that one up.
    @Test(arguments: [false, true])
    func twoWindowsOnOneRouteAskOnce(theFirstGivesUp: Bool) async throws {
        let questions = LoopbackQuestions([Self.code])
        let server = try await LoopbackSSHServer.start(questions: questions)
        let isDecided = NIOLockedValueBox(false)
        let first = Person { _ in
            try await until { isDecided.withLockedValue { $0 } }
            if theFirstGivesUp { throw CancellationError() }
            return ["246810"]
        }
        let second = Person { _ in ["246810"] }
        let ssh = config(port: server.port)
        let (firstTyped, secondTyped) = (first.typed, second.typed)
        let opening = Task { try await open(ssh, typed: firstTyped) }
        try await until { !first.questions.isEmpty }
        let joining = Task { try await open(ssh, typed: secondTyped) }
        let key = SSHRouteRegistry.Key(ssh, knownHosts: knownHosts)
        try await until { SSHRouteRegistry.shared.waiting(for: key) == 2 }
        #expect(second.questions.isEmpty)
        isDecided.withLockedValue { $0 = true }

        let joined = try await joining.value
        #expect(joined.isConnected)
        #expect(second.questions.count == (theFirstGivesUp ? 1 : 0))
        #expect(questions.attempts == (theFirstGivesUp ? 2 : 1))
        if theFirstGivesUp {
            await #expect(throws: CancellationError.self) { _ = try await opening.value }
        } else {
            await (try await opening.value).close()
        }
        await joined.close()
        await server.close()
    }

    /// The sign-in's time limit ends for good with the first question; the
    /// clock is the embedded loop's.
    @Test func theTimeLimitDoesNotRunWhileAPersonIsNeeded() throws {
        let channel = EmbeddedChannel()
        let signedIn = channel.eventLoop.makePromise(of: Void.self)
        let failure = NIOLockedValueBox<(any Error)?>(nil)
        signedIn.futureResult.whenFailure { error in failure.withLockedValue { $0 = error } }
        var hop = SSHHop(
            host: "edge", port: 22, username: "ops", credential: .nothing, knownHosts: knownHosts)
        // It never comes back, also not when it is cancelled: the embedded
        // loop takes no work from the thread of another task.
        hop.ask = { _ in
            await withUnsafeContinuation { (_: UnsafeContinuation<[String], Never>) in }
        }
        let signIn = SSHServerSignIn(hop)
        try channel.pipeline.syncOperations.addHandler(
            SignInHandler(signedIn: signedIn, timeout: .seconds(240), signIn: signIn))
        try channel.connect(to: SocketAddress(ipAddress: "127.0.0.1", port: 22)).wait()
        channel.embeddedEventLoop.advanceTime(by: .seconds(29))
        signIn.received(name: "", instruction: "", prompts: [.init(text: "Code: ", echoes: false)]) { _ in }
        channel.embeddedEventLoop.advanceTime(by: .hours(1))
        #expect(failure.withLockedValue { $0 } == nil)

        try channel.close().wait()
        #expect((failure.withLockedValue { $0 } as? SSHQuestionError)?.reason == .closedByServer)
    }
}
