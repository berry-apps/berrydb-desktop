import BerryCore
import BerryDriverKit
import Foundation
import Testing

@testable import BerryUI

private func session(
    _ pid: Int64, _ state: SessionActivityState = .active, user: String = "alice", app: String? = nil,
    client: String? = nil, query: String = "SELECT 1", running: Double? = nil, open: Double? = nil,
    waits: Bool = false, role: OwnSessionRole? = nil
) -> SessionEntry {
    SessionEntry(SessionSnapshot(
        key: ServerSessionKey(id: ServerSessionID(pid), start: nil), user: user, database: "shop", clientAddress: client,
        application: app, state: state, rawState: "\(state)", query: query, statementAge: running.map { .seconds($0) },
        transactionAge: open.map { .seconds($0) }, waitsForLock: waits, ownRole: role
    ))
}

@Suite("Session arrangement")
struct SessionArrangementTests {
    private func pids(_ arrangement: SessionArrangement) -> [String] {
        arrangement.groups.flatMap(\.entries).map(\.session.id.text)
    }

    /// The age of an idle session's last statement says nothing about it.
    @Test func whatNeedsAttentionComesFirstAndTheRestIsCounted() {
        let entries = [
            session(1, .idle, running: 90000), session(2, .active, running: 5), session(3, .idleInTransaction, running: 1, open: 400),
            session(4, .waiting, running: 30, waits: true), session(5, .background), session(6, .background, waits: true),
            session(7, .undoing), session(8, .idle, role: .main),
        ]
        let shown = SessionArrangement(entries, options: .init())
        #expect(pids(shown) == ["3", "4", "2", "6", "7"])
        #expect(shown.hidden.idle == 2 && shown.hidden.serverProcesses == 1)
        #expect(shown.shownCount + shown.hidden.count == entries.count)

        let all = SessionArrangement(entries, options: .init(scope: .all))
        #expect(all.hidden.count == 0)
        #expect(pids(all).prefix(5) == ["3", "4", "2", "6", "7"])
        #expect(pids(all).count == entries.count)
    }

    @Test func everyHiddenSessionIsCountedOnce() {
        let entries = [
            session(1, .idle, role: .main), session(2, role: .monitor), session(3, query: "DELETE FROM orders"), session(4), session(5, .idle),
        ]
        let shown = SessionArrangement(entries, options: .init(hidesOwn: true, search: " Orders "))
        #expect(pids(shown) == ["3"])
        #expect(shown.hidden == .init(idle: 1, own: 2, unmatched: 1))
        #expect(shown.total == 5)
    }

    /// The server lists the session but not what it does.
    @Test func aConcealedSessionIsNotSaidToBeIdle() {
        let concealed = SessionEntry(
            SessionSnapshot(
                key: .init(id: .init(9), start: nil), user: "bob", database: "", state: .unknown, rawState: "",
                query: "<insufficient privilege>"
            ), access: ActivityAccess(missingViewPrivilege: "pg_read_all_stats")
        )
        #expect(SessionArrangement([concealed], options: .init()).hidden == .init(concealed: 1))
    }

    @Test func aSearchFindsNoPassword() {
        let entry = session(1, query: "ALTER ROLE bob PASSWORD 'tiger'")
        #expect(!entry.statement.contains("tiger"))
        #expect(SessionArrangement([entry], options: .init(search: "tiger")).shownCount == 0)
        #expect(SessionArrangement([entry], options: .init(search: "alter role")).shownCount == 1)
        #expect(!SessionColumn.statement.text(of: entry).contains("tiger"))
    }

