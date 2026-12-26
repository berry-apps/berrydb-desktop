import AppKit
import BerryDriverKit
import Foundation
import Testing

@testable import BerryCore
@testable import BerryUI

/// What the rows of the blocking tree say, in their cells and to VoiceOver.
@MainActor
@Suite("Blocking view")
struct BlockingViewTests {
    private static func id(_ pid: Int64) -> ServerSessionID { ServerSessionID(pid) }

    private static func waiting(_ pid: Int64) -> SessionSnapshot {
        SessionSnapshot(
            key: ServerSessionKey(id: id(pid), start: "1"), user: "shop_app", database: "shop", application: "checkout",
            state: .waiting, rawState: "active", query: "UPDATE orders SET note = 'x'", statementAge: .seconds(12),
            waitsForLock: true
        )
    }

    private static func holder(_ pid: Int64) -> SessionSnapshot {
        SessionSnapshot(
            key: ServerSessionKey(id: id(pid), start: "1"), user: "alice", database: "shop", application: "psql",
            state: .idleInTransaction, rawState: "idle in transaction", query: "UPDATE orders SET status = 'paid'",
            transactionAge: .seconds(842)
        )
    }

    private static func wait(
        _ waiter: Int64, for blocker: Int64, lock: String = "row", object: String? = "public.orders", seconds: Double? = nil
    ) -> LockWait {
        LockWait(waiter: id(waiter), blocker: .session(id(blocker)), object: object, lock: lock, age: seconds.map { .seconds($0) })
    }

    private static func tree(_ waits: [LockWait], sessions: [SessionSnapshot] = []) -> BlockingTree {
        BlockingTree(sessions: sessions, waits: LockWaits(waits))
    }

    @Test func theNoticeCountsTheBlockedAndThoseAtTheTop() {
        let (one, two, three) = (1, 2, 3)
        #expect(ProcessListText.blocked(Self.tree([Self.wait(2, for: 1)])) == L("1 session is blocked by \(one)"))
        let several = Self.tree([Self.wait(2, for: 1), Self.wait(3, for: 2), Self.wait(5, for: 4)])
        #expect(ProcessListText.blocked(several) == L("\(three) sessions are blocked by \(two)"))
        #expect(ProcessListText.blocked(BlockingTree()).isEmpty)
    }

    @Test func aRowSaysWhatItWaitsFor() throws {
        let jam = Self.tree([
            Self.wait(2, for: 1, seconds: 12), Self.wait(3, for: 2, lock: "table", seconds: 75),
            Self.wait(4, for: 2, lock: "", object: nil), Self.wait(5, for: 2, lock: "page", seconds: 3),
            Self.wait(6, for: 2, object: nil), Self.wait(7, for: 2, lock: "table", object: nil),
        ])
        let rows = Dictionary(jam.rows.map { ($0.subject, $0) }) { first, _ in first }
        func waits(_ pid: Int64) throws -> String { ProcessListText.waits(try #require(rows[.session(Self.id(pid))])) }
        let table = "public.orders"
        #expect(try waits(1).isEmpty)
        #expect(try waits(2) == "\(L("a row of \(table)")), \(ProcessListText.age(.seconds(12)))")
        #expect(try waits(3) == "\(L("the table \(table)")), \(ProcessListText.age(.seconds(75)))")
        #expect(try waits(4) == L("a lock"))
        let page = "page"
        #expect(try waits(5) == "\(L("a lock (\(page))")) \(table), \(ProcessListText.age(.seconds(3)))")
        #expect(try waits(6) == L("a row"))
        #expect(try waits(7) == L("a table"))
    }

    @Test func aRowSaysHowManyItBlocksAndForHowLong() throws {
        let jam = Self.tree([Self.wait(2, for: 1, seconds: 12), Self.wait(3, for: 2, seconds: 75), Self.wait(4, for: 2)])
        let longest = ProcessListText.age(.seconds(75))
        #expect(jam.rows.map(ProcessListText.behind) == [
            L("\(ProcessListText.count(3)), up to \(longest)"), L("\(ProcessListText.count(2)), up to \(longest)"), "", "",
        ])
        #expect(ProcessListText.behind(try #require(Self.tree([Self.wait(2, for: 1)]).rows.first)) == ProcessListText.count(1))
        // The sessions behind one that is listed twice are below one of its
        // rows, and the other says so.
        let shared = Self.tree([Self.wait(3, for: 1), Self.wait(3, for: 2), Self.wait(4, for: 3)])
        let repeated = shared.rows.filter(\.isRepeated)
        let again = try #require(repeated.first)
        #expect(repeated.count == 1)
        #expect(ProcessListText.behind(again) == L("\(ProcessListText.count(1)), listed at its other row"))
    }

