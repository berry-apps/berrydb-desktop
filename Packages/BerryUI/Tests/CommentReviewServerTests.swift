import BerryCredentials
import BerryDriverKit
import BerryDriverMySQL
import BerryDriverPostgres
import BerryDriverTestKit
import BerryStore
import Foundation
import Testing

@testable import BerryCore
@testable import BerryGraph
@testable import BerryUI

/// What is left of names and comments after a run on a server: PostgreSQL
/// undoes comments with a transaction, MySQL and MariaDB save each statement.
@MainActor
@Suite("Comment review on servers", .serialized)
struct CommentReviewServerTests {
    /// - Parameters:
    ///   - setup: run by the account of the server, like `cleanup`.
    ///   - login: who the workspace connects as, with the password of the
    ///     server.
    private func withWorkspace(
        _ driver: any DatabaseDriver.Type, _ server: TestServer, database: String?, login: String? = nil, setup: [String], cleanup: [String],
        _ body: (WorkspaceViewModel, SchemaAnnotations) async throws -> Void
    ) async throws {
        DriverRegistry.register(driver)
        let owner = try await driver.init().connect(ConnectionConfig(
            driver: driver.id, name: "setup", host: server.host, port: server.port, username: server.username,
            password: server.password, database: server.database
        ))
        func run(_ sql: String) async throws { for try await _ in owner.execute(sql) {} }
        let store = TemporaryStoreFile()
        var failure: (any Error)?
        do {
            for sql in setup { try await run(sql) }
            let workspace = try WorkspaceViewModel(storePath: store.path)
            // As in `WorkspaceCurrentDatabaseTests`: closing the connection of
            // the schema graph while it reads stops a debug build.
            workspace.intelligenceEntitled = false
            let password = server.password
            workspace.secretReader = { kind, _ in kind == .database ? password : nil }
            let profile = ConnectionProfile(
                driverID: driver.id.rawValue, name: "comments", host: server.host, port: server.port,
                username: login ?? server.username, database: database ?? server.database
            )
            workspace.save(profile: profile, secrets: ConnectionSecrets())
            await workspace.connect(profile: profile)
            do {
                try #require(workspace.session != nil, "\(workspace.errorMessage ?? "no session")")
                try await body(workspace, try #require(try await workspace.annotations()))
            } catch {
                failure = error
            }
            workspace.disconnect()
            await workspace.closingGraphWork?.value
        } catch {
            failure = error
        }
        for sql in cleanup { _ = try? await run(sql) }
        await owner.close()
        store.remove()
        if let failure { throw failure }
    }

    /// Confirms a name for each place, beside the comment "Old".
    private func confirm(_ edits: [CommentEdit], in names: SchemaAnnotations) throws {
        let seen = AnnotationFacts(comment: AnnotationFacts.mark(ofComment: "Old"))
        let texts = edits.map { SchemaAnnotations.Edit(place: $0.place, field: .displayName, value: "Name", former: nil) }
        let facts = Dictionary(uniqueKeysWithValues: edits.map { ($0.place, seen) })
        #expect(try names.confirm(texts, by: "An", seen: facts, at: ObjectSamples.day).isEmpty)
    }

    /// Whether the name at the place counts as confirmed beside `comment`.
    private func isConfirmed(_ edit: CommentEdit, beside comment: String, in names: SchemaAnnotations) throws -> Bool {
        try names.all().first { $0.place == edit.place }?.seen?.comment == AnnotationFacts.mark(ofComment: comment)
    }

    private func opened(_ edits: [CommentEdit], in workspace: WorkspaceViewModel, _ saved: @escaping @MainActor ([CommentEdit]) -> Void) async throws
        -> ReviewChangesSheetModel {
        try await workspace.reviewComments(edits, onApplied: saved)
        guard case .reviewing(let model)? = workspace.annotationSheet else { throw DriverError.unsupported("no review opened") }
        return model
    }

    /// A ROLLBACK brings the old comment back, and then the name stands
    /// beside that one again.
    @Test(.enabled(if: !TestServer.postgresFamily.isEmpty), arguments: TestServer.postgresFamily)
    func namesFollowOnlyWhatWasCommitted(server: TestServer) async throws {
        let schema = "berry_comments_\(UUID().uuidString.prefix(8).lowercased())"
        let edit = CommentEdit(object: TableRef(database: schema, name: "orders"), kind: .table, old: "Old", new: "New")
        try await withWorkspace(PostgresDriver.self, server, database: nil, setup: [
            "CREATE SCHEMA \(schema)", "CREATE TABLE \(schema).orders (id int)", "COMMENT ON TABLE \(schema).orders IS 'Old'",
        ], cleanup: ["DROP SCHEMA IF EXISTS \(schema) CASCADE"]) { workspace, names in
            let session = try #require(workspace.session)
            try confirm([edit], in: names)
            for isCommitted in [false, true] {
                #expect(await workspace.transaction.begin(session: session))
                var saved: [CommentEdit] = []
                let review = try await opened([edit], in: workspace) { saved += $0 }
                await review.commit()?.value
                // Until its end nobody can say that it is saved.
                #expect(review.error == nil && saved.isEmpty)
                #expect(try isConfirmed(edit, beside: "Old", in: names) && workspace.uncommittedChanges.count == 1)

                let isEnded = isCommitted
                    ? await workspace.transaction.commit(session: session) : await workspace.transaction.rollback(session: session)
                #expect(isEnded)
                try await GridWindow.untilShown { workspace.uncommittedChanges.isEmpty }
                await workspace.notingChanges?.value
                #expect(try isConfirmed(edit, beside: isCommitted ? "New" : "Old", in: names))
            }
        }
    }

    @Test(.enabled(if: !TestServer.postgresFamily.isEmpty), arguments: TestServer.postgresFamily)
    func namesGoAlongWithARenameThatWasCommitted(server: TestServer) async throws {
        let schema = "berry_renames_\(UUID().uuidString.prefix(8).lowercased())", orders = TableRef(database: schema, name: "orders")
        try await withWorkspace(PostgresDriver.self, server, database: nil, setup: [
            "CREATE SCHEMA \(schema)", "CREATE TABLE \(schema).orders (id int)",
        ], cleanup: ["DROP SCHEMA IF EXISTS \(schema) CASCADE"]) { workspace, names in
            let session = try #require(workspace.session)
            try confirm([CommentEdit(object: orders, kind: .table)], in: names)
            for isCommitted in [false, true] {
                #expect(await workspace.transaction.begin(session: session))
                let design = try await TableDesign.load(orders, from: session.introspector)
                var renamed = design
                renamed.name = "purchases"
                let failure = await workspace.applyAlteration(original: design, edited: renamed)
                #expect(failure == nil && workspace.uncommittedChanges.count == 1)
                #expect(try names.all().map(\.place.object.name) == ["orders"])

                let isEnded = isCommitted
                    ? await workspace.transaction.commit(session: session) : await workspace.transaction.rollback(session: session)
                #expect(isEnded)
                try await GridWindow.untilShown { workspace.uncommittedChanges.isEmpty }
                await workspace.notingChanges?.value
                #expect(try names.all().map(\.place.object.name) == [isCommitted ? "purchases" : "orders"])
            }
        }
    }

    /// The answers to what was found about an index and a check.
    @Test(.enabled(if: !TestServer.postgresFamily.isEmpty), arguments: TestServer.postgresFamily)
    func answersGoAlongWithAnIndexAndACheck(server: TestServer) async throws {
        let schema = "berry_answers_\(UUID().uuidString.prefix(8).lowercased())", orders = TableRef(database: schema, name: "orders")
        try await withWorkspace(PostgresDriver.self, server, database: nil, setup: [
            "CREATE SCHEMA \(schema)", "CREATE TABLE \(schema).orders (id int, CONSTRAINT positive CHECK (id > 0))",
            "CREATE INDEX by_day ON \(schema).orders (id)",
        ], cleanup: ["DROP SCHEMA IF EXISTS \(schema) CASCADE"]) { workspace, names in
            let session = try #require(workspace.session)
            let key = SchemaObjectKey(database: schema, name: "orders", kind: "table")
            let places: [(SchemaAnnotation.Place, Finding.Check)] = [
                (.index("by_day", of: key), .indexIdle), (.constraint("positive", columns: [], of: key), .constraintOff),
            ]
            let answers = places.map { SchemaAnnotations.Edit(place: $0.0, field: .finding($0.1), value: "Known", former: nil) }
            #expect(try names.confirm(answers, by: "An", seen: [:], at: ObjectSamples.day).isEmpty)
            for isCommitted in [false, true] {
                #expect(await workspace.transaction.begin(session: session))
                let design = try await TableDesign.load(orders, from: session.introspector)
                var renamed = design
                for index in renamed.indexes.indices where renamed.indexes[index].name == "by_day" { renamed.indexes[index].name = "by_date" }
                let check = try #require(renamed.checks?.firstIndex { $0.name == "positive" })
                renamed.checks?[check].name = "over_zero"
                let failure = await workspace.applyAlteration(original: design, edited: renamed)
                #expect(failure == nil && workspace.uncommittedChanges.count == 1)

                let isEnded = isCommitted
                    ? await workspace.transaction.commit(session: session) : await workspace.transaction.rollback(session: session)
                #expect(isEnded)
                try await GridWindow.untilShown { workspace.uncommittedChanges.isEmpty }
                await workspace.notingChanges?.value
                #expect(try Set(names.all().compactMap(\.place.column)) == (isCommitted ? ["by_date", "over_zero"] : ["by_day", "positive"]))
            }
        }
    }

    /// The login may change the first table and not the second.
    @Test(.enabled(if: !TestServer.mysqlFamily.isEmpty), arguments: TestServer.mysqlFamily)
    func writingACommentDoesNotMakeAConfirmationOld(server: TestServer) async throws {
        let suffix = UUID().uuidString.prefix(8).lowercased()
        let database = "berry_comments_\(suffix)", login = "berry_login_\(suffix)"
        let first = TableRef(database: database, name: "a"), second = TableRef(database: database, name: "b")
        let edits = [
            CommentEdit(object: first, kind: .table, column: "id", old: "Old", new: "Key"),
            CommentEdit(object: first, kind: .table, column: "note", old: "Old", new: "New"),
            CommentEdit(object: second, kind: .table, old: "Old", new: "New"),
        ]
        try await withWorkspace(MySQLDriver.self, server, database: database, login: login, setup: [
            "CREATE DATABASE \(database)", "CREATE TABLE \(database).a (id int COMMENT 'Old', note text COMMENT 'Old')",
            "CREATE TABLE \(database).b (id int) COMMENT 'Old'", "CREATE USER '\(login)'@'%' IDENTIFIED BY '\(server.password)'",
            "GRANT SELECT ON \(database).* TO '\(login)'@'%'", "GRANT ALTER, CREATE, INSERT ON \(database).a TO '\(login)'@'%'",
        ], cleanup: ["DROP USER IF EXISTS '\(login)'@'%'", "DROP DATABASE IF EXISTS \(database)"]) { workspace, names in
            try confirm(edits, in: names)
            var saved: [CommentEdit] = []
            let review = try await opened(edits, in: workspace) { saved += $0 }
            #expect(review.statements.count == 2)
            #expect(review.notes == [0: "id: Replaces “Old”\nnote: Replaces “Old”", 1: "Replaces “Old”"])

            await review.commit()?.value

            #expect(review.error?.hasPrefix("Your login lacks ALTER ON `\(database)`.`b`.") == true)
            #expect(review.isPartlyApplied && review.partialNote?.hasPrefix("Comments saved: 2 (") == true)
            #expect(saved.map(\.place) == edits.prefix(2).map(\.place) && workspace.annotationSheet != nil)
            #expect(try isConfirmed(edits[0], beside: "Key", in: names) && isConfirmed(edits[1], beside: "New", in: names))
            #expect(try isConfirmed(edits[2], beside: "Old", in: names))
        }
    }

    /// A CHECK on such a column keeps MySQL from writing the comment of any
    /// column in place. MariaDB writes it.
    @Test(
        .enabled(if: !TestServer.mysqlFamily.isEmpty), arguments: TestServer.mysqlFamily.filter { !$0.label.contains("MARIADB") },
        ["day date, CHECK (day > '2000-01-01')", "kind enum('a','b'), CHECK (kind = 'a')"]
    )
    func aNeededCopyIsToldAndCanBeMadeByHand(server: TestServer, checked: String) async throws {
        let database = "berry_comments_\(UUID().uuidString.prefix(8).lowercased())"
        let edit = CommentEdit(object: TableRef(database: database, name: "a"), kind: .table, column: "id", old: "Old", new: "New")
        try await withWorkspace(MySQLDriver.self, server, database: database, setup: [
            "CREATE DATABASE \(database)", "CREATE TABLE \(database).a (id int COMMENT 'Old', \(checked))",
        ], cleanup: ["DROP DATABASE IF EXISTS \(database)"]) { workspace, _ in
            let session = try #require(workspace.session)
            var saved: [CommentEdit] = []
            let review = try await opened([edit], in: workspace) { saved += $0 }
            await review.commit()?.value
            #expect(review.error == CommentText.needsCopy && !review.isPartlyApplied && saved.isEmpty)
            let refused = try await CommentPlan.read([edit], on: session)
            #expect(refused.edits.map(\.old) == ["Old"])

            // What the sentence advises.
            let sql = try #require(refused.statements.first?.sql)
            #expect(sql.contains("ALGORITHM=INPLACE"))
            try await TransactionScope.run(
                [sql.replacingOccurrences(of: "ALGORITHM=INPLACE", with: "ALGORITHM=COPY")], on: session, changesSchema: true
            )
            let written = try await CommentPlan.read([edit], on: session)
            #expect(written.edits.isEmpty && written.refused.isEmpty)
        }
    }
}
