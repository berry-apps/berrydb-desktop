import BerryCore
import BerryDataSourceKit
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
        let created = await connection.createdUsers
        #expect(created.map(\.username) == ["ann"])
        #expect(created.map(\.password) == [password])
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
}
