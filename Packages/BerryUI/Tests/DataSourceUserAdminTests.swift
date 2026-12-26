import BerryCore
import BerryDataSourceKit
import BerryDriverKit
import Foundation
import Testing

@testable import BerryUI

/// User administration on a document store: what the preview and the
/// confirmation show, and what dropping a user asks.
@Suite("Data source user administration")
struct DataSourceUserAdminTests {
    private let password = "correct-horse-battery"

    @Test func createUserPreviewHasNoPassword() {
        let preview = DataSourceUserCommandPreview.render(username: "ann", roles: ["readWrite", "dbAdmin"])

        #expect(preview == #"db.createUser({user: "ann", pwd: "********", roles: ["readWrite", "dbAdmin"]})"#)
        #expect(!preview.contains(password))
    }

    /// The confirmation lists the masked command, and the connection still
    /// receives the password.
    @Test func createUserConfirmationHasNoPassword() async {
        let connection = GateTestDataSourceConnection()
        let session = GateTestSessions.dataSource(connection, isProduction: true)
        let prompter = GateTestPrompter(.approve)

        let error = await DataSourceWriteGate.applyCreateUser(
            username: "ann", password: password, roles: ["readWrite"], on: session, presenter: prompter
        )

        #expect(error == nil)
        #expect(prompter.levels == [.confirm(.writeOnProduction)])
        let shown = prompter.prompts.flatMap(\.operations).map(\.display)
        #expect(shown == [DataSourceUserCommandPreview.render(username: "ann", roles: ["readWrite"])])
        #expect(shown.allSatisfy { !$0.contains(password) })
        #expect(await connection.createdUsers == [
            .init(username: "ann", password: password, roles: ["readWrite"]),
        ])
    }

    @Test func declinedCreateUserOnProductionCreatesNothing() async {
        let connection = GateTestDataSourceConnection()
        let session = GateTestSessions.dataSource(connection, isProduction: true)

        let error = await DataSourceWriteGate.applyCreateUser(
            username: "ann", password: password, roles: [], on: session, presenter: GateTestPrompter(.decline)
        )

        #expect(error == WriteNotApprovedError().localizedDescription)
        #expect(await connection.createdUsers.isEmpty)
    }

    /// Dropping a user asks for the user's name on every connection.
    @Test(arguments: [true, false])
    func dropUserAsksForTheNameOnEveryConnection(_ isProduction: Bool) async {
        let connection = GateTestDataSourceConnection()
        let session = GateTestSessions.dataSource(connection, isProduction: isProduction)

        let declined = GateTestPrompter(.decline)
        let refusal = await DataSourceWriteGate.applyDropUser(username: "ann", on: session, presenter: declined)
        #expect(refusal == WriteNotApprovedError().localizedDescription)
        #expect(declined.levels == [.typedConfirm(objectName: "ann", reason: .dropAccount)])
        #expect(declined.prompts.first?.operations.map(\.display) == [#"db.dropUser("ann")"#])

        let mistyped = GateTestPrompter(.type("an"))
        #expect(await DataSourceWriteGate.applyDropUser(username: "ann", on: session, presenter: mistyped) != nil)
        #expect(await connection.droppedUsers.isEmpty)

        let approved = GateTestPrompter(.approve)
        #expect(await DataSourceWriteGate.applyDropUser(username: "ann", on: session, presenter: approved) == nil)
        #expect(await connection.droppedUsers == ["ann"])
    }

    @Test func passwordChangeIsConfirmedWithoutThePassword() async {
        let connection = GateTestDataSourceConnection()
        let session = GateTestSessions.dataSource(connection, isProduction: true)
        let declining = GateTestPrompter(.decline)
        #expect(await DataSourceWriteGate.applyPasswordChange(of: "ann", to: password, on: session, presenter: declining) == .declined)
        #expect(await connection.newPasswords.isEmpty)

        let prompter = GateTestPrompter(.approve)
        #expect(await DataSourceWriteGate.applyPasswordChange(of: "ann", to: password, on: session, presenter: prompter) == .changed)
        #expect(prompter.levels == [.confirm(.writeOnProduction)])
        #expect(prompter.prompts.flatMap(\.operations).map(\.display) == [#"db.updateUser("ann", {pwd: "********"})"#])
        #expect(await connection.newPasswords == ["ann": password])
    }

    @Test func aReadOnlyConnectionChangesNoPassword() async {
        let connection = GateTestDataSourceConnection()
        let session = GateTestSessions.dataSource(connection, protection: ConnectionProtection(isReadOnly: true))
        let prompter = GateTestPrompter(.approve)
        #expect(await DataSourceWriteGate.applyPasswordChange(of: "ann", to: password, on: session, presenter: prompter) == .declined)
        #expect(prompter.prompts.isEmpty)
        #expect(await connection.newPasswords.isEmpty)
    }

    /// While the connection is down nothing is sent, so the account has its
    /// old password for certain.
    @Test func aPasswordIsNotSentWhileThereIsNoConnection() async {
        let connection = GateTestDataSourceConnection()
        let session = GateTestSessions.dataSource(connection)
        session.live.suspend()
        let outcome = await DataSourceWriteGate.applyPasswordChange(of: "ann", to: password, on: session, presenter: nil)
        #expect(outcome == .refused(DriverError.notSent(.connectionDown).localizedDescription))
        #expect(await connection.newPasswords.isEmpty)
    }

    /// The server's words are shown without the password they may quote, and
    /// a command that got no answer is not called refused.
    @Test func aFailedPasswordChangeSaysWhetherItMayHaveHappened() async {
        func outcome(_ error: any Error) async -> PasswordChangeOutcome {
            let session = GateTestSessions.dataSource(GateTestDataSourceConnection(passwordFailure: error))
            return await DataSourceWriteGate.applyPasswordChange(of: "ann", to: password, on: session, presenter: nil)
        }
        guard case .refused(let reason) = await outcome(DataSourceError.queryFailed("not authorized: \(password)")) else {
            Issue.record("A refusal was not reported as one")
            return
        }
        #expect(reason.contains("not authorized"))
        #expect(!reason.contains(password))
        // The last one is how a write ends that was cut off with its tunnel.
        let unanswered: [any Error] = [
            DataSourceError.connectionLost("reset"), DataSourceError.connectionFailed("timed out"),
            DataSourceError.cancelled, DriverError.writeOutcomeUnknown,
        ]
        for error in unanswered {
            guard case .unknown = await outcome(error) else {
                Issue.record("\(error) was not reported as unknown")
                continue
            }
        }
    }
}
