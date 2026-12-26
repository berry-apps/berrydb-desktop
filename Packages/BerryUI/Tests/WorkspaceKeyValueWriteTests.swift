import BerryCore
import BerryKeyValueKit
import Foundation
import Testing

@testable import BerryUI

/// Writes to a key-value connection go through the write gate: `apply` is
/// what `WorkspaceViewModel.writeKeyValue` calls for every write of the key
/// browser.
@Suite("Workspace key-value write")
struct WorkspaceKeyValueWriteTests {
    private let set = KeyValueChangeSet.create(key: "session:1", value: "ann", ttl: nil)

    @Test func writeGoesThroughGate() async {
        let connection = GateTestKeyValueConnection()
        let session = GateTestSessions.keyValue(connection, isProduction: true)

        let declined = GateTestPrompter(.decline)
        let refusal = await KeyValueWriteGate.apply(set, on: session, presenter: declined)
        #expect(refusal == WriteNotApprovedError().localizedDescription)
        #expect(declined.levels == [.confirm(.writeOnProduction)])
        #expect(declined.prompts.first?.operations.map(\.display) == [KeyValueCommandPreview.render(set)])
        #expect(await connection.writes.isEmpty)

        let approved = GateTestPrompter(.approve)
        let error = await KeyValueWriteGate.apply(set, on: session, presenter: approved)
        #expect(error == nil)
        #expect(approved.prompts.count == 1)
        #expect(await connection.writes == [set])
    }

    /// The reason is a sentence, not the name of a Swift case.
    @Test func aRefusedWriteSaysWhy() async {
        let taken = GateTestSessions.keyValue(GateTestKeyValueConnection(failure: .keyExists("session:1")), isProduction: false)
        #expect(await KeyValueWriteGate.apply(set, on: taken, presenter: nil)
            == L("A key named “\("session:1")” already exists. Choose another name."))
        let changed = GateTestSessions.keyValue(GateTestKeyValueConnection(failure: .listChanged), isProduction: false)
        let remove = KeyValueChangeSet.listRemove(key: "l", index: 0, value: "a")
        #expect(await KeyValueWriteGate.apply(remove, on: changed, presenter: nil)
            == L("The list had changed, so nothing was removed. This is how it is now."))
    }

    /// The server can have done it before the connection went.
    @Test func aWriteWithoutAnAnswerIsNotSaidToHaveFailed() async throws {
        let unknown = L("Whether the change was made is not known.")
        for (loss, reason) in [
            (KeyValueConnectionError.lost, L("Connection lost") + "."), (.noAnswer, L("The server did not answer in time.")),
        ] {
            let session = GateTestSessions.keyValue(GateTestKeyValueConnection(loss: loss), isProduction: false)
            let message = await KeyValueWriteGate.apply(set, on: session, presenter: nil)
            #expect(message == reason + " " + unknown)
        }
    }

    /// `Int(_:)` stops the app on the first four.
    @Test(arguments: ["nan", "inf", "-inf", "1e30", "soon", ""])
    func aTimeToLiveThatIsNoNumberOfSecondsIsNone(_ text: String) {
        #expect(NewKeyValueSheet.seconds(text) == nil)
    }

    @Test func aTimeToLiveIsReadWithoutTheSpacesAroundIt() {
        #expect(NewKeyValueSheet.seconds(" 60 ") == 60)
    }

    /// Deleting a key on production is confirmed by typing the key.
    @Test func deletingAKeyOnProductionAsksForTheKey() async {
        let connection = GateTestKeyValueConnection()
        let session = GateTestSessions.keyValue(connection, isProduction: true)
        let delete = KeyValueChangeSet.delete(key: "session:1")

        let mistyped = GateTestPrompter(.type("session:2"))
        #expect(await KeyValueWriteGate.apply(delete, on: session, presenter: mistyped) != nil)
        #expect(mistyped.levels == [.typedConfirm(objectName: "session:1", reason: .dropOnProduction)])
        #expect(await connection.writes.isEmpty)

        #expect(await KeyValueWriteGate.apply(delete, on: session, presenter: GateTestPrompter(.approve)) == nil)
        #expect(await connection.writes == [delete])
    }

    /// With no prompter installed nobody can confirm, so production refuses.
    @Test func productionRefusesWhenNothingCanAsk() async {
        let connection = GateTestKeyValueConnection()
        let session = GateTestSessions.keyValue(connection, isProduction: true)

        #expect(await KeyValueWriteGate.apply(set, on: session, presenter: nil) != nil)
        #expect(await connection.writes.isEmpty)
    }

    @Test func writeOffProductionRunsWithoutAPrompt() async {
        let connection = GateTestKeyValueConnection()
        let session = GateTestSessions.keyValue(connection, isProduction: false)
        let prompter = GateTestPrompter(.decline)

        #expect(await KeyValueWriteGate.apply(set, on: session, presenter: prompter) == nil)
        #expect(prompter.prompts.isEmpty)
        #expect(await connection.writes == [set])
    }

    /// An approval covers the write it was given for and no other.
    @Test func approvalCoversOnlyTheWriteItWasGivenFor() async throws {
        let connection = GateTestKeyValueConnection()
        let session = GateTestSessions.keyValue(connection, isProduction: true)
        let authorization = try #require(
            await KeyValueWriteGate.authorize([set], on: session, presenter: GateTestPrompter(.approve))
        )

        await #expect(throws: WriteNotApprovedError.self) {
            try await KeyValueWriteGate.write(.delete(key: "session:1"), on: session, authorization: authorization)
        }
        try await KeyValueWriteGate.write(set, on: session, authorization: authorization)
        #expect(await connection.writes == [set])
    }
}
