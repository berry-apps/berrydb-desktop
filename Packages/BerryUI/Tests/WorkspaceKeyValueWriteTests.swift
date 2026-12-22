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
    private let set = KeyValueChangeSet.set(key: "session:1", value: "ann", ttl: nil)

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
