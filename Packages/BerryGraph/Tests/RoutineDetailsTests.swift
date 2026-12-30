import BerryDriverKit
import BerryDriverTestKit
import Foundation
import Testing

@testable import BerryGraph

/// The details of a catalog that is held in memory and was read without them.
@Suite("Details of routines in memory")
struct RoutineDetailsTests {
    typealias Merge = RoutineMergeTests

    private let one = Merge.routine("one"), two = Merge.routine("two")

    private func catalog(of server: ScriptedRoutines) -> SessionCatalog {
        SessionCatalog(introspector: server, connection: RecordedConnection(), engine: .sqlserver, version: "16")
    }

    private func read(_ server: ScriptedRoutines, details: Bool) async throws -> RoutineCatalog {
        try await RoutineCatalog.read(on: catalog(of: server), scope: .allUserSchemas, details: details) { _ in }
    }

    /// Those that were asked for their details, in this order.
    private func asked(_ server: ScriptedReferences) -> [[RoutineID]] { server.calls.filter { $0.name == "details" }.map(\.routines) }

    @Test func onlyTheMissingDetailsAreAskedFor() async throws {
        let server = ScriptedReferences(), total = Merge.routine("total", .function), sealed = Merge.routine("sealed")
        let view = TableRef(database: "dbo", name: "totals")
        server.addTable("orders")
        server.objects.append(SchemaObjectSummary(ref: view, kind: .view, fingerprint: nil))
        server.rules = [view: TableRules(viewText: "CREATE VIEW dbo.totals AS SELECT dbo.total(id) AS t FROM dbo.orders")]
        server.sources = [ViewSources(view: view, sources: [TableRef(database: "dbo", name: "orders")])]
        server.put(one, "CREATE PROCEDURE dbo.one AS DELETE FROM dbo.orders")
        server.put(total, "CREATE FUNCTION dbo.total(@id int) RETURNS int AS BEGIN RETURN 1 END")
        server.put(sealed, RoutineText(form: .statement, gap: .encrypted))
        server.details = [one: RoutineUses(uses: [Merge.server(.routine(total), .calls)], gaps: [])]

        let before = try await read(server, details: false)
        #expect(before.detailsNotRead == [one, total])
        server.forgetCalls()
        let steps = Heard()
        let after = try await before.addingDetails(on: catalog(of: server)) { steps.add("\($0)") }
        #expect(server.calls == [.init(name: "details", routines: [one]), .init(name: "details", routines: [total])])
        #expect(steps.texts == (0...2).map { "\(RoutineCatalog.Step.details(done: $0, total: 2))" })

        #expect(after.detailsNotRead.isEmpty && after.readAt == before.readAt)
        #expect(after.routines.map(\.text?.text) == before.routines.map(\.text?.text))
        // The same as when all is read at once.
        let whole = try await read(server, details: true)
        #expect(after.routines.map(\.callers) == whole.routines.map(\.callers))
        #expect(Array(after.routines.map(\.uses).prefix(2)) == Array(whole.routines.map(\.uses).prefix(2)))
        #expect(after.routines[1].callers == [.routine(one), .view(view)])
        #expect(after.viewSources.map(\.view) == [view])
    }

    /// The text tells already that there are other procedures of the same name
    /// with a number, and the uses have the gap without the details.
    @Test func whatTheTextToldIsNotAskedForAgain() async throws {
        let server = ScriptedReferences(), sealed = Merge.routine("sealed")
        server.put(one, RoutineText(text: "CREATE PROCEDURE dbo.one AS SELECT 1", form: .statement, gap: .notGiven))
        server.put(two, "CREATE PROCEDURE dbo.two AS SELECT 1")
        server.put(sealed, RoutineText(form: .statement, gap: .encrypted))
        let catalog = try await read(server, details: true)
        #expect(Set(asked(server).joined()) == [one, two, sealed] && server.knownTexts == [one, two])
        #expect(catalog.routines.first { $0.id == one }?.uses.gaps == [.notGiven])
    }

    /// A routine that calls one with a gap has a gap for as long as that one.
    @Test func theGapOfACallerEndsWithTheOther() async throws {
        let server = ScriptedReferences()
        server.put(one, "CREATE PROCEDURE dbo.one AS SELECT 1")
        server.put(two, "CREATE PROCEDURE dbo.two AS SELECT 1")
        server.details = [
            one: RoutineUses(uses: [Merge.server(.routine(two), .calls)], gaps: []), two: RoutineUses(uses: [], gaps: [.locked]),
        ]
        let before = try await read(server, details: true)
        #expect(before.detailsNotRead == [two] && before.notReadInFull == 2)
        server.details[two] = nil
        server.forgetCalls()
        let after = try await before.addingDetails(on: catalog(of: server)) { _ in }
        #expect(asked(server) == [[two]])
        #expect(after.notReadInFull == 0 && after.detailsNotRead.isEmpty)
    }

    /// The number of statements that a person is told would else never fall.
    @Test func whatWasRefusedIsNotCountedAgain() async throws {
        let server = ScriptedReferences()
        server.put(one, "CREATE PROCEDURE dbo.one AS SELECT 1")
        server.detailError = ServerRefusal.right()
        let before = try await read(server, details: true)
        #expect(before.withoutDetails == [one] && before.detailsNotRead.isEmpty)
        server.forgetCalls()
        let after = try await before.addingDetails(on: catalog(of: server)) { _ in }
        #expect(server.calls.isEmpty && after.withoutDetails == [one])
    }

    /// The caller keeps the catalog that it had.
    @Test func aLostConnectionEndsTheReading() async throws {
        let server = ScriptedReferences()
        server.put(one, "CREATE PROCEDURE dbo.one AS SELECT 1")
        let before = try await read(server, details: false)
        server.detailError = DriverError.connectionLost("gone")
        await #expect(throws: DriverError.self) { _ = try await before.addingDetails(on: catalog(of: server)) { _ in } }
    }

