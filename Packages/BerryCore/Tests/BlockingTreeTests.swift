import BerryDriverKit
import Foundation
import Testing

@testable import BerryCore

private func id(_ pid: Int64) -> ServerSessionID { ServerSessionID(pid) }

private func wait(
    _ waiter: Int64, for blocker: Int64, seconds: Double? = nil, queued: Bool = false, object: String? = nil
) -> LockWait {
    LockWait(
        waiter: id(waiter), blocker: .session(id(blocker)), object: object, age: seconds.map { .seconds($0) }, isQueued: queued
    )
}

private func tree(_ waits: [LockWait]) -> BlockingTree { BlockingTree(sessions: [], waits: LockWaits(waits)) }

private func waiting(_ pid: Int64) -> SessionSnapshot {
    SessionSnapshot(
        key: .init(id: id(pid), start: nil), user: "alice", database: "shop", state: .waiting, rawState: "active",
        query: "", waitsForLock: true
    )
}

/// The rows as text: two spaces for each level, the subject, and in brackets
/// how many wait behind it.
private func drawn(_ tree: BlockingTree) -> [String] {
    var levels: [Int] = []
    var below: [Int?: [Int]] = [:]
    for (index, row) in tree.rows.enumerated() {
        levels.append(row.parent.map { levels[$0] + 1 } ?? 0)
        below[row.parent, default: []].append(index)
    }
    func lines(_ index: Int) -> [String] {
        let row = tree.rows[index]
        let name = switch row.subject {
        case .session(let id): id.text
        case .prepared(let name): "prepared \(name ?? "")"
        case .other(let name): "other \(name ?? "")"
        case .deadlock: "deadlock"
        case .concealed(let id): "concealed \(id.text)"
        case .hidden: "hidden"
        case .unreported: "unreported"
        }
        let line = String(repeating: "  ", count: levels[index]) + name + (row.behind > 0 ? " (\(row.behind))" : "")
        return [line + (row.isRepeated ? " again" : "")] + (below[index] ?? []).flatMap(lines)
    }
    return (below[nil] ?? []).flatMap(lines)
}

@Suite("Blocking tree")
struct BlockingTreeTests {
    @Test func aChainIsDrawnLevelByLevel() {
        let chain = tree([wait(2, for: 1, seconds: 30), wait(3, for: 2, seconds: 50)])
        #expect(drawn(chain) == ["1 (2)", "  2 (1)", "    3"])
        #expect(chain.blockedCount == 2)
        #expect(chain.roots.map(\.longestWait) == [.seconds(50)])
        #expect(chain.rows.map { $0.waits.count } == [0, 1, 1])
    }

    @Test func theOneThatBlocksMostIsFirst() {
        let two = tree([wait(2, for: 1, seconds: 900), wait(11, for: 10), wait(12, for: 10, seconds: 4), wait(13, for: 10, seconds: 9)])
        #expect(drawn(two) == ["10 (3)", "  13", "  12", "  11", "1 (1)", "  2"])
    }

    @Test func aSessionBlockedBySeveralIsUnderEachAndCountedOnce() {
        let shared = tree([wait(3, for: 1), wait(3, for: 2), wait(4, for: 3)])
        #expect(drawn(shared) == ["1 (2)", "  3 (1)", "    4", "2 (2)", "  3 (1) again"])
        #expect(shared.blockedCount == 2)
    }

    /// A statement that changes a table waits for all who use the table. It
    /// is opened where it is nearest to the top.
    @Test func aChangeOfATableIsOpenedOnce() {
        let waits = [wait(2, for: 1), wait(3, for: 1), wait(3, for: 2), wait(4, for: 3, queued: true), wait(3, for: 4, queued: true)]
        #expect(drawn(tree(waits)) == ["1 (3)", "  2 (2)", "    3 (1) again", "  3 (1)", "    4"])
    }

    @Test func whoOnlyWaitsAheadIsNamedWhenNobodyIsKnownToHoldTheLock() {
        #expect(drawn(tree([wait(3, for: 1), wait(3, for: 2, queued: true), wait(2, for: 1)])) == ["1 (2)", "  2", "  3"])
        #expect(drawn(tree([wait(3, for: 2, queued: true)])) == ["2 (1)", "  3"])
    }