    @Test func everyColumnSortsAndWhatHasNoValueComesLast() {
        let entries = [
            session(10, user: "bob", running: 5), session(9, .idleInTransaction, user: "Alice", open: 7), session(100, user: "carol", running: 60),
        ]
        func sorted(_ column: SessionColumn, _ ascending: Bool) -> [String] {
            pids(SessionArrangement(entries, options: .init(order: .init(column: column, ascending: ascending))))
        }
        #expect(sorted(.session, true) == ["9", "10", "100"])
        #expect(sorted(.running, false) == ["100", "10", "9"])
        #expect(sorted(.running, true) == ["10", "100", "9"])
        #expect(sorted(.transaction, true).first == "9")
        #expect(sorted(.user, true) == ["9", "10", "100"])
        for column in SessionColumn.allCases { #expect(Set(sorted(column, false)) == ["9", "10", "100"]) }
    }

    /// MySQL gives each connection of one client another port.
    @Test func groupsKeepTheOrderAndNameWhatIsNotReported() {
        let entries = [
            session(1, app: "web", client: "10.0.0.5:5001", running: 10), session(2, client: "10.0.0.5:5002", running: 90),
            session(3, app: "web", running: 50),
        ]
        let byApplication = SessionArrangement(entries, options: .init(grouping: .application))
        #expect(byApplication.groups.map(\.title) == [L("Not reported"), "web"])
        #expect(byApplication.groups.last?.entries.map(\.session.id.text) == ["3", "1"])
        let byClient = SessionArrangement(entries, options: .init(grouping: .client))
        #expect(byClient.groups.map(\.title) == ["10.0.0.5", L("Not reported")])
        // The colons of an IPv6 address are no port.
        for address in ["::1", "fe80::1", "db.internal"] {
            #expect(SessionGrouping.client.value(of: session(1, client: address).session) == address)
        }
    }

    @Test func theSelectedSessionStaysWhateverItDoes() {
        let idle = session(1, .idle)
        let kept = SessionArrangement([idle, session(2)], keeping: idle.session.key, options: .init(search: "nothing"))
        #expect(pids(kept) == ["1"])
        #expect(kept.hidden.count == 1)
        let ended = SessionArrangement([session(2)], keeping: idle.session.key, ended: idle, options: .init())
        #expect(pids(ended) == ["2", "1"])
        #expect(ended.total == 1 && ended.shownCount == 1)
    }

    /// A refresh brings sessions that sort before the selected one. It
    /// stays where it is, and so do the groups; a new group comes last.
    @Test func aRefreshHoldsTheSelectedSessionAndTheGroups() {
        let options = SessionArrangement.Options(grouping: .user)
        let first = SessionArrangement(
            [session(1, running: 9), session(2, running: 8), session(3, user: "bob", running: 7), session(4, running: 6)],
            keeping: session(2).session.key, options: options
        )
        let entries = [
            session(9, user: "carol", running: 90), session(8, running: 80), session(3, user: "bob", running: 70), session(1, running: 9),
            session(2, running: 8), session(4, running: 6),
        ]
        let refreshed = SessionArrangement(entries, keeping: session(2).session.key, options: options, after: first)
        #expect(refreshed.groups.map(\.title) == ["alice", "bob", "carol"])
        #expect(refreshed.groups.map { $0.entries.map(\.session.id.text) } == [["8", "2", "1", "4"], ["3"], ["9"]])
        // The others make room when there are fewer of them.
        let fewer = SessionArrangement([session(4, running: 6), session(2, running: 1)], keeping: session(4).session.key, options: options, after: refreshed)
        #expect(pids(fewer) == ["2", "4"])
        // Asked for anew, the order is the one that was chosen.
        #expect(SessionArrangement(entries, keeping: session(2).session.key, options: options).groups.first?.title == "carol")
    }

    @Test func longOnesAreMarked() {
        #expect(session(1, running: 61).isRunningLong && !session(1, running: 60).isRunningLong)
        #expect(!session(1, .idle, running: 600).isRunningLong)
        #expect(session(1, .idleInTransaction, open: 301).isIdleInTransactionLong)
        #expect(!session(1, .active, open: 301).isIdleInTransactionLong)
        #expect(ProcessListText.age(.seconds(7265)) == ProcessListText.age(.seconds(7300)))
    }

    /// Typing in the search and clicking a column must not stall the app.
    /// The bound is far above what it takes, for a machine under load.
    @Test func fiveThousandSessionsAreArrangedQuickly() {
        // In steps with their types: Swift 6.1 gives up on it as one expression.
        let entries = (0..<5000).map { (number: Int) -> SessionEntry in
            let state: SessionActivityState = number % 3 == 0 ? .idle : .active
            let query = "UPDATE t SET v = \(number) WHERE id = \(number)"
            return session(Int64(number), state, app: "app \(number % 40)", query: query, running: Double(number % 997))
        }
        let clock = ContinuousClock()
        for column in [SessionColumn.statement, .running] {
            let took = clock.measure {
                let shown = SessionArrangement(
                    entries, options: .init(scope: .all, search: "update", order: .init(column: column, ascending: true), grouping: .application)
                )
                #expect(shown.shownCount == 5000)
            }
            #expect(took < .seconds(2), "\(column): \(took)")
        }
    }
}
