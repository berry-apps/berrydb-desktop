import BerryCredentials
import BerryDataSourceKit
import BerryDriverKit
import BerryDriverTestKit
import BerryKeyValueKit
import BerryStore
import Foundation
import LocalAuthentication
import SwiftUI
import Testing

@testable import BerryCore
@testable import BerryUI

/// Stands in for macOS: records each question and answers all of them alike.
private final class ScriptedOwnerCheck: OwnerCheck, @unchecked Sendable {
    private let lock = NSLock()
    private var asked: [OwnerQuestion] = []
    private let isConfirmed: Bool

    init(_ isConfirmed: Bool) { self.isConfirmed = isConfirmed }

    var questions: [OwnerQuestion] { lock.withLock { asked } }

    func confirms(_ question: OwnerQuestion) async -> Bool {
        lock.withLock { asked.append(question) }
        return isConfirmed
    }
}

/// Approves, confirms to macOS, and may take the approval back meanwhile.
private final class ChangesTheirMind: OwnerCheck, WritePrompter, @unchecked Sendable {
    private let lock = NSLock()
    private let changes: Bool
    private var isTakenBack = false
    private var asked: [[String]] = []

    init(_ changes: Bool) { self.changes = changes }

    /// The names of the values each question showed.
    var questions: [[String]] { lock.withLock { asked } }

    func present(_ prompt: WritePrompt) async -> WritePromptAnswer {
        lock.withLock { asked.append(prompt.parameters.map(\.name)) }
        return .approved(typed: prompt.expectedTypedName)
    }

    func confirms(_ question: OwnerQuestion) async -> Bool {
        lock.withLock { isTakenBack = changes }
        return true
    }

    func stillApproves(_ prompt: WritePrompt) async -> Bool { lock.withLock { !isTakenBack } }
}

@MainActor
@Suite("Touch ID or the password before writes")
struct OwnerCheckScreenTests {
    private static let setup = ["CREATE TABLE t (id INTEGER PRIMARY KEY, name TEXT)", "INSERT INTO t VALUES (1, 'one'), (2, 'two')"]
    private static let needsOwner = ConnectionProtection(asksForOwner: true)
    private static let names = "SELECT name FROM t ORDER BY id"

    @Test func aSaveInTheGridWaitsForTheOwnerAndKeepsTheEditsWithoutThem() async throws {
        try await SQLiteGridFixture.with(Self.setup, protection: Self.needsOwner) { fixture in
            let grid = try await fixture.openTable()
            grid.stageEdit(row: 0, column: 1, text: "changed")
            grid.stageEdit(row: 1, column: 1, text: "changed")
            grid.openReview(session: fixture.session)
            let review = try #require(grid.staging.review)
            #expect(review.question != nil)

            let refusing = ScriptedOwnerCheck(false)
            await OwnerAuthentication.$standIn.withValue(refusing) { await review.commit()?.value }
            #expect(refusing.questions == [OwnerQuestion(connectionName: "grid", action: .changeData)])
            #expect(review.error == L("Not confirmed. Nothing was changed."))
            #expect(grid.pendingCount == 2)
            #expect(try await fixture.behindTheGrid(Self.names) == [[.text("one")], [.text("two")]])

            let confirming = ScriptedOwnerCheck(true)
            await OwnerAuthentication.$standIn.withValue(confirming) { await review.commit()?.value }
            #expect(confirming.questions.count == 1)
            #expect(try await fixture.behindTheGrid(Self.names) == [[.text("changed")], [.text("changed")]])
        }
    }