    @Test func aCircleIsADeadlockWithItsWaitersBelow() {
        let circle = tree([wait(1, for: 2), wait(2, for: 1), wait(3, for: 1), wait(4, for: 3)])
        #expect(drawn(circle) == ["deadlock (4)", "  1 (3)", "    3 (1)", "      4", "  2 (3)"])
        #expect(circle.blockedCount == 4)
        #expect(circle.rows.count == 5)
        // Itself is nobody's blocker.
        #expect(tree([wait(1, for: 1)]).rows.isEmpty)
    }

    /// One of the circle also waits for a session outside of it.
    @Test func aCircleCanWaitForAnother() {
        let circle = tree([wait(1, for: 2), wait(2, for: 1), wait(2, for: 9)])
        #expect(circle.roots.map(\.subject) == [.session(id(9))])
        #expect(circle.rows.map(\.subject).contains(.deadlock(0)))
        #expect(circle.rows.count == 4)
        #expect(circle.blockedCount == 2)
    }

    @Test func whatIsNoSessionIsNamed() {
        let named = tree([
            LockWait(waiter: id(1), blocker: .prepared("nightly")), LockWait(waiter: id(2), blocker: .other("deferred recovery")),
        ])
        #expect(Set(drawn(named)) == ["prepared nightly (1)", "  1", "other deferred recovery (1)", "  2"])
    }

    /// The list says that a session waits, and the server was not allowed
    /// or not able to say for whom.
    @Test func whoIsNotNamedIsHiddenOrNotReported() {
        let sessions = [waiting(1), waiting(2)]
        let restricted = LockWaits(missingPrivilege: "PROCESS", isRead: false)
        #expect(drawn(BlockingTree(sessions: sessions, waits: restricted)).first == "hidden (2)")
        let access = ActivityAccess(missingViewPrivilege: "VIEW SERVER STATE")
        #expect(drawn(BlockingTree(sessions: sessions, waits: LockWaits(), access: access)).first == "hidden (2)")
        // It did not answer in time, or does not record every wait.
        let known = [wait(1, for: 5)]
        for waits in [LockWaits(known, isRead: false), LockWaits(known, omitsTableLocks: true)] {
            #expect(Set(drawn(BlockingTree(sessions: sessions, waits: waits))) == ["5 (1)", "  1", "unreported (1)", "  2"])
        }
        #expect(BlockingTree(sessions: [], waits: LockWaits()) == BlockingTree())
    }

