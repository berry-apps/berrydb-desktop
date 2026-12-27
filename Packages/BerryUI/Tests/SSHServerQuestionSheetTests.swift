import BerryCredentials
import BerryDriverKit
import BerryDriverSQLite
import BerryDriverTestKit
import BerryStore
import Foundation
import SQLite3
import SwiftUI
import Testing

@testable import BerryCore
@testable import BerryTunnel
@testable import BerryUI

@MainActor
@Suite("Questions of an SSH server in the app", .timeLimit(.minutes(5)))
struct SSHServerQuestionSheetTests {
    private static let server = "deploy@bastion.example.com:22"

    private static func question(
        name: String = "", instruction: String = "", banner: String = "",
        prompts: [SSHServerQuestion.Prompt] = [.init(text: "Verification code:", echoes: false)],
        refusals: [SSHServerQuestion.Refusal] = []
    ) -> SSHServerQuestion {
        SSHServerQuestion(
            server: server, name: name, instruction: instruction, banner: banner, prompts: prompts, refusals: refusals)
    }

    private static func hasStopped(_ watch: TunnelWatch) -> Bool {
        guard case .down(let status) = watch.state else { return false }
        return status.phase == .stopped(.refused)
    }

    /// A workspace, and a saved profile through the server at `port`.
    private func workspace(
        filePath: String, port: Int, store: TemporaryStoreFile
    ) throws -> (WorkspaceViewModel, ConnectionProfile) {
        let vm = try WorkspaceViewModel(storePath: store.path)
        let knownHosts = KnownHostsStore(
            fileURL: FileManager.default.temporaryDirectory.appendingPathComponent("berry-kh-\(UUID().uuidString)"))
        vm.connectionManager = ConnectionManager(knownHosts: knownHosts)
        vm.tunnelKnownHosts = knownHosts
        vm.secretReader = { _, _ in nil }
        var profile = ConnectionProfile(
            driverID: DriverID.sqlite.rawValue, name: "code", filePath: filePath, host: "db.test", port: 1,
            username: "u", database: "d", tlsMode: TLSMode.disable.rawValue)
        profile.sshEnabled = true
        profile.sshHost = "127.0.0.1"
        profile.sshPort = port
        profile.sshUsername = LoopbackQuestions.username
        profile.sshAcceptsNewHostKeys = true
        vm.save(profile: profile, secrets: ConnectionSecrets())
        return (vm, profile)
    }

    /// Puts `question` in `conversation` and waits until it is shown.
    private func ask(
        _ question: SSHServerQuestion, in conversation: SSHServerConversation
    ) async throws -> Task<[String], any Error> {
        let ask = conversation.asker()
        let answers = Task { try await ask(question) }
        try await until { await MainActor.run { conversation.state == .asking(question) } }
        return answers
    }

    @Test func anAnswerGoesToTheServerAndIsNotKept() async throws {
        let conversation = SSHServerConversation(), question = Self.question()
        let answers = try await ask(question, in: conversation)
        conversation.answer(["246810"])
        #expect(try await answers.value == ["246810"])
        #expect(conversation.state == .waiting(question))
        var dumped = ""
        dump(conversation, to: &dumped)
        #expect(!dumped.contains("246810"))
        conversation.finish()
        #expect(conversation.state == nil)
    }

    @Test func givingUpEndsTheSignInAndItsLaterQuestions() async throws {
        let conversation = SSHServerConversation()
        let ask = conversation.asker()
        let first = Task { try await ask(Self.question()) }
        try await until { await MainActor.run { conversation.isOpen } }
        conversation.cancel()
        await #expect(throws: CancellationError.self) { _ = try await first.value }
        await #expect(throws: CancellationError.self) { _ = try await ask(Self.question()) }
        #expect(conversation.state == nil)
    }

    /// The open sheet says that the server closed the connection. Without a
    /// sheet the window's own message is enough.
    @Test func anEndCausedByTheServerIsShownInTheOpenSheet() async throws {
        let conversation = SSHServerConversation()
        let closed = SSHQuestionError(.closedByServer, server: Self.server)
        conversation.finish(with: closed)
        #expect(conversation.state == nil)

        let answers = try await ask(Self.question(), in: conversation)
        conversation.finish(with: closed)
        #expect(conversation.state == .ended("Connection closed by the server", server: Self.server))
        await #expect(throws: CancellationError.self) { _ = try await answers.value }
        conversation.cancel()
        #expect(conversation.state == nil)
    }