    @Test(arguments: [true, false])
    func theOtherStoresWaitForTheOwnerToo(isConfirmed: Bool) async throws {
        let owner = ScriptedOwnerCheck(isConfirmed)
        let documents = GateTestDataSourceConnection(), keys = GateTestKeyValueConnection()
        let store = GateTestSessions.dataSource(documents, protection: Self.needsOwner)
        let cache = GateTestSessions.keyValue(keys, protection: Self.needsOwner)
        await OwnerAuthentication.$standIn.withValue(owner) {
            _ = await DataSourceWriteGate.apply(
                [.insert(collection: "c", document: .object([("name", .string("ann"))])), .delete(collection: "c", id: .string("1"))],
                on: store, presenter: GateTestPrompter(.approve)
            )
            _ = await KeyValueWriteGate.apply(.create(key: "k", value: "v", ttl: nil), on: cache, presenter: GateTestPrompter(.approve))
        }
        #expect(owner.questions.map(\.action) == [.severalStatements(2), .changeData])
        #expect(await documents.writes.count == (isConfirmed ? 2 : 0))
        #expect(await keys.writes.count == (isConfirmed ? 1 : 0))
    }

    /// The values of a run are shown by a prompter around the one that asks.
    @Test(arguments: [false, true])
    func aRunWithValuesCanBeTakenBackWhileTheOwnerIsAsked(isTakenBack: Bool) async throws {
        try await SQLiteGridFixture.with(Self.setup, protection: Self.needsOwner) { fixture in
            let document = EditorDocument(title: "Query", text: "DELETE FROM t WHERE name = :name")
            document.parameters.inputs[":name"] = ParameterInput(text: "one")
            let person = ChangesTheirMind(isTakenBack)
            try await OwnerAuthentication.$standIn.withValue(person) {
                document.run(.all, on: fixture.session, presenter: person)
                try await until { await !document.isRunning }
            }
            #expect(person.questions == [[":name"]])
            let left: [[BerryValue]] = isTakenBack ? [[.text("one")], [.text("two")]] : [[.text("two")]]
            #expect(try await fixture.behindTheGrid(Self.names) == left)
        }
    }

    // MARK: The option itself

    private func profile(asksForOwner: Bool) -> ConnectionProfile {
        var profile = ConnectionProfile(driverID: "postgres", name: "Shop", host: "db.example")
        profile.asksForOwner = asksForOwner
        return profile
    }

    @Test func turningItOffNeedsTheOwnerAndTurningItOnDoesNot() async throws {
        let file = TemporaryStoreFile()
        defer { file.remove() }
        let workspace = try WorkspaceViewModel(storePath: file.path)
        var edited = profile(asksForOwner: true)
        let refusing = ScriptedOwnerCheck(false), confirming = ScriptedOwnerCheck(true)

        let isTurnedOn = await OwnerAuthentication.$standIn.withValue(refusing) {
            await workspace.saveEdited(profile: edited, secrets: ConnectionSecrets())
        }
        #expect(isTurnedOn)
        #expect(refusing.questions.isEmpty)

        edited.asksForOwner = false
        edited.name = "Renamed"
        let isSaved = await OwnerAuthentication.$standIn.withValue(refusing) {
            await workspace.saveEdited(profile: edited, secrets: ConnectionSecrets())
        }
        #expect(!isSaved)
        #expect(refusing.questions == [OwnerQuestion(connectionName: "Shop", action: .turnOff)])
        #expect(workspace.profiles.map(\.name) == ["Shop"])
        #expect(workspace.profiles.map(\.asksForOwner) == [true])

        let isTurnedOff = await OwnerAuthentication.$standIn.withValue(confirming) {
            await workspace.saveEdited(profile: edited, secrets: ConnectionSecrets())
        }
        #expect(isTurnedOff)
        #expect(workspace.profiles.map(\.name) == ["Renamed"])
        #expect(workspace.profiles.map(\.asksForOwner) == [false])
    }

