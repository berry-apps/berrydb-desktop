import BerryDriverKit
import Foundation
import Testing

@testable import BerryCore
@testable import BerryUI

/// The Processes view on a server that lists operations in place of
/// sessions.
@MainActor
@Suite("Operation list", .timeLimit(.minutes(5)))
struct OperationListTests {
    nonisolated static func operation(
        _ id: Int64, _ state: SessionActivityState = .active, kind: String = "query", user: String = "shop_app", app: String = "checkout",
        collection: String = "orders", query: String = #"{ "find": "orders", "filter": { "note": "late" } }"#, running: Double = 42,
        waits: Bool = false, readsAll: Bool? = true, plan: String? = nil, isIndexBuild: Bool = false, goesOn: Bool = false, progress: Double? = nil,
        role: OwnSessionRole? = nil
    ) -> SessionSnapshot {
        let detail = OperationDetail(
            collection: collection, readsWholeCollection: readsAll, planSummary: plan, isIndexBuild: isIndexBuild, mayGoOnOnShards: goesOn
        )
        return SessionSnapshot(
            key: ServerSessionKey(id: ServerSessionID(id), start: "31"), user: user, database: "shop", clientAddress: "10.0.4.17:50122",
            application: app, state: state, rawState: kind, query: query, statementAge: .seconds(running), wait: waits ? "lock" : nil,
            waitsForLock: waits, progress: ActivityProgress(percent: progress, step: progress == nil ? nil : "Index Build: scanning collection"),
            ownRole: role, operation: detail
        )
    }

    /// Answers with `lists` one after the other, the last one for good.
    @MainActor
    final class Server {
        var lists: [[SessionSnapshot]]
        var access = ActivityAccess()
        var failure: (any Error)?
        var sent: [ServerSessionID] = []

        init(_ lists: [SessionSnapshot]...) { self.lists = lists }

        func loadedModel() async -> ProcessListModel {
            let model = ProcessListModel(
                activity: nil, listsOperations: true,
                load: { _ in
                    if let failure = self.failure { throw failure }
                    let sessions = self.lists.count > 1 ? self.lists.removeFirst() : self.lists[0]
                    return ServerActivityListing(sessions: sessions, access: self.access, connectionID: UUID())
                },
                send: { _, target, _ in
                    self.sent.append(target.id)
                    return .sent
                },
                pause: { _ in }
            )
            model.appear()
            await model.waitForLoad()
            return model
        }
    }