    // MARK: An early end

    /// The statement that runs does not end with its cancellation here, as on a
    /// server that sends nothing.
    @Test func anEarlyEndKeepsWhatWasRead() async throws {
        let server = ScriptedReferences(), three = Merge.routine("three"), connection = RecordedConnection()
        for id in [one, two, three] { server.put(id, "CREATE PROCEDURE dbo.\(id.name) AS SELECT 1") }
        server.details = [one: RoutineUses(uses: [Merge.server(.routine(three), .calls)], gaps: [])]
        let before = try await read(server, details: false)
        server.forgetCalls()
        server.opensScopes = true
        let reached = Gate(), held = Gate(), waiting = two
        server.onCall = { call in
            guard call == .init(name: "details", routines: [waiting]) else { return }
            await reached.open()
            await held.wait()
        }
        let catalog = SessionCatalog(introspector: server, connection: connection, engine: .sqlserver, version: "16")
        let after = try await within { try await before.addingDetails(on: catalog, until: { await reached.wait() }, progress: { _ in }) }

        #expect(after.detailsNotRead == [two, three] && after.withoutDetails == [two, three])
        #expect(after.routines[2].callers == [.routine(one)])
        #expect(connection.cancelRequests == 1)
        await held.open()
        try await waitUntil { server.endedScopes.count == 2 }
        // Long enough for a loop that goes on to ask for the next one.
        try await Task.sleep(for: .milliseconds(20))
        #expect(asked(server) == [[one], [two]])
    }

    @Test func withoutAnEarlyEndAllIsRead() async throws {
        let server = ScriptedReferences()
        for id in [one, two] { server.put(id, "CREATE PROCEDURE dbo.\(id.name) AS SELECT 1") }
        let before = try await read(server, details: false), steps = Heard(), ended = Gate()
        let catalog = self.catalog(of: server)
        let after = try await within {
            try await before.addingDetails(on: catalog, until: {
                try? await Task.sleep(for: .seconds(600))
                await ended.open()
            }, progress: { steps.add("\($0)") })
        }
        #expect(after.detailsNotRead.isEmpty && after.notReadInFull == 0)
        #expect(steps.texts == (0...2).map { "\(RoutineCatalog.Step.details(done: $0, total: 2))" })
        try await within { await ended.wait() }
    }

    /// The last step would say that all was read.
    @Test func noStepFollowsAnEarlyEnd() async throws {
        let server = ScriptedReferences()
        server.put(one, "CREATE PROCEDURE dbo.one AS SELECT 1")
        let before = try await read(server, details: false), steps = Heard(), reached = Gate(), held = Gate()
        server.opensScopes = true
        server.onCall = { _ in
            await reached.open()
            await held.wait()
        }
        let catalog = self.catalog(of: server)
        let after = try await within {
            try await before.addingDetails(on: catalog, until: { await reached.wait() }, progress: { steps.add("\($0)") })
        }
        #expect(after.detailsNotRead == [one])
        await held.open()
        try await waitUntil { server.endedScopes.count == 1 }
        // Long enough for the end of the loop.
        try await Task.sleep(for: .milliseconds(20))
        #expect(steps.texts == ["\(RoutineCatalog.Step.details(done: 0, total: 1))"])
    }

    /// A screen can still show a step when the reading ends.
    @Test func noQuestionFollowsAnEarlyEnd() async throws {
        let server = ScriptedReferences()
        server.put(one, "CREATE PROCEDURE dbo.one AS SELECT 1")
        let before = try await read(server, details: false), reached = Gate(), held = Gate(), shown = Gate()
        server.forgetCalls()
        let catalog = self.catalog(of: server)
        let after = try await within {
            try await before.addingDetails(on: catalog, until: { await reached.wait() }, progress: { _ in
                await reached.open()
                await held.wait()
                await shown.open()
            })
        }
        #expect(after.detailsNotRead == [one])
        await held.open()
        try await within { await shown.wait() }
        // Long enough for a question to be sent.
        try await Task.sleep(for: .milliseconds(20))
        #expect(server.calls.isEmpty)
    }

    /// What tells that it is enough can end with the same cancel. Which of the
    /// two ends first is left to the tasks.
    @Test(arguments: [true, false])
    func aCancelIsNoEarlyEnd(endsBoth: Bool) async throws {
        let server = ScriptedReferences()
        server.put(one, "CREATE PROCEDURE dbo.one AS SELECT 1")
        let before = try await read(server, details: false), reached = Gate(), held = Gate(), enough = Gate()
        server.onCall = { _ in
            await reached.open()
            await held.wait()
        }
        let catalog = self.catalog(of: server)
        let caller = Task {
            try await withTaskCancellationHandler {
                try await before.addingDetails(on: catalog, until: { await enough.wait() }, progress: { _ in })
            } onCancel: {
                if endsBoth { Task { await enough.open() } }
            }
        }
        try await within { await reached.wait() }
        caller.cancel()
        await #expect(throws: CancellationError.self) { _ = try await within { try await caller.value } }
        await held.open()
        await enough.open()
    }

    @Test func aLostConnectionIsNoEarlyEnd() async throws {
        let server = ScriptedReferences()
        server.put(one, "CREATE PROCEDURE dbo.one AS SELECT 1")
        let before = try await read(server, details: false)
        server.detailError = DriverError.connectionLost("gone")
        let catalog = self.catalog(of: server)
        await #expect(throws: DriverError.self) {
            _ = try await before.addingDetails(on: catalog, until: { try? await Task.sleep(for: .seconds(600)) }, progress: { _ in })
        }
    }
}
