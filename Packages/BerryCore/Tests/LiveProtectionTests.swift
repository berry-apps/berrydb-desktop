import BerryDriverKit
import BerryDriverPostgres
import BerryDriverTestKit
import Foundation
import Testing

@testable import BerryCore

@Suite("Protection of an open connection")
struct LiveProtectionTests {
    private func open(_ protection: ConnectionProtection? = nil) -> Session {
        Session(
            id: UUID(), profileID: nil, protection: protection, config: ConnectionConfig(driver: .postgres, name: "shop"),
            connection: RecordedConnection(matching: .contains), capabilities: Capabilities(transactions: true),
            dialect: PostgresDialect(), driverDisplayName: "Recorded", tunnel: nil, recordHistory: false
        )
    }

    /// An editor and a save sheet hold copies of the session.
    @Test func everyCopyOfASessionHearsOfAStricterLabel() {
        let session = open()
        let copy = session
        session.tightenProtection(by: ConnectionProtection(label: .production))
        #expect(copy.isProduction)
        copy.tightenProtection(by: ConnectionProtection())
        #expect(session.isProduction)
    }

    @Test func whatWasApprovedBeforeTheLabelIsAskedAgain() async throws {
        let session = open()
        let presenter = RecordingPrompter(.typeExpectedName)
        let sql = "INSERT INTO t VALUES (1)"
        func covers(_ authorization: WriteAuthorization) -> Bool {
            authorization.covers(
                sql, operations: DangerGuard.classify(sql, driver: .postgres), sessionID: session.id,
                policy: QueryService.policy(for: session)
            )
        }
        let authorization = try #require(await QueryService.authorize([sql, sql], on: session, presenter: presenter))
        #expect(presenter.prompts.isEmpty)
        #expect(covers(authorization))
        session.tightenProtection(by: ConnectionProtection(label: .production))
        #expect(!covers(authorization))
    }

    @Test func onlyProductionChangesWhatIsAsked() {
        let labels: [EnvironmentLabel?] = [nil, .development, .staging, .custom(name: "production", color: .pink)]
        for label in labels {
            let policy = ProtectionPolicy(ConnectionProtection(label: label), softDeletionConfirms: true)
            #expect(policy.environment == .unlabelled)
            #expect(policy.protection.confirmation == .destructive)
        }
        let production = ProtectionPolicy(ConnectionProtection(label: .production), softDeletionConfirms: true)
        #expect(production.isProduction)
    }
}