    @Test func whatIsNoSessionIsNamedAndExplained() {
        let subjects: [BlockingTree.Subject] = [
            .session(Self.id(1)), .concealed(Self.id(1)), .prepared("nightly"), .prepared(nil), .other("latch"), .deadlock(0),
            .hidden, .unreported,
        ]
        for subject in subjects {
            #expect(!ProcessListText.name(of: subject).isEmpty, "\(subject)")
            #expect(!ProcessListText.explanation(of: subject).isEmpty, "\(subject)")
            let symbol = ProcessListText.symbol(of: subject)
            #expect(NSImage(systemSymbolName: symbol, accessibilityDescription: nil) != nil, "\(symbol)")
        }
        #expect(ProcessListText.name(of: .hidden) == L("Hidden by your privileges"))
        #expect(ProcessListText.explanation(of: .prepared("nightly")).contains("nightly"))
        // The server gave no word for it.
        #expect(ProcessListText.explanation(of: .other(nil)).isEmpty)
    }

    @Test func voiceOverHearsTheLevelWhatARowWaitsForAndHowManyItBlocks() throws {
        let sessions = [Self.holder(1), Self.waiting(2), Self.waiting(3)]
        let jam = Self.tree([Self.wait(2, for: 1, seconds: 12), Self.wait(3, for: 2, seconds: 5)], sessions: sessions)
        let entries = sessions.map { SessionEntry($0) }
        let (first, second) = (1, 2)

        let root = ProcessListText.spoken(jam.rows[0], entries[0], level: 1)
        #expect(root.hasPrefix("\(L("Level \(first)")), \(L("blocks \(ProcessListText.behind(jam.rows[0]))")), "))
        #expect(root.hasSuffix(ProcessListText.spoken(entries[0], progress: nil)))

        let middle = ProcessListText.spoken(jam.rows[1], entries[1], level: 2)
        let waited = L("waits for \(ProcessListText.waits(jam.rows[1]))")
        #expect(middle.hasPrefix("\(L("Level \(second)")), \(waited), \(L("blocks \(ProcessListText.behind(jam.rows[1]))")), "))

        let hidden = BlockingTree(sessions: [sessions[1]], waits: LockWaits(missingPrivilege: "PROCESS", isRead: false))
        let top = try #require(hidden.rows.first)
        #expect(ProcessListText.spoken(top, nil, level: 1).hasSuffix(L("Your login may not see who blocks these sessions.")))
    }

    /// The number of a session the login may not see is all there is to
    /// find it by, so its row has it, on screen and for VoiceOver.
    @Test func aConcealedBlockerKeepsItsNumber() throws {
        let access = ActivityAccess(missingViewPrivilege: "PROCESS", leavesOutSessions: true)
        let jam = BlockingTree(sessions: [Self.waiting(2)], waits: LockWaits([Self.wait(2, for: 4711)]), access: access)
        let row = try #require(jam.rows.first)
        let item = SessionOutlineItem(.blocking(row, nil))
        #expect(SessionOutlineView.Coordinator.text(of: item, .state) == L("Hidden by your privileges"))
        #expect(SessionOutlineView.Coordinator.text(of: item, .session) == "4711")
        #expect(ProcessListText.spoken(row, nil, level: 1).contains(L("Session \("4711")")))
        #expect(ProcessListText.notes(on: jam, waits: LockWaits()) { $0 == Self.id(2) }.isEmpty)
    }