    @Test func eachEndCausedByTheServerHasItsOwnText() {
        let reasons: [SSHQuestionError.Reason] = [
            .closedByServer, .refused, .notConfirmed(after: .key), .notConfirmed(after: .password),
            .notConfirmed(after: nil),
        ]
        #expect(Set(reasons.map(SSHServerConversation.text(of:))).count == reasons.count)
    }

    @Test func aTextWithoutAQuestionIsShownAndNotWaitedFor() async throws {
        let conversation = SSHServerConversation()
        let notice = Self.question(banner: "Approve at https://sso.example.com/a1", prompts: [])
        let ask = conversation.asker()
        let answers = try await ask(notice)
        #expect(answers.isEmpty)
        #expect(conversation.state == .waiting(notice))
    }

    /// The database is still being opened then.
    @Test func theSheetClosesOnceTheServersLetThePersonIn() async throws {
        let conversation = SSHServerConversation()
        let earlier = conversation.attending(SSHTypedSecrets()), typed = conversation.attending(SSHTypedSecrets())
        let ask = try #require(typed.ask)
        let notice = Self.question(banner: "Welcome", prompts: [])
        _ = try await ask(notice)
        earlier.signedIn?()
        await Task.yield()
        #expect(conversation.state == .waiting(notice))
        typed.signedIn?()
        try await until { await MainActor.run { conversation.state == nil } }
    }

    /// The sign-in cancels a text once the server has gone on.
    @Test func aTextThatComesTooLateDoesNotOpenTheSheetAgain() async throws {
        let conversation = SSHServerConversation()
        let typed = conversation.attending(SSHTypedSecrets())
        let ask = try #require(typed.ask)
        let notice = Self.question(instruction: "Approve on your phone", prompts: [])
        _ = try await ask(notice)
        typed.signedIn?()
        try await until { await MainActor.run { conversation.state == nil } }
        let late = Task { try await ask(notice) }
        late.cancel()
        await #expect(throws: CancellationError.self) { _ = try await late.value }
        #expect(conversation.state == nil)
    }

    @Test func theFieldIsReadWithItsQuestionAndServer() {
        let prompt = SSHServerQuestion.Prompt(text: "Verification code:", echoes: false)
        let spoken = SSHServerQuestionForm.spokenTitle(of: prompt, in: Self.question())
        #expect(spoken.contains("Verification code:") && spoken.contains(Self.server))
        let unnamed = SSHServerQuestion.Prompt(text: "", echoes: true)
        let password = SSHServerQuestion(server: Self.server, prompts: [unnamed], kind: .password)
        #expect(SSHServerQuestionForm.title(of: unnamed, in: Self.question()) == L("Answer"))
        #expect(SSHServerQuestionForm.title(of: unnamed, in: password) == L("Password"))
        let refusals: [SSHServerQuestion.Refusal] = [.key, .password, .answers, .passwordNotTaken]
        #expect(Set(refusals.map(SSHServerQuestionForm.text(of:))).count == 4)
    }

