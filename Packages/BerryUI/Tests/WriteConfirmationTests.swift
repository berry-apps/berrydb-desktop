import BerryCredentials
import BerryDataSourceKit
import BerryDriverKit
import BerryDriverSQLite
import BerryKeyValueKit
import BerryStore
import Foundation
import Testing

@testable import BerryCore
@testable import BerryUI

/// The level chosen for a connection on the screens that write.
@MainActor
@Suite("Ask before writing")
struct WriteConfirmationTests {
    private static let setup = ["CREATE TABLE t (id INTEGER PRIMARY KEY, name TEXT)", "INSERT INTO t VALUES (1, 'one'), (2, 'two')"]

    private func protection(_ level: WriteConfirmation) -> ConnectionProtection {
        ConnectionProtection(label: .staging, confirmation: level)
    }

    /// An insert and a deletion, on each kind of store.
    @Test(arguments: [
        (.never, [], []), (.destructive, [], [.confirm(.deleteData)]), (.everyWrite, [.confirm(.write)], [.confirm(.write)]),
    ] as [(WriteConfirmation, [DangerLevel], [DangerLevel])])
    func theOtherStoresAskLikeSQL(level: WriteConfirmation, insert: [DangerLevel], delete: [DangerLevel]) async throws {
        for (sql, expected) in [("INSERT INTO t VALUES (1)", insert), ("DELETE FROM t WHERE id = 1", delete)] {
            let asked = ProtectionGate.level(
                for: [DangerGuard.classify(sql, driver: .postgres)],
                policy: ProtectionPolicy(protection(level), softDeletionConfirms: false),
                target: WriteTarget(sessionID: UUID(), connectionName: "c", databaseName: nil, driver: .postgres)
            )
            #expect([asked].filter { $0 != .safe } == expected)
        }
        for kind in [DataSourceKind.document, .vector, .search] {
            let session = GateTestSessions.dataSource(GateTestDataSourceConnection(), protection: protection(level), kind: kind)
            let changes: [(DataSourceChangeSet, [DangerLevel])] = [
                (.insert(collection: "c", document: .object([("name", .string("ann"))])), insert),
                (.delete(collection: "c", id: .string("1")), delete),
            ]
            for (change, expected) in changes {
                let presenter = GateTestPrompter(.approve)
                _ = await DataSourceWriteGate.apply([change], on: session, presenter: presenter)
                #expect(presenter.levels == expected, "\(kind)")
            }
        }
        let session = GateTestSessions.keyValue(GateTestKeyValueConnection(), protection: protection(level))
        for (change, expected) in [(.create(key: "k", value: "v", ttl: nil), insert), (.delete(key: "k"), delete)] as [(KeyValueChangeSet, [DangerLevel])] {
            let presenter = GateTestPrompter(.approve)
            _ = await KeyValueWriteGate.apply(change, on: session, presenter: presenter)
            #expect(presenter.levels.count == expected.count)
        }
    }

    @Test func theReviewIsShownAtNever() async throws {
        try await SQLiteGridFixture.with(Self.setup, protection: protection(.never)) { fixture in
            let grid = try await fixture.openTable()
            grid.stageDeleteRows([0])
            grid.openReview(session: fixture.session)
            let review = try #require(grid.staging.review)
            #expect(review.statements.count == 1)
            #expect(review.question == nil)
            #expect(review.canCommit)
        }
    }

    @Test func theReviewAsksOnceBeforeEveryWrite() async throws {
        try await SQLiteGridFixture.with(Self.setup, protection: protection(.everyWrite)) { fixture in
            let grid = try await fixture.openTable()
            grid.stageEdit(row: 0, column: 1, text: "changed")
            grid.stageEdit(row: 1, column: 1, text: "changed")
            grid.openReview(session: fixture.session)
            let review = try #require(grid.staging.review)
            #expect(review.level == .confirm(.batch(count: 2)))
            #expect(review.expectedName == nil)
            #expect(try await fixture.behindTheGrid("SELECT name FROM t ORDER BY id") == [[.text("one")], [.text("two")]])
            await review.commit()?.value
            #expect(try await fixture.behindTheGrid("SELECT name FROM t ORDER BY id") == [[.text("changed")], [.text("changed")]])
        }
    }

    /// A question that reached the sheet with an older answer is declined.
    @Test func aLevelRaisedWhileTheReviewIsOpenSendsNothingAndKeepsTheEdits() async throws {
        try await SQLiteGridFixture.with(Self.setup, protection: protection(.never)) { fixture in
            let grid = try await fixture.openTable()
            grid.stageEdit(row: 0, column: 1, text: "changed")
            grid.openReview(session: fixture.session)
            let review = try #require(grid.staging.review)
            fixture.session.tightenProtection(by: protection(.everyWrite))
            await review.commit()?.value
            #expect(review.error != nil)
            #expect(review.level == .confirm(.write))
            #expect(grid.pendingCount == 1)
            #expect(try await fixture.behindTheGrid("SELECT name FROM t WHERE id = 1") == [[.text("one")]])
        }
    }

    @Test func theQuestionLeadsToTheSettingsOfItsConnection() async throws {
        DriverRegistry.register(SQLiteDriver.self)
        let file = TemporaryStoreFile(), database = TemporaryStoreFile()
        defer { file.remove(); database.remove() }
        FileManager.default.createFile(atPath: database.path, contents: nil)
        let workspace = try WorkspaceViewModel(storePath: file.path)
        let saved = ConnectionProfile(driverID: "sqlite", name: "Shop", filePath: database.path)
        workspace.save(profile: saved, secrets: ConnectionSecrets())
        await workspace.connect(profile: saved)
        let session = try #require(workspace.session)
        #expect(WorkspaceViewModel.protectionEditor(ofSession: UUID()) == nil)
        let open = try #require(WorkspaceViewModel.protectionEditor(ofSession: session.id))
        open()
        #expect(workspace.protectionToEdit?.id == saved.id)
        workspace.disconnect()
    }

    @Test func eachLevelIsNamed() {
        let protections = WriteConfirmation.allCases.map { ConnectionProtection(confirmation: $0) } + [ConnectionProtection(isProduction: true)]
        #expect(Set(protections.map(AlertWritePrompter.levelText)).count == 4)
    }
}