    /// The tree names each row's parent; the outline wants each row's
    /// children.
    @Test func theOutlineHasEachRowBelowItsBlocker() throws {
        let sessions = [Self.holder(1), Self.waiting(2), Self.waiting(3)]
        let nightly = LockWait(waiter: Self.id(3), blocker: .prepared("nightly"))
        let jam = Self.tree([Self.wait(2, for: 1, seconds: 12), Self.wait(3, for: 2), nightly], sessions: sessions)
        let entries = Dictionary(sessions.map { ($0.id, SessionEntry($0)) }) { first, _ in first }

        let items = SessionOutlineItem.items(of: jam, entries: entries)

        func ids(_ items: [SessionOutlineItem]) -> [ServerSessionID?] { items.map { $0.entry?.session.id } }
        #expect(ids(items) == [Self.id(1), nil])
        #expect(ids(items[0].children) == [Self.id(2)])
        #expect(ids(items[0].children.flatMap(\.children)) == [Self.id(3)])
        #expect(ids(items[1].children) == [Self.id(3)])
        #expect(items.allSatisfy { !$0.isGroup })

        // What is no session says in the cells what it is.
        let prepared = items[1]
        #expect(SessionOutlineView.Coordinator.text(of: prepared, .state) == L("Prepared transaction"))
        #expect(SessionOutlineView.Coordinator.text(of: prepared, .statement).contains("nightly"))
        #expect(SessionOutlineView.Coordinator.text(of: prepared, .behind) == ProcessListText.count(1))
        #expect(SessionOutlineView.Coordinator.text(of: prepared, .user).isEmpty)
        // A session says what the list says of it, and what it waits for.
        let waiter = try #require(items[0].children.first)
        #expect(SessionOutlineView.Coordinator.text(of: waiter, .user) == "shop_app")
        #expect(SessionOutlineView.Coordinator.text(of: waiter, .wait) == ProcessListText.waits(jam.rows[2]))
        #expect(!ProcessListText.waits(jam.rows[2]).isEmpty)
    }

    /// A blocker is found by who it is and what it holds open; the list's
    /// own column of what a session waits for has no place for the tree's.
    /// The statement comes last and takes the width the others leave, which
    /// in a window of 1,000 points is enough to tell statements apart.
    @Test func theTreeHasItsOwnColumns() {
        let wanted: Set<SessionColumn> = [.user, .application, .statement, .transaction, .behind, .wait]
        #expect(wanted.isSubset(of: SessionColumn.ofBlocking))
        #expect(!SessionColumn.ofList.contains(.behind))
        #expect(SessionColumn.ofBlocking.first == .state)
        let contents: [(SessionOutlineView.Content, CGFloat)] = [(.list(SessionArrangement()), 200), (.blocking(BlockingTree(), [:]), 130)]
        for (content, room) in contents {
            #expect(content.columns.last == .statement)
            let others = content.columns.dropLast()
            let taken = others.reduce(CGFloat(others.count + 1) * 10) { $0 + content.width(of: $1) }
            #expect(taken + room <= 1000, "\(taken)")
        }
    }

    /// The column of the statement is narrow in a small window, so what is
    /// no session of the list is explained above the tree, each kind once.
    /// What another notice explains already is left to that one.
    @Test func whatIsNoSessionIsExplainedAboveTheTree() {
        let nightly = LockWait.Blocker.prepared("nightly")
        let waits = LockWaits([
            LockWait(waiter: Self.id(2), blocker: nightly), LockWait(waiter: Self.id(3), blocker: nightly),
            Self.wait(4, for: 9), Self.wait(5, for: 2),
        ])
        let sessions = [Self.waiting(2), Self.waiting(3), Self.waiting(4), Self.waiting(5)]
        let tree = BlockingTree(sessions: sessions, waits: waits)

        let notes = ProcessListText.notes(on: tree, waits: waits) { id in sessions.contains { $0.id == id } }

        let prepared = "\(ProcessListText.name(of: .prepared("nightly"))). \(ProcessListText.explanation(of: .prepared("nightly")))"
        let gone = "\(ProcessListText.name(of: .session(Self.id(9)))). \(ProcessListText.explanation(of: .session(Self.id(9))))"
        #expect(Set(notes) == [prepared, gone])
        #expect(notes.count == 2)

        let hidden = LockWaits(missingPrivilege: "PROCESS", isRead: false)
        #expect(ProcessListText.notes(on: BlockingTree(sessions: sessions, waits: hidden), waits: hidden) { _ in true }.isEmpty)
    }
}