    /// The questions come in the window from which the person connects, and
    /// in one that is open once that one is closed.
    @Test func theQuestionsHaveAWindow() throws {
        let store = TemporaryStoreFile()
        defer { store.remove() }
        let vm = try WorkspaceViewModel(storePath: store.path)
        #expect(vm.sshPlace == nil)
        func detachedTab() throws -> String {
            vm.newEditorTab()
            return vm.detachTab(try #require(vm.activeTabID))
        }
        let first = try detachedTab(), second = try detachedTab()
        vm.reconnectTunnel(from: first)
        #expect(vm.sshPlace == first)
        vm.closeDetachedTab(first)
        #expect(vm.sshPlace == nil)
        vm.closeWorkspace()
        #expect(vm.sshPlace == second)
        #expect(vm.sshAnswers().ask != nil)
        vm.closeDetachedTab(second)
        #expect(vm.sshAnswers().ask == nil)
    }

    /// Also after the answer, while the server has not said anything yet.
    @Test func closingTheWindowEndsASignInThatWaitsForTheServer() async throws {
        DriverRegistry.register(SQLiteDriver.self)
        let store = TemporaryStoreFile()
        // An empty file is an empty database.
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("berry-code-\(UUID().uuidString).sqlite")
        try Data().write(to: file)
        defer {
            store.remove()
            try? FileManager.default.removeItem(at: file)
        }
        let round = LoopbackQuestions.Round(prompts: [("Verification code:", false)], answers: ["246810"])
        let server = try await LoopbackSSHServer.start(questions: LoopbackQuestions([round]))
        let (vm, profile) = try workspace(filePath: file.path, port: server.port, store: store)
        let conversation = vm.sshConversation
        let connecting = Task { await vm.connect(profile: profile) }
        try await until { await MainActor.run { conversation.isOpen } }
        await server.stopResponding()
        conversation.answer(["246810"])
        #expect(conversation.isOpen)
        vm.closeWorkspace()
        await connecting.value
        #expect(vm.session == nil && conversation.state == nil && !vm.isConnecting)
        await server.close()
    }

    /// Connecting asks, a drop asks nothing by itself, Reconnect asks again,
    /// and Cancel leaves nothing open.
    @Test func theWorkspaceAsksWhenConnectingAndWhenReconnecting() async throws {
        DriverRegistry.register(SQLiteDriver.self)
        let store = TemporaryStoreFile()
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("berry-code-\(UUID().uuidString).sqlite")
        defer {
            store.remove()
            try? FileManager.default.removeItem(at: file)
        }
        var db: OpaquePointer?
        #expect(sqlite3_open(file.path, &db) == SQLITE_OK)
        #expect(sqlite3_exec(db, "CREATE TABLE t (id INTEGER PRIMARY KEY);", nil, nil, nil) == SQLITE_OK)
        sqlite3_close(db)
        let round = LoopbackQuestions.Round(prompts: [("Verification code:", false)], answers: ["246810"])
        let server = try await LoopbackSSHServer.start(questions: LoopbackQuestions([round]))

        let (vm, profile) = try workspace(filePath: file.path, port: server.port, store: store)
        let conversation = vm.sshConversation

        // The person gives up the first attempt.
        let given = profile
        let first = Task { await vm.connect(profile: given) }
        try await until { await MainActor.run { conversation.isOpen } }
        vm.cancelSSHQuestion()
        await first.value
        #expect(vm.session == nil && vm.errorMessage == nil && conversation.state == nil)
        try await until { server.openConnections == 0 }

        let second = Task { await vm.connect(profile: given) }
        try await until { await MainActor.run { conversation.isOpen } }
        conversation.answer(["246810"])
        await second.value
        #expect(vm.session != nil, "\(vm.errorMessage ?? "no message")")
        #expect(conversation.state == nil)

        let watch = try #require(vm.tunnelWatch)
        await server.close()
        let questions = LoopbackQuestions([round])
        let back = try await LoopbackSSHServer.start(hostKey: server.hostKey, port: server.port, questions: questions)
        try await until { await MainActor.run { Self.hasStopped(watch) } }
        #expect(conversation.state == nil && questions.attempts == 0)
        watch.tryNow()
        try await until { await MainActor.run { conversation.isOpen } }
        conversation.answer(["246810"])
        try await until { await MainActor.run { watch.state == .connected } }
        #expect(conversation.state == nil)
        vm.disconnect()
        await back.close()
    }

    @Test(.enabled(if: ViewSnapshot.folder != nil))
    func pictures() async throws {
        func write(_ name: String, height: CGFloat, _ state: SSHServerConversation.State) async throws {
            let sheet = SSHServerQuestionSheet(conversation: SSHServerConversation(state: state), onCancel: {})
            try await ViewSnapshot.write(name, size: CGSize(width: 460, height: height), sheet)
        }
        try await write("ssh-code", height: 260, .asking(Self.question()))
        try await write("ssh-code-wrong", height: 300, .asking(Self.question(refusals: [.answers])))
        let account = SSHServerQuestion.Prompt(text: "Account:", echoes: true)
        let token = SSHServerQuestion.Prompt(text: "Token:", echoes: false)
        let two = Self.question(
            name: "Example Corp", instruction: "Enter the token of your device.", prompts: [account, token])
        try await write("ssh-code-two-fields", height: 440, .asking(two))
        let long = String(repeating: "This system is for authorised use. ", count: 40)
        try await write("ssh-code-long-text", height: 580, .asking(Self.question(banner: long)))
        let link = Self.question(
            banner: "To approve this sign-in, open:\nhttps://sso.example.com/a/7f3c2b", prompts: [])
        try await write("ssh-code-link", height: 260, .waiting(link))
        let closed = SSHServerConversation.State.ended(L("Connection closed by the server"), server: Self.server)
        try await write("ssh-code-closed", height: 200, closed)
    }
}
