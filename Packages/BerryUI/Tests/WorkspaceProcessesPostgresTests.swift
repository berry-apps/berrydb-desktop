import BerryCore
import BerryCredentials
import BerryDriverKit
import BerryDriverPostgres
import BerryDriverTestKit
import BerryStore
import Foundation
import Testing

@testable import BerryUI

/// Ending a session from the workspace on a real PostgreSQL server from
/// `BERRYDB_TEST_POSTGRES`: the session of another client ends, and the
/// workspace action log names it.
@MainActor
@Suite("Workspace processes on Postgres", .serialized, .enabled(if: TestServer.postgres != nil))
struct WorkspaceProcessesPostgresTests {
    private struct Approving: WritePrompter {
        func present(_ prompt: WritePrompt) async -> WritePromptAnswer {
            .approved(typed: prompt.expectedTypedName)
        }
    }

    @Test func endingASessionIsWrittenToTheActionLog() async throws {
        DriverRegistry.register(PostgresDriver.self)
        let server = try #require(TestServer.postgres)
        let victim = try await PostgresDriverConnection(config: ConnectionConfig(
            driver: .postgres, name: "victim", host: server.host, port: server.port,
            username: server.username, password: server.password, database: server.database
        ))
        let profile = ConnectionProfile(
            driverID: "postgres", name: "processes",
            host: server.host, port: server.port,
            username: server.username, database: server.database
        )
        let store = TemporaryStoreFile()
        let vm = try WorkspaceViewModel(storePath: store.path)
        // Saved only once nothing before the cleanup below can throw, so a
        // failed setup leaves no Keychain item behind.
        KeychainService.savePassword(server.password, kind: .database, profileID: profile.id)
        var failure: (any Error)?
        do {
            await vm.connect(profile: profile)
            _ = try #require(vm.session)
            #expect(vm.processListSupported)
            let victimID = try #require(victim.serverSessionID)
            // Never awaited: the test reads the server's list to learn
            // that the session ended, not what the client made of it.
            let sleeping = Task {
                do {
                    for try await _ in victim.execute("SELECT pg_sleep(60)") {}
                } catch {}
            }

            var listing = try await vm.serverActivity()
            let deadline = ContinuousClock.now + .seconds(40)
            while !listing.sessions.contains(where: { $0.id == victimID && $0.query.contains("pg_sleep(60)") }) {
                guard ContinuousClock.now < deadline else {
                    throw ConformanceFailure("the sleeping session was never listed")
                }
                try await Task.sleep(for: .milliseconds(100))
                listing = try await vm.serverActivity()
            }
            let target = try #require(listing.sessions.first { $0.id == victimID })

            let outcome = try await vm.terminateServerSession(target, listedIn: listing, presenter: Approving())

            #expect(outcome == .terminated)
            while try await vm.serverActivity().sessions.contains(where: { $0.id == victimID }) {
                guard ContinuousClock.now < deadline else {
                    throw ConformanceFailure("the ended session is still listed")
                }
                try await Task.sleep(for: .milliseconds(100))
            }
            sleeping.cancel()
            let actions = try BerryStore(path: store.path).recentWorkspaceActions(profileID: profile.id)
            let logged = try #require(actions.first { $0.kind == "session_terminated" })
            #expect(logged.description.contains(victimID.text))
            #expect(!logged.description.contains("pg_sleep"))
        } catch {
            failure = error
        }
        vm.disconnect()
        await vm.closingGraphWork?.value
        KeychainService.deleteSecrets(profileID: profile.id)
        // Not awaited: the server ended this connection's session.
        Task { await victim.close() }
        store.remove()
        if let failure { throw failure }
    }
}
