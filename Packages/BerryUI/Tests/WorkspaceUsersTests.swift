import BerryDriverKit
import BerryDriverPostgres
import BerryDriverSQLite
import BerryDriverTestKit
import BerryStore
import Foundation
import Testing

@testable import BerryCore
@testable import BerryUI

/// The Users screen on a scripted connection: what it leaves in history and
/// what it shows.
@MainActor
@Suite("Workspace users", .serialized)
struct WorkspaceUsersTests {
    private func workspace(_ replies: [RecordedConnection.Reply]) throws -> (WorkspaceViewModel, Session) {
        let path = NSTemporaryDirectory() + "berry-users-\(UUID().uuidString).sqlite"
        let vm = try WorkspaceViewModel(storePath: path)
        let session = Session(
            id: UUID(), profileID: UUID(), isProduction: false,
            config: ConnectionConfig(driver: .postgres, name: "Shop", database: "shop"),
            connection: RecordedConnection(matching: .contains, replies: [.noTransactionIsOpen(.postgres)] + replies),
            capabilities: Capabilities(transactions: true, userManagement: true), dialect: PostgresDialect(),
            driverDisplayName: "PostgreSQL", tunnel: nil, recordHistory: true
        )
        vm.session = session
        return (vm, session)
    }

    private let design = UserDesign(username: "app", password: "hunter2")

    @Test func listUsersDoesNotRecordHistory() async throws {
        let (vm, session) = try workspace([
            .rows("FROM pg_roles", columns: ["user", "host", "superuser", "can_login"], rows: [[.text("app"), .null, .bool(false), .bool(true)]]),
        ])
        let buffer = ResultBuffer()
        let recorded = try await HistoryRecorder.statements(of: session, control: "SELECT 1") {
            vm.loadUsers(into: buffer)
            await buffer.waitUntilFinished()
        }
        #expect(buffer.rowCount == 1)
        #expect(recorded == ["SELECT 1", "SELECT 1"])
    }

    @Test func createdUserLeavesNoPasswordInHistory() async throws {
        let (vm, session) = try workspace([])
        let recorded = try await HistoryRecorder.statements(of: session, control: "SELECT 1") {
            #expect(await vm.applyUserDesign(design) == nil)
        }
        #expect(recorded.contains { $0.hasPrefix(#"CREATE ROLE "app""#) })
        #expect(recorded.allSatisfy { !$0.contains("hunter2") })
        let sent = try #require(session.connection as? RecordedConnection).statements
        #expect(sent.contains { $0.contains("'hunter2'") })
    }

    @Test func previewAndErrorShowNoPassword() async throws {
        let (vm, _) = try workspace([
            .fails("CREATE ROLE", with: DriverError.queryFailed(message: #"syntax error at or near "'hunter2'""#, code: nil)),
        ])
        #expect(vm.userDesignPreview(design) == [#"CREATE ROLE "app" WITH LOGIN PASSWORD '\#(SQLSecretRedactor.mask)'"#])
        let error = try #require(await vm.applyUserDesign(design))
        #expect(error.contains("syntax error at or near"))
        #expect(!error.contains("hunter2"))
    }

    /// Saved for Replay, a statement keeps neither its password nor a hash
    /// of it.
    @Test func savedReplayHoldsNoPassword() async throws {
        DriverRegistry.register(SQLiteDriver.self)
        let path = NSTemporaryDirectory() + "berry-users-\(UUID().uuidString)"
        FileManager.default.createFile(atPath: path + ".db", contents: nil)
        let vm = try WorkspaceViewModel(storePath: path + ".sqlite")
        await vm.connect(profile: ConnectionProfile(driverID: "sqlite", name: "local", filePath: path + ".db"))
        let profileID = try #require(vm.activeProfileID)
        _ = await vm.saveQueryReplay(sql: "CREATE USER app IDENTIFIED BY 'hunter2'", durationMS: 3, origin: .run)

        let masked = "CREATE USER app IDENTIFIED BY '\(SQLSecretRedactor.mask)'"
        let saved = try #require(vm.store).queryReplaySnapshots(profileID: profileID, queryHash: QueryReplayRecord.hash(of: masked))
        #expect(saved.map(\.sql) == [masked])
        vm.disconnect()
    }
}