    @Test func anOperationCanBeStoppedAndNotEnded() async {
        let find = Self.operation(4242), build = Self.operation(4243, isIndexBuild: true)
        let internalWork = Self.operation(4244, .background), own = Self.operation(4245, role: .main)
        let model = await Server([find, build, internalWork, own]).loadedModel()
        #expect(model.actions == [.cancelStatement])
        #expect(model.scopes == [.attention, .all])
        #expect(model.canSend(.cancelStatement, to: find))
        #expect(!model.canSend(.endSession, to: find))
        for other in [build, internalWork, own] { #expect(!model.canSend(.cancelStatement, to: other)) }
        #expect(!model.showsPlans)
    }

    /// The request was taken, the operation goes on to a point where it can
    /// stop, and then it is gone.
    @Test func aStoppedOperationIsFollowedUntilItIsGone() async throws {
        let find = Self.operation(4242)
        let server = Server([find], [find], [Self.operation(4242, .ending)], [])
        let model = await server.loadedModel()
        model.selection = find.key
        await model.send(.cancelStatement, to: find)
        #expect(server.sent == [find.id])
        #expect(model.progress[find.key] == .cancelled)
        let gone = try #require(model.ended)
        let status = try #require(ProcessListText.status(of: gone.session, isEnded: true, model.progress[find.key]))
        #expect(ProcessListText.label(for: status, of: find) == L("Stopped"))
    }

    @Test func oneThatIsStillThereSaysSo() {
        func progress(_ now: SessionSnapshot?, isLate: Bool) -> SessionActionProgress {
            ProcessListModel.progress(of: .cancelStatement, on: Self.operation(4242), now: now, isLate: isLate)
        }
        #expect(progress(Self.operation(4242, .ending), isLate: false) == .underWay(.cancelStatement))
        #expect(progress(Self.operation(4242, .ending), isLate: true) == .still(.cancelStatement))
        #expect(progress(nil, isLate: false) == .cancelled)
    }

    @Test func theListSaysWhatIsReadAndWhatIsWaitedFor() {
        let entry = SessionEntry(Self.operation(4242, .waiting, waits: true))
        #expect(SessionColumn.collection.text(of: entry) == "shop.orders")
        #expect(SessionColumn.reads.text(of: entry) == L("Whole collection"))
        #expect(SessionColumn.wait.text(of: entry) == L("a lock"))
        #expect(SessionColumn.running.text(of: entry) == ProcessListText.age(.seconds(42)))
        let spoken = ProcessListText.spoken(entry, progress: nil)
        for words in ["shop.orders", L("Reads the whole collection"), L("Waits for a lock"), L("Operation \("4242")")] {
            #expect(spoken.contains(words), "\(words)")
        }
        // An index and no answer are not the same.
        #expect(SessionColumn.reads.text(of: SessionEntry(Self.operation(1, readsAll: nil))) == L("Not reported"))
        #expect(SessionColumn.reads.text(of: SessionEntry(Self.operation(1, readsAll: false, plan: "IXSCAN { note: 1 }"))) == "IXSCAN { note: 1 }")
        #expect(SessionColumn.reads.text(of: SessionEntry(ProcessListStateTests.session(1))).isEmpty)
        // The new columns are those of operations only.
        #expect(!SessionColumn.ofList.contains(.collection) && !SessionColumn.ofBlocking.contains(.reads))
    }

    /// A write a router passed on goes on at the shards.
    @Test func theQuestionWarnsOfTheShards() {
        let warning = L("This may be a write on a sharded cluster. It stops at the router the app is connected to; the shards may go on with it.")
        #expect(AlertWritePrompter.lines(about: Self.operation(1, goesOn: true), .cancelStatement).contains(warning))
        #expect(!AlertWritePrompter.lines(about: Self.operation(1), .cancelStatement).contains(warning))
        #expect(AlertWritePrompter.lines(about: Self.operation(1), .cancelStatement).first?.contains("shop.orders") == true)
    }
}

/// Pictures of the view, written only when `BERRYDB_PICTURES` names a folder.
@MainActor
@Suite("Operation list pictures", .enabled(if: ViewSnapshot.folder != nil), .serialized)
struct OperationListPictures {
    private static let busy: [SessionSnapshot] = [
        OperationListTests.operation(918_204),
        OperationListTests.operation(
            918_377, .waiting, kind: "update", app: "nightly load", collection: "stock",
            query: #"{ "q": { "sku": "A-17" }, "u": { "$set": { "count": 4 } } }"#, running: 7, waits: true, readsAll: false, plan: "IXSCAN { sku: 1 }"
        ),
        OperationListTests.operation(
            917_002, kind: "command", user: "alice", app: "mongosh", collection: "events", query: #"{ "createIndexes": "events" }"#,
            running: 372, readsAll: nil, isIndexBuild: true, progress: 41
        ),
        OperationListTests.operation(918_400, user: "alice", app: "BerryDB", running: 1, readsAll: false, plan: "IDHACK", role: .main),
        OperationListTests.operation(12, .background, kind: "getmore", user: "__system", app: "", collection: "", query: "", readsAll: nil),
    ]

    private func write(
        _ name: String, _ sessions: [SessionSnapshot], width: CGFloat = 1000, access: ActivityAccess = ActivityAccess(),
        failure: (any Error)? = nil, prepare: (ProcessListModel) -> Void = { _ in }
    ) async throws {
        let server = OperationListTests.Server(sessions)
        server.access = access
        server.failure = failure
        let model = await server.loadedModel()
        prepare(model)
        try await ViewSnapshot.write(
            "operations-\(name)", size: CGSize(width: width, height: 560), settle: .milliseconds(400),
            ProcessListView(model: model, onClose: {})
        )
    }

    @Test func operations() async throws {
        try await write("running", Self.busy) { $0.selection = Self.busy[0].key }
        try await write("index-build", Self.busy) { $0.selection = Self.busy[2].key }
        try await write("narrow", Self.busy, width: 420) { $0.selection = Self.busy[0].key }
        try await write("grouped", Self.busy) {
            $0.options.grouping = .application
            $0.options.scope = .all
        }
        try await write("none", [Self.busy[4]])
        try await write("limited", [Self.busy[3]], access: ActivityAccess(missingViewPrivilege: "inprog", leavesOutSessions: true))
        try await write("refused", [], failure: DriverError.queryFailed(message: "$currentOp: not allowed or the syntax is incorrect", code: 8000))
    }
}