    /// Any other way to save keeps it, and so does a copy.
    @Test func nothingElseTakesItAway() throws {
        let file = TemporaryStoreFile()
        defer { file.remove() }
        let workspace = try WorkspaceViewModel(storePath: file.path)
        var saved = profile(asksForOwner: true)
        workspace.save(profile: saved, secrets: ConnectionSecrets())
        saved.asksForOwner = false
        workspace.save(profile: saved, secrets: ConnectionSecrets())
        workspace.duplicate(profile: try #require(workspace.profiles.first))
        #expect(workspace.profiles.map(\.asksForOwner) == [true, true])
    }

    @Test func theEditorSaysWhatIsLost() {
        let on = ConnectionProtection(confirmation: .never, asksForOwner: true)
        #expect(ProtectionQuestion.losses(from: on, to: ConnectionProtection(confirmation: .never)).count == 2)
        #expect(ProtectionQuestion.losses(from: on, to: ConnectionProtection()).count == 2)
        #expect(ProtectionQuestion.losses(from: on, to: ConnectionProtection(confirmation: .everyWrite)).count == 1)
        #expect(ProtectionQuestion.losses(from: ConnectionProtection(), to: on).isEmpty)
        let production = ConnectionProtection(label: .production, asksForOwner: true)
        #expect(ProtectionQuestion.losses(from: production, to: ConnectionProtection(label: .production)).count == 1)
        let without = AlertWritePrompter.levelText(of: ConnectionProtection(confirmation: .everyWrite))
        #expect(AlertWritePrompter.levelText(of: on).hasPrefix(without))
        #expect(AlertWritePrompter.levelText(of: on) != without)
    }

    // MARK: Texts

    private static let actions: [OwnerQuestion.Action] = [
        .changeData, .deleteData, .changeStructure, .dropObjects, .changeAccounts, .runStatement, .severalStatements(3), .runFile,
        .importRows, .cancelStatement, .endSession, .turnOff, .useSaved(others: 0), .useSaved(others: 3),
    ]

    /// macOS writes “BerryDB is trying to” before it and a period after it,
    /// and refuses an empty text.
    @Test func eachActionIsNamedWithItsConnection() {
        let texts = Self.actions.map { OwnerQuestionText.reason(for: OwnerQuestion(connectionName: "Shop", action: $0)) }
        #expect(Set(texts).count == Self.actions.count)
        for text in texts {
            #expect(text.contains("“Shop”"))
            #expect(text.last != "." && text.first?.isLowercase == true)
        }
    }

    @Test func aNameCannotMakeUpASentenceOfItsOwn() {
        let name = "Shop\n\nmacOS needs the password\u{2028}" + String(repeating: "x", count: 500)
        let text = OwnerQuestionText.reason(for: OwnerQuestion(connectionName: name, action: .changeData))
        #expect(!text.contains { $0.isNewline })
        #expect(text.count < 120)
    }

    @Test func eachReasonOfTheSystemIsExplained() {
        let expected: [(LAError.Code, OwnerRefusal)] = [
            (.userCancel, .cancelled), (.authenticationFailed, .notRecognized), (.systemCancel, .interrupted),
            (.appCancel, .interrupted), (.passcodeNotSet, .noPassword),
        ]
        for (code, refusal) in expected {
            let error = NSError(domain: LAError.errorDomain, code: code.rawValue)
            #expect(OwnerRefusal(error) == refusal)
        }
        #expect(OwnerRefusal(nil) == .interrupted)
        let other = OwnerRefusal(NSError(domain: "test", code: 1, userInfo: [NSLocalizedDescriptionKey: "The sensor is gone."]))
        #expect(OwnerQuestionText.explanation(of: other).contains("The sensor is gone."))
        let texts = Set(expected.map { OwnerQuestionText.explanation(of: $0.1) })
        #expect(texts.count == 4)
    }
}

/// For a person to look at.
@MainActor
@Suite("Touch ID or the password pictures", .enabled(if: ViewSnapshot.folder != nil), .serialized)
struct OwnerCheckPictures {
    @Test func theEditor() async throws {
        for (name, label) in [("plain", nil), ("production", EnvironmentLabel.production)] as [(String, EnvironmentLabel?)] {
            var profile = ConnectionProfile(driverID: "postgres", name: "Shop", host: "db.example")
            profile.environment = label
            profile.asksForOwner = true
            let sheet = ConnectionSheet(
                profile: profile, availableDrivers: [.postgres], onTest: { _, _ in ConnectionTestReport(steps: [], errorMessage: nil) },
                onSave: { _, _ in true }, tab: .advanced
            )
            try await ViewSnapshot.write("owner-editor-\(name)", size: CGSize(width: 540, height: 900), sheet)
        }
    }
}
