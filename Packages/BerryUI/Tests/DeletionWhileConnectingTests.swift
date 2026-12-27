import BerryDataSourceKit
import BerryDriverKit
import BerryKeyValueKit
import Foundation
import Testing

@testable import BerryStore
@testable import BerryUI

/// A connection deleted while it is being opened stays closed, whichever
/// family its driver belongs to.
@MainActor
@Suite("Deleting a connection that is being opened", .serialized)
struct DeletionWhileConnectingTests {
    /// Holds the answer of a server until a test lets it go.
    private actor Server {
        private(set) var isAsked = false
        private var isAnswering = false

        func reset() { (isAsked, isAnswering) = (false, false) }
        func answer() { isAnswering = true }

        /// Goes on after a cancellation, as a server that answers too late.
        func connect() async {
            isAsked = true
            while !isAnswering { await Task.yield() }
        }
    }

    nonisolated private static let server = Server()

    private struct SlowDocuments: DataSourceDriver {
        static let id = DriverID.mongodb, displayName = "Documents", kind = DataSourceKind.document
        static let capabilities = DataSourceCapabilities(write: true)
        func connect(_ config: ConnectionConfig) async throws -> any DataSourceConnection {
            await DeletionWhileConnectingTests.server.connect()
            return GateTestDataSourceConnection()
        }
    }

    private struct SlowKeys: KeyValueDriver {
        static let id = DriverID.redis, displayName = "Keys"
        static let capabilities = KeyValueCapabilities(write: true)
        func connect(_ config: ConnectionConfig) async throws -> any KeyValueConnection {
            await DeletionWhileConnectingTests.server.connect()
            return GateTestKeyValueConnection()
        }
    }

    enum Moment: CaseIterable { case beforeTheServerIsAsked, whileTheServerIsAsked }

    @Test(.timeLimit(.minutes(5)), arguments: [DriverID.mongodb, .qdrant, .elasticsearch, .redis], Moment.allCases)
    func theAttemptEndsWithTheConnection(driver: DriverID, moment: Moment) async throws {
        let file = TemporaryStoreFile()
        defer { file.remove() }
        let server = Self.server
        await server.reset()
        let workspace = try WorkspaceViewModel(storePath: file.path)
        workspace.secretReader = { _, _ in nil }
        workspace.secretRemover = { _, _ in true }
        workspace.dataSourceDriver = { _ in SlowDocuments.self }
        workspace.keyValueDriver = { _ in SlowKeys.self }
        let profile = ConnectionProfile(driverID: driver.rawValue, name: "shop")
        try workspace.store?.save(profile)

        #expect(workspace.beginConnect())
        // The two functions that the list of connections calls.
        let attempt = Task {
            if driver == .redis {
                await workspace.connectKeyValue(profile: profile, alreadyBegun: true)
            } else {
                await workspace.connectDataSource(profile: profile, alreadyBegun: true)
            }
        }
        switch moment {
        case .beforeTheServerIsAsked:
            // The attempt has begun, and reads its secrets first.
            for _ in 0..<30_000 where !workspace.isOpening(profile) { try await Task.sleep(for: .milliseconds(5)) }
            try #require(workspace.isOpening(profile))
        case .whileTheServerIsAsked:
            while await !server.isAsked { await Task.yield() }
        }
        workspace.delete(profile: profile)
        await server.answer()
        await attempt.value

        #expect(workspace.dataSourceSession == nil)
        #expect(workspace.keyValueSession == nil)
        #expect(workspace.activeProfileID == nil)
        #expect(workspace.errorMessage == nil)
        #expect(!workspace.isConnecting)
    }

    /// The window is closed before the store is asked, so a refusal says both.
    @Test func aRefusedDeletionSaysThatTheConnectionWasKept() async throws {
        let file = TemporaryStoreFile()
        defer { file.remove() }
        await Self.server.reset()
        await Self.server.answer()
        let workspace = try WorkspaceViewModel(storePath: file.path)
        workspace.secretReader = { _, _ in nil }
        workspace.secretRemover = { _, _ in
            Issue.record("the passwords of a kept connection stay")
            return true
        }
        workspace.dataSourceDriver = { _ in SlowDocuments.self }
        let profile = ConnectionProfile(driverID: DriverID.mongodb.rawValue, name: "shop")
        let store = try #require(workspace.store)
        try store.save(profile)
        try await store.write { try $0.execute(sql: """
            CREATE TRIGGER refuse BEFORE DELETE ON connection_profile BEGIN SELECT RAISE(ABORT, 'no'); END
            """) }
        await workspace.connectDataSource(profile: profile)
        #expect(workspace.dataSourceSession != nil)

        workspace.delete(profile: profile)

        #expect(workspace.dataSourceSession == nil)
        #expect(try store.allProfiles().map(\.id) == [profile.id])
        #expect(workspace.storeError?.contains("shop") == true)
        #expect(workspace.storeError != nil && workspace.errorMessage == nil)
    }
}