    /// The waits can name a session by its number that the list leaves out.
    /// It did not end: the login may not see it.
    @Test func aNamedSessionTheListLeavesOutIsConcealed() {
        let sessions = [waiting(2), waiting(3)]
        let waits = LockWaits([wait(2, for: 1), wait(3, for: 2), wait(3, for: 7)])
        let access = ActivityAccess(missingViewPrivilege: "PROCESS", leavesOutSessions: true)
        #expect(drawn(BlockingTree(sessions: sessions, waits: waits, access: access)) == [
            "concealed 1 (2)", "  2 (1)", "    3", "concealed 7 (1)", "  3",
        ])
        // PostgreSQL lists every session, so one that is missing is gone.
        let whole = ActivityAccess(missingViewPrivilege: "pg_read_all_stats")
        #expect(drawn(BlockingTree(sessions: sessions, waits: waits, access: whole)).first == "1 (2)")
    }

    /// The list and who waits for whom are two reads. A session that got
    /// its lock between them is waiting in the first and missing from the
    /// second, which is no jam.
    @Test func aWaitThatEndedWhileTheListWasReadIsNoJam() {
        let sessions = [waiting(1), waiting(2)]
        let answered = BlockingTree(sessions: sessions, waits: LockWaits([wait(1, for: 5)]))
        #expect(drawn(answered) == ["5 (1)", "  1"])
        #expect(answered.blockedCount == 1)
        #expect(BlockingTree(sessions: sessions, waits: LockWaits()) == BlockingTree())
        // Another waits behind it, so it waits still, for somebody the
        // server did not name.
        let ahead = BlockingTree(sessions: sessions, waits: LockWaits([wait(1, for: 2, queued: true)]))
        #expect(drawn(ahead) == ["unreported (2)", "  2 (1)", "    1"])
    }

    /// A circle waits for what one of its sessions waits for outside, and is
    /// listed once below that however many of them wait for it.
    @Test func aCircleBelowItsBlockerSaysWhatItWaitsFor() {
        let circle = tree([wait(1, for: 2), wait(2, for: 1), wait(1, for: 9, object: "public.orders"), wait(2, for: 9)])
        #expect(drawn(circle) == ["9 (2)", "  deadlock (2)", "    1 (1)", "    2 (1)"])
        #expect(circle.rows[1].waits.map(\.object) == ["public.orders", nil])
        #expect(circle.rows[2].waits == [wait(1, for: 2)])
    }

    /// What PostgreSQL 16 answered when a statement that changes a table
    /// waited for three sessions and a prepared transaction, with a reader
    /// behind it.
    @Test func aChangeOfATableBehindSeveralIsUnderEachOfThem() {
        func prepared(_ waiter: Int64, seconds: Double) -> LockWait {
            LockWait(waiter: id(waiter), blocker: .prepared("nightly"), age: .seconds(seconds))
        }
        let waits = [
            prepared(445, seconds: 3), wait(431, for: 420, seconds: 5), wait(445, for: 414, seconds: 3), prepared(444, seconds: 3.5),
            wait(420, for: 414, seconds: 6), wait(445, for: 431, seconds: 3), wait(445, for: 420, seconds: 3),
            wait(451, for: 445, seconds: 2, queued: true), wait(445, for: 444, seconds: 3),
        ]
        let jam = tree(waits)
        #expect(drawn(jam) == [
            "414 (4)", "  420 (3)", "    431 (2)", "      445 (1) again", "    445 (1) again", "  445 (1)", "    451",
            "prepared nightly (3)", "  444 (2)", "    445 (1) again", "  445 (1) again",
        ])
        #expect(jam.blockedCount == 5)
        #expect(jam.roots.map(\.longestWait) == [.seconds(6), .seconds(3.5)])
        // The same answer in another order is the same tree.
        #expect(tree(waits.reversed()) == jam)
    }

    /// The same on MySQL: the reader waits behind the statement that
    /// changes the table, and one of the holders is no session.
    @Test func aReaderBehindAChangeOfTheTableWaitsForItAndNotTheOtherWayRound() {
        let inFront = [wait(82, for: 80, queued: true)]
        var held = [wait(80, for: 76), wait(80, for: 77), wait(80, for: 78), wait(80, for: 81)]
        held.append(LockWait(waiter: id(80), blocker: .other(nil)))
        let jam = tree(held + inFront)
        #expect(jam.roots.map(\.behind) == [2, 2, 2, 2, 2])
        #expect(jam.blockedCount == 2)
        // The server recorded no holder, as when it began to record the
        // locks during the jam. The change waits for somebody it did not
        // name, and nothing here ends by itself.
        let alone = BlockingTree(sessions: [waiting(80), waiting(82)], waits: LockWaits(inFront))
        #expect(drawn(alone) == ["unreported (2)", "  80 (1)", "    82"])
    }

    /// Neither a queue as deep as it is long nor one blocker of all may take
    /// long or run out of stack.
    @Test func thousandsOfWaitersAreArranged() {
        let deep = tree((1..<3000).map { wait($0 + 1, for: $0) })
        #expect(deep.blockedCount == 2999 && deep.rows.count == 3000)
        #expect(deep.roots.map(\.behind) == [2999])
        let wide = tree((2...5000).map { wait($0, for: 1, seconds: Double($0)) })
        #expect(wide.roots.map(\.behind) == [4999])
        #expect(wide.rows.count == 5000)
    }

    /// Where a session waits for several, or sessions wait in a circle, each
    /// row counts those behind it one by one.
    @Test func thousandsOfWaitersBehindSeveralAndInACircleAreArranged() {
        var waits = (1..<3000).map { wait($0 + 1, for: $0) }
        waits.append(wait(3000, for: 1))
        waits += [wait(4001, for: 4002), wait(4002, for: 4001)]
        waits += (5001...7000).map { wait($0, for: 4001) }
        let jam = tree(waits)
        #expect(jam.blockedCount == 2999 + 2 + 2000)
        #expect(jam.roots.map(\.behind) == [2999, 2002])
        #expect(jam.roots.map(\.subject) == [.session(id(1)), .deadlock(0)])
    }
}
